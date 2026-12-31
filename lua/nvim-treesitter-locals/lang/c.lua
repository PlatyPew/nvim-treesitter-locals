local langs = require('nvim-treesitter-locals.lang')
local is_field = langs.is_field

-- `struct S`, `union U`, `enum E` (and `class C` for the C++ pack built on this one)
local TAGS =
  { struct_specifier = true, union_specifier = true, enum_specifier = true, class_specifier = true }
-- parents of a forward declaration `struct S;` (the last three for C++: `class A;`)
local FORWARD = langs.set(
  'translation_unit compound_statement declaration_list template_declaration field_declaration_list'
)

local ends = {} ---@type table<string, { at: integer, node: TSNode }> see tsl.Pack.ends

--- The outermost of the functions and blocks that end in or with `block` before `node`, though the parser
--- goes on with them.
local function ended(block, node)
  local stop = next(ends) and ends[block:id()]
  return stop and select(3, node:start()) >= stop.at and stop.node or nil
end

--- What `node` stands in, looking through labels, `case` and `#if` blocks (an include guard is one).
---@param node TSNode
---@return TSNode
local function around(node)
  local inner = node
  repeat
    node = node:parent() or node
    local out = ended(node, inner)
    node = out or node
    local ntype = node:type()
  until not (
      out
      or ntype:find('^preproc_if')
      or ntype:find('^preproc_el')
      or ntype == 'labeled_statement'
      or ntype == 'case_statement'
    )
  return node
end

--- Whether the bodiless `struct S` of `spec` is a declaration of its own (`struct S;`).
local function forward(spec)
  local holder = around(spec)
  -- in a class body `struct S;` is a field without a declarator
  return FORWARD[holder:type()]
    or holder:type() == 'field_declaration' and #holder:field('declarator') == 0
end

--- The function a label belongs to: the outermost definition, because a block after a macro call
--- (`vmcase(X) { ... }`) parses as a function too. In C++ a class or lambda ends the search; a
--- "function" without parameters is a class there (`class API A { ... }`).
local function label_scope(node)
  local fn = node
  while node and node:type() ~= 'field_declaration_list' and node:type() ~= 'lambda_expression' do
    if node:type() == 'function_definition' then
      local d = node:field('declarator')[1]
      if d and d:type() == 'identifier' or ended(node, fn) then
        break
      end
      fn = node
    end
    node = node:parent()
  end
  return fn
end

--- First of `node` and its ancestors whose type is in `types`, else the root.
local function up(node, types)
  local parent = node:parent()
  while parent and not types[node:type()] do
    node, parent = parent, parent:parent()
  end
  return node
end

--- The declaration a declared name belongs to: its first ancestor that is not a declarator.
---@param node TSNode
---@return TSNode
local function declaration(node)
  local n = node:parent()
  while n:type():find('_declarator$') do
    n = n:parent()
  end
  return n
end

--- Whether a declaration carries the storage class `word` (`static`, `extern`).
local function storage(decl, word)
  for child, field in decl:iter_children() do
    if field == 'declarator' then
      return false -- (the list of declarators may be long)
    elseif child:type() == 'storage_class_specifier' and child:child(0):type() == word then
      return true
    end
  end
  return false
end

local KIND = { identifier = 'var', field_identifier = 'field', type_identifier = 'type' }

--- The name a declarator, or a declaration's first one, is about.
local function innermost(node)
  local inner = node
  while inner do
    node, inner = inner, inner:field('declarator')[1]
  end
  return node
end

--- Whether `node` stands where a declaration has the name it declares: not its type or value.
local function names(node)
  local parent = node:parent()
  if parent:type():find('declarat') or parent:type() == 'type_definition' then
    for child, field in parent:iter_children() do
      if child:equal(node) then
        return field == 'declarator' or not field -- (`&name` in C++ has no field)
      end
    end
  end
  return false
end

--- Whether a word is spelled like a macro: `PACKED`, `__unused`, `_Nonnull`, `absl_nullable`.
local function is_macro(text)
  return (
    text:find('^[%u%d_]+$')
    or text:find('^_[%u_]')
    or text:find('_nullab')
    or text:find('_nonnull$')
  ) ~= nil
end

