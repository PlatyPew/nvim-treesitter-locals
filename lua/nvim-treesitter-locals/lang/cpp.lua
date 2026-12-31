local langs = require('nvim-treesitter-locals.lang')
local is_field = langs.is_field
local c = require('nvim-treesitter-locals.lang.c')

local CLASS = { struct_specifier = true, class_specifier = true, union_specifier = true }
local TEMPLATE = { template_function = true, template_method = true, template_type = true }
local KEYWORDS = c.keywords
  .. ' alignas alignof bool catch class concept const_cast constexpr decltype delete dynamic_cast explicit export false friend mutable namespace new noexcept nullptr operator private protected public reinterpret_cast requires static_cast template this throw true try typeid typename using virtual'

-- Methods that things of the standard library have
local LIBRARY = langs.set(
  'append assign at back begin bucket_count c_str capacity cbegin cend clear close compare contains copy count crbegin crend data detach emplace'
    .. ' emplace_back emplace_front emplace_hint empty end ends_with equal_range erase exchange extract fail fetch_add fetch_sub fill find'
    .. ' find_first_not_of find_first_of find_last_not_of find_last_of flush front get good has_value insert join joinable key_eq length'
    .. ' load lock lower_bound max_size merge notify_all notify_one open pop pop_back pop_front precision push push_back push_front put rbegin'
    .. ' read rehash release remove_prefix remove_suffix rend replace reserve reset resize rfind shrink_to_fit size sort splice'
    .. ' starts_with store str substr swap test top try_emplace try_lock unlock upper_bound use_count value value_or wait wait_for what width write'
)
LIBRARY.first, LIBRARY.second = 'field', 'field' -- of a `std::pair`

--- Last name of a possibly qualified or templated name: `B` for `a::B<T>`.
local function word(node, source)
  while node do
    local ntype = node:type()
    local inner
    if ntype == 'qualified_identifier' or TEMPLATE[ntype] then
      inner = node:field('name')[1]
    elseif ntype == 'nested_namespace_specifier' then
      inner = node:named_child(node:named_child_count() - 1)
    end
    if not inner then
      return vim.treesitter.get_node_text(node, source):match('^[%w_]+')
    end
    node = inner
  end
end

--- Whether `name` is a keyword the parser took for a name.
local function reserved(name)
  return langs.is_keyword({ keywords = KEYWORDS }, name)
end

--- Whether `node` stands right of a `::` (`a::name`, `a::name<T>`, the `b` of `a::b::c`), and
--- the node left of it: nil for `::name`.
local function qualified(node)
  local parent = node:parent()
  if parent:type() == 'destructor_name' or TEMPLATE[parent:type()] and is_field(node, 'name') then
    node, parent = parent, parent:parent()
  end
  if parent:type() == 'dependent_name' then
    local lost = node:prev_sibling() -- `MACRO template <typename T> constexpr std::when<T> f() {}`
    local sep = lost and lost:type() == 'ERROR' and lost:child(lost:child_count() - 1)
    if sep and sep:type() == '::' then
      return true, sep:prev_sibling()
    end
    node, parent = parent, parent:parent() -- `X::template f<int>`
  end
  local ptype = parent:type()
  if ptype ~= 'qualified_identifier' and ptype ~= 'nested_namespace_specifier' then
    return false
  end
  local sep = node:prev_sibling()
  if not sep and parent:parent():type() == ptype then
    sep = parent:prev_sibling() -- `a::b::c` nests to the right: (a (b c))
  end
  if sep and sep:missing() then
    return false -- `MACRO a::f();`, see `def`
  end
  return sep ~= nil, sep and sep:prev_sibling()
end

--- Outermost of the nested nodes of one type around `node`: the whole `a::b::c`.
local function whole(node)
  while node:parent():type() == node:type() do
    node = node:parent()
  end
  return node
end

-- Words the parser takes for a name behind a macro, and what they begin.
local BEGINS = { namespace = 'namespace', class = 'class', struct = 'class', union = 'class' }

