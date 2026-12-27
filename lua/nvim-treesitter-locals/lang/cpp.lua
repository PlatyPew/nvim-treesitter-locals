local is_field = require('nvim-treesitter-locals.lang').is_field
local c = require('nvim-treesitter-locals.lang.c')

local CLASS = { struct_specifier = true, class_specifier = true }
local TEMPLATE = { template_function = true, template_method = true, template_type = true }
local KEYWORDS = c.keywords
  .. ' alignas alignof bool catch class concept const_cast constexpr decltype delete dynamic_cast explicit export false friend mutable namespace new noexcept nullptr operator private protected public reinterpret_cast requires static_cast template this throw true try typeid typename using virtual'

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
  return (' ' .. KEYWORDS .. ' '):find(' ' .. name .. ' ', 1, true) ~= nil
end

--- Whether `node` stands right of a `::` (`a::name`, `a::name<T>`, the `b` of `a::b::c`), and
--- the node left of it: nil for `::name`.
local function qualified(node)
  local parent = node:parent()
  if parent:type() == 'destructor_name' or TEMPLATE[parent:type()] and is_field(node, 'name') then
    node, parent = parent, parent:parent()
  end
  if parent:type() == 'dependent_name' then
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
  return sep ~= nil, sep and sep:prev_sibling()
end

--- Outermost of the nested nodes of one type around `node`: the whole `a::b::c`.
local function whole(node)
  while node:parent():type() == node:type() do
    node = node:parent()
  end
  return node
end

--- Whether `node` has a keyword child like the `class` of `enum class`.
local function has(node, a, b)
  for child in node:iter_children() do
    if child:type() == a or child:type() == b then
      return true
    end
  end
  return false
end