--- The name behind the macro `node`: in `struct { ... } PACKED name;` and `int *RESTRICT name` the
--- parser takes the macro for the name, and the name for an error. So it does with the type in `EXTERN type name;`.
-- ponytail: a macro is told by its spelling, so in `struct { ... } NAME PACKED;` it is the wrong one.
local function behind(node, source)
  local last = node
  local err = last:next_sibling()
  while not err and (last:type():find('_declarator$') or KIND[last:type()]) do
    last = last:parent() -- (a parameter ends before the error)
    err = last:next_sibling()
  end
  local name = err and err:type() == 'ERROR' and err:named_child_count() == 1 and err:named_child(0)
  if not name or name:type() ~= 'identifier' or not names(node) then
    return nil
  elseif is_macro(vim.treesitter.get_node_text(node, source)) then
    return name
  end
  local ftype = node:parent():type() ~= 'pointer_declarator' and declaration(node):field('type')[1]
  if
    ftype
    and ftype:type() == 'type_identifier'
    and is_macro(vim.treesitter.get_node_text(ftype, source))
  then
    return not is_macro(vim.treesitter.get_node_text(name, source)) and name or nil
  end
end

--- Whether `node` in the block of a function may define a function (or template) of the file: not as the
--- `else if (x) {` of a broken `#if` or the `each(x) {` of a macro.
local function defines(node, pack, source)
  if node:type() ~= 'function_definition' then
    return node:type() == 'template_declaration'
  end
  local ftype, head = node:field('type')[1], node:field('declarator')[1]
  local name = innermost(node)
  if
    head and head:type() == 'parenthesized_declarator'
    or not ftype and name:type() ~= 'qualified_identifier'
  then -- (`A::A() {}`)
    return false
  end
  local word = ftype
    and ftype:type() == 'type_identifier'
    and vim.treesitter.get_node_text(ftype, source)
  return not (word and langs.is_keyword(pack, word))
    and not langs.is_keyword(pack, vim.treesitter.get_node_text(name, source))
end

--- Where a declared name stands and its kind there: for a name behind a macro the place the macro
--- took. nil when `node` declares nothing: that macro, or any other name in an error.
---@return TSNode?, string?
local function declared(node, kind, source)
  if node:parent():type() == 'ERROR' then
    local macro = node:parent():prev_sibling()
    macro = macro and innermost(macro)
    local name = macro and KIND[macro:type()] and behind(macro, source)
    if name and name:equal(node) then
      return macro, KIND[macro:type()]
    end
  elseif not (KIND[node:type()] and behind(node, source)) then
    return node, kind
  end
end

--- What the fields of the struct around `node` are reached through: its tag, or the first name
--- declared with it (`typedef struct { ... } name;`). A struct with neither is part of the next.
local function owner_name(node, source)
  repeat
    node = up(node, TAGS)
    local holder = node:parent()
    local name = node:field('name')[1]
    if holder and not name then
      name = holder:field('declarator')[1]
      name = name and innermost(name)
      name = name and behind(name, source) or name
    end
    if name then
      return vim.treesitter.get_node_text(name, source):match('[%a_][%w_]*')
    end
    node = holder
  until not node
end

--- Whether `node` is `&operand`.
local function address(node)
  return node:type() == 'pointer_expression' and node:child(0):type() == '&'
end

--- The rule for a name declared at `node`.
---@return tsl.DefRule|false
local function rule(node, kind, source)
  local owner = declaration(node)
  local otype = owner:type()
  if otype == 'labeled_statement' then
    -- a label belongs to the function, however deep the block it stands in
    return { ns = 'label', kind = 'label', scope = label_scope(owner) }
  elseif kind == 'macro' then
    return { scope = 'global' } -- `#define` ignores blocks
  elseif kind == 'function' and node:parent():parent():type() == 'function_declarator' then
    return false -- the type in `API type (*name)(int);`: no function returns one
  elseif TAGS[otype] then
    if #owner:field('body') == 0 then
      -- `struct S;` declares the tag unless `struct S { ... }` is in sight; `struct S s;` uses it
      return forward(owner) and { ns = 'tag', weak = true, decl = true } or false
    end
    return { ns = 'tag' }
  elseif otype == 'field_declaration' then
    return { kind = kind, member = true, recv = owner_name(owner, source) }
  elseif kind ~= 'type' and otype:find('parameter_declaration$') then
    -- `char *s`, `int v[]`, `int (*cb)(int)`; ordered: the type in `node *node` is not the parameter
    return { kind = 'parameter', ordered = true }
  elseif otype == 'declaration' or otype == 'function_definition' then
    if owner:parent():type() == 'function_definition' then
      return { ordered = false } -- K&R `int f(a) int a; { }`: also names the `a` in the list
    end
    local decl = kind == 'function' and otype == 'declaration' or storage(owner, 'extern')
    -- a prototype or `extern` inside a function body still names the global
    local block = decl and around(owner):type() == 'compound_statement'
    return {
      kind = kind,
      private = storage(owner, 'static'),
      decl = decl,
      scope = block and 'global' or nil,
    }
  end
  return { kind = kind }