--- The parser reads a class or namespace after an unknown macro as a function: `class API A {}`,
--- `class API A : public B {}`, `NS_BEGIN class A : public B {}`, `NS_BEGIN namespace n {}`. Kind and name
--- of such a "function" (no name: `NS_BEGIN namespace {}`).
-- ponytail: a class with a macro and several bases is no function either, but an initializer; only
-- a grammar that knows the macro can read that one.
---@return 'class'|'namespace'|nil, TSNode?
local function misparsed(node, source)
  if node:type() ~= 'function_definition' then
    return nil
  end
  local ftype, head = node:field('type')[1], node:field('declarator')[1]
  local kind = ftype and CLASS[ftype:type()] and #ftype:field('body') == 0 and 'class' or nil
  if
    not head
    or head:type() == 'function_declarator'
    or not kind and head:type() ~= 'identifier'
  then
    return nil -- (`struct A API f() {}` is one)
  end
  local name -- one of the words behind the macros is the declarator, the others are in an error
  for part in node:iter_children() do
    local err = part:type() == 'ERROR'
    for i = 0, (err or part:equal(head)) and math.max(part:child_count(), 1) - 1 or -1 do
      local at = err and part:child(i) or part
      local text = at:type() == 'identifier' and vim.treesitter.get_node_text(at, source)
      if at:type() == ':' then
        return kind, name
      elseif not kind and not BEGINS[text] then
        return nil
      elseif not kind or BEGINS[text] then
        kind = BEGINS[text]
      elseif text and text ~= 'final' then
        name = at
      end
    end
  end
  if name or kind == 'namespace' then
    return kind, name
  end
end

--- Whether `err` is an error around the real declarator of a function.
local function wraps(err)
  local inner = err and err:type() == 'ERROR' and err:named_child(0)
  return inner and inner:type() == 'function_declarator'
end

--- What the body `list` belongs to: 'class' or 'namespace' and its name node (nil: anonymous).
---@return 'class'|'namespace'|nil, TSNode?
local function home(list, source)
  local ltype, owner = list:type(), list:parent()
  if ltype == 'field_declaration_list' then
    return 'class', owner:field('name')[1]
  elseif ltype == 'declaration_list' and owner:type() == 'namespace_definition' then
    return 'namespace', owner:field('name')[1]
  elseif ltype == 'compound_statement' then
    return misparsed(owner, source)
  end
end

--- Whether the initializer `name(...)` of a constructor calls a constructor: of its class or a base.
--- nil when the constructor stands outside of its class.
local function initializes_class(init, name, source)
  local fn = init:parent():parent()
  local list = fn:parent()
  while list and list:type() == 'template_declaration' do
    list = list:parent()
  end
  if not list or home(list, source) ~= 'class' then
    return nil
  end
  for child, field in list:parent():iter_children() do
    if field == 'name' and word(child, source) == name then
      return true
    elseif child:type() == 'base_class_clause' then
      for base in child:iter_children() do
        if base:named() and word(base, source) == name then
          return true
        end
      end
    end
  end
  return false
end

--- What the class whose constructor has the initializer `init` stands in, if its name is `name`: the `A` of
--- `A::B::B() : B(1) {}`.
local function outside(init, name, source)
  local node = init:parent():parent():field('declarator')[1]
  node = node and node:field('declarator')[1]
  while node and node:field('name')[1] do
    node = node:field('name')[1]
  end
  if node and word(node, source) == name then
    local _, class = qualified(node)
    return class and select(2, qualified(class))
  end
end

--- Whether the function definition `decl` has no type and is no constructor: `TEST(Suite, Name) { ... }`, the call of a
--- macro.
local function typeless(decl, source)
  local head = decl:type() == 'function_definition' and decl:child(0)
  if
    not head
    or head:type() ~= 'function_declarator'
    or head:field('declarator')[1]:type() ~= 'identifier'
  then
    return false
  end
  local outer = decl
  repeat
    outer = c.around(outer)
  until outer:type() ~= 'template_declaration'
  return home(outer, source) ~= 'class'
end

