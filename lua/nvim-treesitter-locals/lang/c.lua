local is_field = require('nvim-treesitter-locals.lang').is_field

-- `struct S`, `union U`, `enum E` (and `class C` for the C++ pack built on this one)
local TAGS = { struct_specifier = true, union_specifier = true, enum_specifier = true, class_specifier = true }
-- parents of a forward declaration `struct S;` (the last three for C++: `class A;`)
local FORWARD = {
  translation_unit = true,
  compound_statement = true,
  declaration_list = true,
  template_declaration = true,
  field_declaration_list = true,
}

--- What `node` stands in, looking through labels and `#if` blocks (an include guard is one).
---@param node TSNode
---@return TSNode
local function around(node)
  repeat
    node = node:parent() or node
    local ntype = node:type()
  until not (ntype:find('^preproc_if') or ntype:find('^preproc_el') or ntype == 'labeled_statement')
  return node
end

--- Whether the bodiless `struct S` of `spec` is a declaration of its own (`struct S;`).
local function forward(spec)
  local holder = around(spec)
  -- in a class body `struct S;` is a field without a declarator
  return FORWARD[holder:type()] or holder:type() == 'field_declaration' and #holder:field('declarator') == 0
end

--- The function a label belongs to: the outermost definition, because a block after a macro call
--- (`vmcase(X) { ... }`) parses as a function too. In C++ a class or lambda ends the search; a
--- "function" without parameters is a class there (`class API A { ... }`).
local function label_scope(node)
  local fn = node
  while node and node:type() ~= 'field_declaration_list' and node:type() ~= 'lambda_expression' do
    if node:type() == 'function_definition' then
      local d = node:field('declarator')[1]
      if d and d:type() == 'identifier' then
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
  while node:parent() and not types[node:type()] do
    node = node:parent()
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
  for child in decl:iter_children() do
    if child:type() == 'storage_class_specifier' and child:child(0):type() == word then
      return true
    end
  end
  return false
end

--- Whether `node` is `&operand`.
local function address(node)
  return node:type() == 'pointer_expression' and node:child(0):type() == '&'
end

---@type tsl.Pack
return {
  declaration = declaration, -- these two are shared with the C++ pack
  around = around,
  query = [[
    (union_specifier name: (type_identifier) @local.definition.type body: (_))
    (enumerator name: (identifier) @local.definition.var)
    (pointer_declarator declarator: (type_identifier) @local.definition.type)
    (array_declarator declarator: (type_identifier) @local.definition.type)
    (function_declarator declarator: (type_identifier) @local.definition.type)
    (pointer_declarator declarator: (field_identifier) @local.definition.field)
    (array_declarator declarator: (field_identifier) @local.definition.field)
    (preproc_params (identifier) @local.definition.parameter)
    (function_declarator parameters: (parameter_list) @local.scope) ; see `scope`
  ]],
  imports = '(preproc_include path: [(string_literal) (system_lib_string)] @import.path)',
  declare = '__auto_type %s = %s;', -- tree-sitter-c does not parse C23 `auto x = 1;`
  scope = function(node)
    if node:type() == 'struct_specifier' then
      return false -- tags and enumerators declared in a struct are visible outside it
    elseif node:type() == 'parameter_list' then
      -- parameters of prototypes, function pointers and function typedefs end with their
      -- declarator; those of the function being defined (the innermost declarator of
      -- `int (*f(int a))(int b) {}`) belong to its body
      local fn = node:parent()
      local d = fn:field('declarator')[1]
      while d and d:type() ~= 'function_declarator' do
        d = d:type():find('_declarator$') and (d:field('declarator')[1] or d:named_child(0))
      end
      if not d and declaration(fn):type() == 'function_definition' then
        return false
      end
    end
  end,
  ordered = {}, -- a variable is visible right after its own name: `int x = x;` is the new x
  merge_exports = true,
  keywords = 'auto break case char const continue default do double else enum extern float for goto if inline int long register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while',

  def = function(node, kind, _, source)
    local owner = declaration(node)
    local otype = owner:type()
    if otype == 'labeled_statement' then
      -- a label belongs to the function, however deep the block it stands in
      return { ns = 'label', kind = 'label', scope = label_scope(owner) }
    elseif kind == 'macro' then
      return { scope = 'global' } -- `#define` ignores blocks
    elseif TAGS[otype] then
      if #owner:field('body') == 0 then
        -- `struct S;` declares the tag unless `struct S { ... }` is in sight; `struct S s;` uses it
        return forward(owner) and { ns = 'tag', weak = true, decl = true } or false
      end
      return { ns = 'tag' }
    elseif otype == 'field_declaration' then
      local tag = up(owner, TAGS):field('name')[1]
      return { recv = tag and vim.treesitter.get_node_text(tag, source):match('^[%w_]+') }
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
        private = storage(owner, 'static'),
        decl = decl,
        scope = block and 'global' or nil,
      }
    end
  end,

  ref = function(node)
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
    end
  end,
}