end

local PRIMITIVE = langs.set(
  'void char short int long float double signed unsigned bool size_t ssize_t int8_t uint8_t int16_t uint16_t int32_t uint32_t int64_t uint64_t'
)
-- words in front of a name that give it no type
local PREFIX = langs.set(
  'static extern const volatile inline constexpr mutable thread_local register struct union enum class typename override final noexcept'
)
-- words that begin no declaration
local STATEMENT = langs.set(
  'return else case goto typedef using throw new delete do co_return co_yield template friend operator'
)

-- words that begin a declaration behind a macro on a line of its own
local BEGINS = langs.set(
  'namespace class struct union enum template using typedef extern static inline constexpr const'
)

--- Whether `head`, the text behind the last statement, is a declaration that ends in the name it declares.
local function declares(head)
  head = head
    :gsub('/%*.-%*/', ' ')
    :gsub('//[^\n]*', ' ')
    :gsub('%f[^\n%z]%s*#[^\n]*', ' ')
    :gsub('%f[%w_][%w_]+:%f[^:]', ' ')
    :gsub('%b[]', '')
  local before, name = head:match('^(.*[^%w_])([%a_][%w_]*)%s*$')
  if
    not name
    or not name:find('%l')
    or PRIMITIVE[name]
    or PREFIX[name]
    or before:find('[="\']')
  then
    return false
  end
  local typed = before:find('[*&>]%s*$') ~= nil
  for word in before:gmatch('[%a_][%w_]*') do
    if STATEMENT[word] then
      return false
    end
    typed = typed or word:find('%l') ~= nil and not PREFIX[word]
  end
  return typed
end