--- Whether `name` at `node` is such a call where the parser fails: a word in capitals behind the end of something else.
local function bare(node, name, source)
  if name:find('%l') or node:parent():type() ~= 'function_declarator' then
    return false
  end
  local row, col, byte = node:start()
  local from = math.max(row - 5, 0)
  local before = type(source) == 'string' and source:sub(math.max(byte - 300, 0) + 1, byte)
    or type(source) == 'number' and table.concat(
      vim.api.nvim_buf_get_text(source, from, 0, row, col, {}),
      '\n'
    )
    or ''
  before = before:gsub('//[^\n]*', '')
  return before:find('[;{}]%s*$') ~= nil or before:find('%f[^\n]%s*#[^\n]*\n%s*$') ~= nil
end

--- For the name `node` of a constructor or destructor (`A`, `~A`, `n::A::A`): `range`, `kind` and `decl`
--- of a tsl.RefRule.
local function constructor(node, source)
  local parent = node:parent()
  local kind = parent:type() == 'destructor_name' and 'destructor' or 'constructor'
  while
    parent:type() == 'destructor_name'
    or parent:type() == 'qualified_identifier' and is_field(node, 'name')
  do
    node, parent = parent, parent:parent()
  end
  -- (in `MACRO A::A(int a) : b(a) {}` the real declarator is an error before `b(a)`)
  if
    parent:type() == 'function_declarator'
    and is_field(node, 'declarator')
    and not wraps(parent:prev_sibling())
  then
    local decl = c.declaration(node)
    decl = decl:type() == 'ERROR' and decl:parent() or decl
    return not typeless(decl, source)
        and { range = decl, kind = kind, decl = decl:type() ~= 'function_definition' }
      or nil
  elseif
    parent:type() == 'call_expression' and parent:parent():type() == 'expression_statement'
  then
    -- the prototype `A(int);` in a class of `misparsed` is a call to the parser
    local inside, called = home(c.around(parent:parent()), source)
    if inside == 'class' and word(called, source) == word(node, source) then
      return { range = parent, kind = kind, decl = true }
    end
  end
end

--- The name of the operator function at `node`, however it is spaced: `operator==`, `operator bool`.
local function operator(node, source)
  local text = vim.treesitter.get_node_text(node, source)
  text = node:type() == 'operator_cast' and text:match('^[^(]*') or text
  return vim.trim((text:gsub('%s+', ' '):gsub(' ?([^%w_ ]) ?', '%1')))
end

-- declarations a type can be defined in: `struct S { ... } s;`
local HOLDER = { declaration = true, field_declaration = true, type_definition = true }

--- The body or block the declaration `node` stands in.
local function place(node)
  local outer = c.around(node)
  return HOLDER[outer:type()] and c.around(outer) or outer
end

--- Whether the class body `list` has a class called `name`.
local function declares(list, name, source)
  for child in list:iter_children() do
    local spec = child:field('type')[1]
    if spec and CLASS[spec:type()] and word(spec:field('name')[1], source) == name then
      return true
    end
  end
  return false
end