--- The parser reads a class or namespace after an unknown macro as a function: `class API A {}`,
--- `class API A : public B {}`, `NS_BEGIN namespace n {}`. Kind and name of such a "function".
-- ponytail: a class with a macro and several bases is no function either, but an initializer; only
-- a grammar that knows the macro can read that one.
---@return 'class'|'namespace'|nil, TSNode?
local function misparsed(node, source)
  if node:type() ~= 'function_definition' then
    return nil
  end
  local kind, head = 'class', node:field('type')[1]
  if not (head and CLASS[head:type()] and #head:field('body') == 0) then
    kind, head = 'namespace', node:field('declarator')[1]
    if not (head and head:type() == 'identifier' and vim.treesitter.get_node_text(head, source) == kind) then
      return nil
    end
  end
  local name = head:next_sibling()
  if name and name:type() == 'ERROR' then
    name = name:named_child(0)
  end
  if name and name:type() == 'identifier' then
    return kind, name
  end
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

-- declarations a type can be defined in: `struct S { ... } s;`
local HOLDER = { declaration = true, field_declaration = true, type_definition = true }

--- The body or block the declaration `node` stands in.
local function place(node)
  local outer = c.around(node)
  return HOLDER[outer:type()] and c.around(outer) or outer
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
    (function_definition declarator: (identifier) @local.definition.type)
    (function_definition (ERROR . (identifier) @local.definition.type))
    (nested_namespace_specifier (namespace_identifier) @local.definition.namespace)
    (namespace_alias_definition name: (namespace_identifier) @local.definition.namespace)
    (for_range_loop) @local.scope
    (for_range_loop declarator: (identifier) @local.definition.var)
    (structured_binding_declarator (identifier) @local.definition.var)
    (lambda_capture_initializer left: (identifier) @local.definition.var)
    (variadic_type_parameter_declaration (type_identifier) @local.definition.type)
    (optional_type_parameter_declaration name: (type_identifier) @local.definition.type)
  ]],
  imports = c.imports .. [[
    (using_declaration (qualified_identifier
      scope: (namespace_identifier) @import.path name: (identifier) @import.name))
    (namespace_alias_definition name: (namespace_identifier) @import.name . (_) @import.path)
  ]],
  declare = 'auto %s = %s;',
  -- names in a class or namespace are reached with `x.name` / `X::name` and by bare name inside
  member_scopes = { struct_specifier = 'both', class_specifier = 'both', declaration_list = 'both' },
  -- a bare name is often a member defined elsewhere (implicit `this`, a reopened namespace), and
  -- `E::name` or `::name` a top-level one
  qualified = true,
  group = 'c',
  keywords = KEYWORDS,

  scope = function(node, source)
    local ntype = node:type()
    if ntype == 'function_definition' and misparsed(node, source) then
      return false
    elseif ntype == 'compound_statement' and home(node, source) then
      return 'both'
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

  def = function(node, kind, name, source)
    local parent = node:parent()
    local ptype, ntype = parent:type(), node:type()
    if TEMPLATE[ptype] or ntype == 'nested_namespace_specifier' or ntype == 'qualified_identifier' then
      return false -- the stock query takes the call `f<int>(1)` and the text `a::b` for definitions
    end
    local owner = c.declaration(node)
    if ptype == 'nested_namespace_specifier' then
      owner = whole(parent):parent()
      if owner:type() ~= 'namespace_definition' then
        return false -- `namespace x = a::b;`
      end
      local right, left = qualified(node)
      if right then -- the `a` of `namespace a::b::c {}` is declared like any other name
        return { member = true, recv = word(left, source) }
      end
    elseif ptype == 'qualified_identifier' then
      local recv = word(parent:field('scope')[1], source)
      local top = whole(parent)
      local holder = top:parent()
      if kind == 'type' and is_field(top, 'name') and #holder:field('body') > 0 then
        -- `struct A::B { ... }`: a member of A, known by bare name in its own body
        return { member = true, recv = recv, scope = 'local', lexical = CLASS[holder:type()] }
      elseif recv == name or holder:type() ~= 'function_declarator' or not is_field(top, 'declarator') then
        return false -- a use `a::f(1)`, or the constructor `A::A() {}` naming its class
      end
      -- `void A::f() {}`; without a body `friend void A::f();`
      return { member = true, recv = recv, decl = c.declaration(top):type() == 'declaration' }
    elseif ptype == 'function_definition' or ptype == 'ERROR' then
      owner = ptype == 'ERROR' and parent:parent() or parent
      local what, called = misparsed(owner, source)
      if not called or not called:equal(node) then
        return false -- the base class
      end
      kind = what == 'class' and 'type' or what
    end

    local otype, outer = owner:type(), place(owner)
    local scope -- a template's scope holds its parameters; what it declares belongs around it
    while outer:type() == 'template_declaration' do
      outer = place(outer)
      scope = outer
    end
    if outer:type() == 'friend_declaration' then
      -- a friend function belongs to the namespace around the class
      repeat
        outer = outer:parent()
      until not outer:parent() or home(outer, source) == 'namespace'
      scope = outer
    end
    local inside, called = home(outer, source)
    if kind == 'function' and inside == 'class' and word(called, source) == name then
      return false -- a constructor names its class
    end

    local rule = c.def(node, kind, name, source)
    if rule == false or rule and rule.ns == 'label' and reserved(name) then
      return false -- (the "label" is the `public:` of a misparsed class)
    end
    rule = rule or {}
    if kind == 'macro' or rule.ns == 'label' then
      return rule
    elseif rule.ns == 'tag' then
      rule.ns = nil -- `struct S` and `S` are the same name in C++
      if outer:type() ~= 'translation_unit' then
        rule.weak = nil -- `class A;` in a namespace or class declares A where it stands
      end
    elseif rule.scope == 'global' and inside then
      rule.scope = nil -- in the body of a misparsed class or namespace
    elseif rule.scope == 'global' and kind == 'function' then
      rule = { kind = 'var' } -- `std::string s(name);` in a body parses like a prototype
    end
    rule.scope = scope or rule.scope
    rule.kind = rule.kind or kind
    local recv
    if ntype == 'field_identifier' then
      -- a member that `x` finds in the class body as well as `this->x`
      rule.lexical = inside == 'class' and CLASS[outer:parent():type()]
      rule.decl = otype == 'field_declaration' and kind == 'method'
    elseif otype == 'enumerator' then
      local enum = outer:parent()
      if has(enum, 'class', 'struct') then -- `enum class`: only `E::name`
        rule.member, recv = true, word(enum:field('name')[1], source)
      end
      inside, called = home(place(enum), source)
    end
    rule.recv = recv or word(called, source)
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
      return left and { member = true, recv = word(left, source) } or { scope = 'global' }
    end
    local rule = c.ref(node)
    if rule and rule.ns == 'tag' then
      return nil
    end
    return rule
  end,
})