--- What to put for which byte of `text` for the grammar to read it, see `readable`.
---@param text string
---@param shift integer added to the bytes
---@param put table<integer, string>
local function repair(text, shift, put)
  for at, args, stop, sign in text:gmatch('%s()%u[%u%d_]+()%b()%s*()([;=])') do
    local s, gap = text:sub(math.max(at - 100, 1), at - 1):match('()[%w_%]](%s+)$')
    s = s and at - #gap - 1
    local blank = s and gap:find('[ \t][^ \t]*$')
    local value = text:match('^%(%s*()=%s*[^{%s]', args)
    local list = sign == '=' and text:find('^%s*[={]', stop + 1)
      or not value and text:find('^%(%s*=', args)
    local from = s and s > 300 and text:find('\n', s - 300, true) or 1
    if blank and not list and declares((text:sub(from, s):gsub('^.*[;{}]', ''))) then
      put[shift + at - #gap + blank - 1] = '='
      put[shift + (value or stop)] = value and ' ' or sign == '=' and '+' or sign
      local call = text:sub(math.max(s - 100, 1), s):match('%)([ \t]+[%w_]+)$')
      if call then -- `Map(int, int) name INIT( = 0);`
        put[shift + s - #call + 1] = ';'
      end
    end
  end
  for e in text:gmatch('()%(%*%s*[%w_]+%s*%)%s*%(') do
    local s, words =
      text:sub(math.max(e - 60, 1), e - 1):match('%f[%w_]%u[%u%d_]+%s+()(%l[%w_ ]*)$')
    if
      s
      and #words > 3
      and vim.iter(words:gmatch('%S+')):all(function(word)
        return PRIMITIVE[word]
      end)
    then
      for i = 1, #words do
        put[shift + e - #words + i - 1] = i < 5 and ('long'):sub(i, i) or ' '
      end
    end
  end
  for from, stop in text:gmatch('%f[^\n%z][ \t]*()%u[%u%d_]+()[ \t]*%f[\r\n]') do
    local at, before = stop, text:sub(math.max(from - 300, 1), from - 1):gsub('//[^\n]*', '')
    repeat -- over comments
      local start = at
      at = text:match('^%s*//[^\n]*()', at) or text:match('^%s*/%*.-%*/()', at) or at
    until at == start
    if
      BEGINS[text:match('^%s*(%l+)', at)]
      and (
        before:find('[;{}]%s*$')
        or not before:find('%S')
        or before:find('%f[^\n%z]%s*#[^\n]*%s*$')
      )
    then
      put[shift + stop] = ';' .. text:sub(stop, stop)
    end
  end
end

local last = {} -- the last answer of `readable`: files are asked for several times

--- The tree of the text with macros the grammar cannot read put in a form that it can, every name in its place:
--- `int n GUARDED_BY(mu) = 0;` as `int n=GUARDED_BY(mu) + 0;`, `EXTERN int n INIT( = 0);` as `EXTERN int n=INIT(   0);`
--- `API void (*f)(int);` as `API long (*f)(int);`, and `NAMESPACE_BEGIN` on a line of its own with a `;` behind it.
-- ponytail: a macro is told by its spelling, and all of the text is parsed once more
---@param root TSNode
---@param text string
---@param lang string
---@return TSNode
local function readable(root, text, lang)
  if not root:has_error() then
    return root
  elseif last.text == text and last.own:id() == root:id() then
    return last.root
  end
  local put = {} ---@type table<integer, string> by byte
  local from, before -- of what is wrong at the top level, with what stands before it
  for child in root:iter_children() do
    local start, stop = select(3, child:start()) + 1, select(3, child:end_())
    if child:has_error() then
      from = from or before or start
    elseif from then
      repair(text:sub(from, stop), from - 1, put)
      from = nil
    end
    before = start
  end
  if from then
    repair(text:sub(from), from - 1, put)
  end
  local places = vim.tbl_keys(put)
  last = { own = root, text = text, root = root }
  if #places == 0 then
    return root
  end
  table.sort(places)
  local tree, parts, added, row, start = root:tree(), {}, {}, 0, 1
  from = 1
  local few = #places < 50 -- each edit costs, all of the file at some point less
  for _, at in ipairs(places) do
    vim.list_extend(parts, { text:sub(from, at - 1), put[at] })
    from = at + 1
    local line = text:find('\n', start, true)
    while line and line < at do
      row, start = row + 1, line + 1
      line = text:find('\n', start, true)
    end
    local old, col = #put[at] == 1 and 1 or 0, at - start
    local byte = at - 1 + #added
    tree = few and tree:edit(byte, byte + old, byte + 1, row, col, row, col + old, row, col + 1)
      or nil
    added[#added + 1] = old == 0 and { byte, row, col } or nil
  end
  local parser = vim._create_ts_parser(lang)
  parser:set_included_ranges((tree or root:tree()):included_ranges(true))
  tree = parser:parse(tree, table.concat(parts) .. text:sub(from), true)
  for i = #added, 1, -1 do -- what stands behind one moves back to its place
    local at, line, col = unpack(added[i])
    tree = tree:edit(at, at + 1, at, line, col, line, col + 1, line, col)
  end
  last.root = tree:root()
  return last.root
end

---@type tsl.Pack
-- Whether `#include` stands before a string. In a list of values the parser takes it for an error and
-- puts the string in a different place depending on what follows.
vim.treesitter.query.add_predicate('tsl-after-include?', function(match, _, source, predicate)
  for _, node in ipairs(match[predicate[2]] or {}) do
    local row, col, byte = node:start()
    if type(source) == 'string' then -- asked for every string of a file: most are told by one letter
      local last = byte
      while last > 0 and source:find('^%s', last) do
        last = last - 1
      end
      if source:sub(last, last) ~= 'e' then
        return false
      end
    end
    local before = type(source) == 'string'
        and source:sub(math.max(byte - 200, 0) + 1, byte):match('[^\n]*$')
      or type(source) == 'number' and vim.api.nvim_buf_get_text(source, row, 0, row, col, {})[1]
      or ''
    if not before:find('^%s*#%s*include%s*$') then
      return false
    end
  end
  return true
end, { force = true })

return {
  declaration = declaration,
  names = names,
  owner = owner_name,
  storage = storage, -- these six are shared with the C++ pack
  around = around,
  declared = declared,
  rule = rule,
  ends = ends,
  defines = defines,
  tree = readable,
  query = [[
    (union_specifier name: (type_identifier) @local.definition.type body: (_))
    (enum_specifier name: (type_identifier) @local.definition.type)
    (enumerator name: (identifier) @local.definition.constant)
    (pointer_declarator declarator: (type_identifier) @local.definition.type)
    (array_declarator declarator: (type_identifier) @local.definition.type)
    (function_declarator declarator: (type_identifier) @local.definition.type)
    (pointer_declarator declarator: (field_identifier) @local.definition.field)
    (array_declarator declarator: (field_identifier) @local.definition.field)
    (ERROR . (identifier) @local.definition.var .) ; see `declared`
    (preproc_params (identifier) @local.definition.parameter)
    (function_declarator parameters: (parameter_list) @local.scope) ; see `scope`
  ]],
  -- (what the parser makes of an `#include` in a struct or class, and in a list of values)
  imports = [[
    (preproc_include path: [(string_literal) (system_lib_string)] @import.path)
    (preproc_call directive: (preproc_directive) @_d argument: (preproc_arg) @import.path
      (#lua-match? @_d "^#%s*include$") (#lua-match? @import.path "^[\"<]"))
    ((string_literal) @import.path (#not-has-parent? @import.path preproc_include) (#tsl-after-include? @import.path))
  ]],
  scope = function(node, source)
    local ntype = node:type()
    if ntype == 'function_definition' or ntype == 'compound_statement' then
      -- the `namespace n {` of a header for C and C++ is a function to the parser
      local at = select(3, node:start())
      if
        ntype == 'compound_statement'
        and type(source) == 'string'
        and source:sub(at - 1, at):find(')', 1, true)
      then
        return nil -- (nearly all blocks: `if (x) {`)
      end
      local fn = ntype == 'compound_statement' and node:parent() or node
      local head = fn:type() == 'function_definition' and fn:field('declarator')[1]
      local ftype = head and head:type() == 'identifier' and fn:field('type')[1]
      if ftype and vim.treesitter.get_node_text(ftype, source) == 'namespace' then
        return false
      end
    elseif ntype == 'struct_specifier' then
      return false -- tags and enumerators declared in a struct are visible outside it
    elseif ntype == 'parameter_list' then
      -- parameters of prototypes, function pointers and function typedefs end with their
      -- declarator; those of the function being defined (the innermost declarator of
      -- `int (*f(int a))(int b) {}`) belong to its body
      local fn = node:parent()
      local d = fn:field('declarator')[1]
      while d and d:type() ~= 'function_declarator' do
        d = d:type():find('_declarator$') and (d:field('declarator')[1] or d:named_child(0))
      end
      local owner = not d and declaration(fn)
      if owner and owner:type() == 'ERROR' then
        owner = owner:parent() -- C++ `MACRO A::A(int a) : b(a) {}`
      end
      if owner and owner:type() == 'function_definition' then
        return false
      end
    end
  end,
  ordered = {}, -- a variable is visible right after its own name: `int x = x;` is the new x
  merge_exports = true,
  keywords = 'auto break case char const continue default do double else enum extern float for goto if inline int long register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while',

  def = function(node, kind, _, source)
    node, kind = declared(node, kind, source)
    return node and rule(node, kind, source) or false
  end,

  ref = function(node, _, source)
    local parent = node:parent()
    local ptype = parent:type()
    if ptype == 'call_expression' and is_field(node, 'function') then
      parent = parent:parent() -- `__attribute__((format(printf, 1, 2)))`
    end
    local gnu = parent:type() == 'argument_list' and parent:parent():type() == 'attribute_specifier'
    if gnu or ptype == 'attribute' then
      return false -- `__attribute__((unused))`, `[[nodiscard]]`: not a name of the program
    elseif ptype == 'goto_statement' or address(parent) and address(parent:parent()) then
      return { ns = 'label' } -- `goto out;`, `&&out` (GNU address of a label)
    elseif TAGS[ptype] and is_field(node, 'name') then
      return { ns = 'tag' } -- `enum E e;`
    elseif node:type() == 'field_identifier' and behind(node, source) then
      return { member = false } -- a macro in the place of a field
    end
  end,
}