return vim.tbl_extend('force', c, {
  query = c.query .. [[
    (function_declarator declarator: (field_identifier) @local.definition.method)
    (reference_declarator (field_identifier) @local.definition.field)
    (reference_declarator (type_identifier) @local.definition.type)
    ; candidates, judged by `def`: out-of-line `int n::A::f() {}` and `struct n::A {}`,
    ; `namespace a::b::c {}`, and the classes and namespaces of `misparsed`
    (qualified_identifier name: (identifier) @local.definition.method)
    (qualified_identifier name: (type_identifier) @local.definition.type)
    (qualified_identifier name: (operator_name) @local.definition.method)
    (function_declarator declarator: (operator_name) @local.definition.function)
    (operator_cast "operator" @local.definition.method) ; its type is a name of its own
    (union_specifier) @local.scope
    (function_definition declarator: (identifier) @local.definition.type)
    (function_definition (ERROR (identifier) @local.definition.type))
    (friend_declaration (type_identifier) @local.definition.type)
    (nested_namespace_specifier (namespace_identifier) @local.definition.namespace)
    (namespace_alias_definition name: (namespace_identifier) @local.definition.namespace)
    (for_range_loop) @local.scope
    (for_range_loop declarator: (identifier) @local.definition.var)
    (structured_binding_declarator (identifier) @local.definition.var)
    (lambda_capture_initializer left: (identifier) @local.definition.var)
    (variadic_type_parameter_declaration (type_identifier) @local.definition.type)
    (optional_type_parameter_declaration name: (type_identifier) @local.definition.type)
  ]],
  imports = c.imports
    .. [[
    ((using_declaration [
      (qualified_identifier scope: (namespace_identifier) @import.path name: (identifier) @import.name)
      (qualified_identifier (qualified_identifier
        scope: (namespace_identifier) @import.path name: (identifier) @import.name))
      (qualified_identifier (qualified_identifier (qualified_identifier
        scope: (namespace_identifier) @import.path name: (identifier) @import.name)))]) @_using
      (#not-lua-match? @_using "^using%s+namespace")
      (#not-has-parent? @_using field_declaration_list)) ; there it names a base class
    (using_declaration "namespace" [(identifier) (qualified_identifier)] @import.path (#set! import.star))
    (namespace_alias_definition name: (namespace_identifier) @import.alias . (_) @import.path @import.item)
  ]],
  packages = true, -- the path of a `using` is a namespace, never the directory called like it
  -- names in a class or namespace are reached with `x.name` / `X::name` and by bare name inside
  member_scopes = {
    struct_specifier = 'both',
    class_specifier = 'both',
    union_specifier = 'both',
    declaration_list = 'both',
  },
  -- a bare name is often a member defined elsewhere (implicit `this`, a reopened namespace), and
  -- `E::name` or `::name` a top-level one
  qualified = true,
  group = 'c',
  builtin_methods = LIBRARY,
  keywords = KEYWORDS,

  scope = function(node, source)
    local ntype = node:type()
    if ntype == 'function_definition' and misparsed(node, source) then
      return false
    elseif ntype == 'compound_statement' then
      local kind, called = home(node, source)
      return kind and (called and 'both' or false), called -- (`NS_BEGIN namespace {}`: as below)
    elseif
      CLASS[ntype]
      and #node:field('name') == 0
      and #node:parent():field('declarator') == 0
    then
      return false -- `union { int a; };`: its members belong to the class around it
    end
    if ntype == 'function_declarator' then
      -- the stock query makes the declarator of `void A::f(int x) {}` a scope without the body
      return false
    elseif ntype == 'declaration_list' and #node:parent():field('name') == 0 then
      return false -- `namespace { ... }`: its names belong to the scope around it
    elseif ntype == 'parameter_list' then
      return c.scope(node)
    end
  end,

  space = function(node, source)
    local ntype, list = node:type(), node
    if CLASS[ntype] then
      list = node:field('body')[1]
    elseif ntype ~= 'declaration_list' and ntype ~= 'compound_statement' then
      return nil
    end
    local kind, called = nil, nil
    if list then
      kind, called = home(list, source)
    end
    if kind == 'class' then
      return called and word(called, source), list, true
    elseif kind then
      local name = called
          and vim.treesitter
            .get_node_text(called, source)
            :gsub('::%s*inline%s+', '::=')
            :gsub('%s+', '')
        or ''
      return (langs.has(list:parent(), 'inline') and '=' or '') .. name, list
    end
  end,

  def = function(node, kind, name, source)
    local parent = node:parent()
    if parent:type() == 'operator_cast' and node:type() == 'operator' then
      node, parent = parent, parent:parent()
    end
    local op = node:type():find('^operator_') and operator(node, source) or nil
    name = op or name
    local ptype, ntype = parent:type(), node:type()
    if
      TEMPLATE[ptype]
      or ntype == 'nested_namespace_specifier'
      or ntype == 'qualified_identifier'
    then
      return false -- the stock query takes the call `f<int>(1)` and the text `a::b` for definitions
    elseif reserved(name) then
      return false -- in a misparsed class, `public:` is a label and `friend class A;` a variable
    elseif
      ptype:find('type_parameter_declaration$') and parent:parent():parent():type() == 'ERROR'
    then
      return false -- of a template the parser does not see the rest of: no name of the whole file
    end
    local at
    at, kind = c.declared(node, kind, source) -- nil: in an error or a macro, unless `misparsed`
    local apart = false
    if
      ptype == 'qualified_identifier'
      and node:prev_sibling()
      and node:prev_sibling():missing()
    then
      -- `MACRO n::type f();`: the parser puts a `::` before the name
      at, kind, apart = whole(parent), 'function', true
      if at:parent():type() ~= 'function_declarator' then
        return false
      end
    end
    local owner = at and c.declaration(at)
    if ptype == 'init_declarator' and kind == 'var' then -- `void f(T *a, void (*g)(T *a));`, to the parser an object
      local vtype = owner and owner:field('type')[1]
      kind = vtype
          and vtype:type() == 'primitive_type'
          and vim.treesitter.get_node_text(vtype, source) == 'void'
          and 'function'
        or kind
    end
    if ptype == 'nested_namespace_specifier' then
      owner = whole(parent):parent()
      if owner:type() ~= 'namespace_definition' then
        return false -- `namespace x = a::b;`
      end
      local right, left = qualified(node)
      if right then -- the `a` of `namespace a::b::c {}` is declared like any other name
        return { member = true, recv = word(left, source) }
      end
    elseif ptype == 'qualified_identifier' and not apart then
      local recv = word(parent:field('scope')[1], source)
      local top = whole(parent)
      local holder = top:parent()
      if kind == 'type' and is_field(top, 'name') and #holder:field('body') > 0 then
        -- `struct A::B { ... }`: a member of A, known by bare name in its own body
        return { member = true, recv = recv, scope = 'local', lexical = CLASS[holder:type()] }
      elseif recv == name or not (c.names(top) or op and is_field(top, 'declarator')) then
        return false -- a use `a::f(1)`, or the constructor `A::A() {}` naming its class
      end
      owner = c.declaration(top)
      local variable, body = owner:type() == 'declaration', c.around(owner)
      if holder:type() == 'function_declarator' or op then
        -- `void A::f() {}`; without a body `friend void A::f();`
        return { name = op, member = true, recv = recv, decl = variable }
      elseif not variable or body:type() == 'compound_statement' and not home(body, source) then
        return false
      end
      return { kind = 'field', member = true, recv = recv, decl = c.storage(owner, 'extern') } -- `int A::x = 1;`
    elseif
      ptype == 'function_definition' and not op
      or ptype == 'ERROR' and parent:parent() and parent:parent():type() == 'function_definition'
    then
      owner = ptype == 'ERROR' and parent:parent() or parent
      local what, called = misparsed(owner, source)
      if not called or not called:equal(node) then
        return false -- the base class
      end
      kind = what == 'class' and 'type' or what
    elseif not at then
      return false
    elseif ptype == 'function_declarator' and wraps(parent:prev_sibling()) then
      return false -- the `b(a)` of `MACRO A::A(int a) : b(a) {}`
    end

    local otype, outer = owner:type(), place(owner)
    local scope -- a template's scope holds its parameters; what it declares belongs around it
    while outer:type() == 'template_declaration' do
      outer = place(outer)
      scope = outer
    end
    local head = owner:named_child(0) -- in a misparsed class `friend` is the type
    local friend = otype == 'friend_declaration' -- `friend class A;`
    if friend and not langs.has(owner, 'class', 'struct') then
      return false -- `friend A;`
    elseif
      friend
      or outer:type() == 'friend_declaration'
      or head
        and head:type() == 'type_identifier'
        and vim.treesitter.get_node_text(head, source) == 'friend'
    then
      -- a friend belongs to the namespace around the class
      while outer:parent() and home(outer, source) ~= 'namespace' do
        if friend and declares(outer, name, source) then
          return false
        end
        outer = outer:parent()
      end
      scope = outer
      if friend and not outer:parent() then
        return false -- a use of the global name
      end
    end
    local inside, called = home(outer, source)
    if op then
      if
        not (otype == 'function_definition' or otype:find('declaration$'))
        or outer:type() == 'compound_statement' and not inside
      then
        return false -- the call `operator+(a, b)`
      end
      kind = inside == 'class' and 'method' or 'function'
    end
    if
      (kind == 'function' or kind == 'method')
      and inside == 'class'
      and word(called, source) == name
    then
      return false -- a constructor names its class (a "method" when a macro stands before it)
    end
    if
      not op
      and (
        bare(node, name, source)
        or kind == 'function' and name ~= 'main' and typeless(owner, source)
      )
    then
      return false
    end

    local rule = c.rule(at or node, kind, source)
    if rule == false then
      return false
    end
    rule.decl = friend or rule.decl
    if kind == 'macro' or rule.ns == 'label' then
      return rule
    elseif rule.ns == 'tag' then
      rule.ns = nil -- `struct S` and `S` are the same name in C++
      if outer:type() ~= 'translation_unit' then
        rule.weak = nil -- `class A;` in a namespace or class declares A where it stands
      end
    elseif rule.scope == 'global' and inside then
      rule.scope = nil -- in the body of a misparsed class or namespace
    elseif rule.scope == 'global' and kind == 'function' and not scope then
      rule = { kind = 'var' } -- `std::string s(name);` in a body parses like a prototype
    end
    rule.scope = scope or rule.scope
    rule.kind, rule.name = rule.kind or kind, op
    local recv
    if (at or node):type() == 'field_identifier' or op and kind == 'method' then
      -- a member that `x` finds in the class body as well as `this->x`
      rule.lexical = inside == 'class' and CLASS[outer:parent():type()]
      local static = c.storage(owner, 'static') -- defined outside of the class, unless `inline` or with a value
      local elsewhere = static
        and not c.storage(owner, 'inline')
        and #owner:field('default_value') == 0
      rule.decl = (otype == 'field_declaration' or op and otype == 'declaration')
        and (kind == 'method' or elsewhere)
      rule.virtual = kind == 'method'
          and (langs.has(owner, 'virtual') or langs.has((at or node):parent(), 'virtual_specifier'))
        or nil
      if static then
        rule.virtual = false
      end
    elseif otype == 'enumerator' then
      local enum = outer:parent() or outer -- (none in some unfinished code)
      if langs.has(enum, 'class', 'struct') then -- `enum class`: only `E::name`
        rule.member, recv = true, word(enum:field('name')[1], source)
      end
      inside, called = home(place(enum), source)
    end
    rule.recv = recv or word(called, source) or rule.recv
    if inside == 'namespace' and not called then
      rule.private = true -- `namespace { ... }`
    end
    return rule
  end,

  ref = function(node, name, source)
    if reserved(name) then
      return false -- `static_cast<int>(x)` parses as a call of a template
    end
    local right, left = qualified(node)
    if left and word(left, source) == name then
      right, left = qualified(left) -- `A::A`, `n::A::~A` name the class again
    end
    if right then -- looked up in what stands left of the `::` (nothing: the top level), not lexically
      return left
          and vim.tbl_extend(
            'error',
            { member = true, recv = word(left, source) },
            constructor(node, source) or {}
          )
        or { scope = 'global' }
    end
    local rule = constructor(node, source)
    if rule then
      rule.member = false -- a constructor names its class
      return rule
    end
    local parent = node:parent()
    if TEMPLATE[parent:type()] then
      parent = parent:parent()
    end
    if parent:type() == 'field_initializer' and parent:parent():parent() then -- (else the parser lost the constructor)
      local class = initializes_class(parent, name, source)
      if class then
        return { member = false } -- so does the call of one
      elseif class == nil then
        local outer = outside(parent, name, source)
        if outer then
          return { member = true, recv = word(outer, source) }
        end
        return { member = false, ns = 'mod', fallback = true } -- a member or a class: no variable, parameter or function
      end
    end
    rule = c.ref(node, name, source)
    if rule and rule.ns == 'tag' then
      return { types = true }
    end
    return rule
  end,
})
