local is_field = require('nvim-treesitter-locals.lang').is_field
local c = require('nvim-treesitter-locals.lang.c')

local CLASS = { struct_specifier = true, class_specifier = true }
-- parents of a forward declaration `class A;`
local FORWARD =
  { declaration_list = true, template_declaration = true, field_declaration_list = true }
local TEMPLATE = { template_function = true, template_method = true, template_type = true }

--- The right side of `::` (`a::name`, `a::name<T>`, the `b` of `a::b::c`) is looked up in what
--- stands on the left, never lexically.
local function qualified(node)
  local parent = node:parent()
  if TEMPLATE[parent:type()] and is_field(node, 'name') then
    node, parent = parent, parent:parent()
  end
  if parent:type() == 'nested_namespace_specifier' then
    return node:prev_sibling() ~= nil or parent:parent():type() == 'nested_namespace_specifier'
  elseif parent:type() ~= 'qualified_identifier' then
    return false
  end
  return is_field(node, 'name') or is_field(parent, 'name') and parent:parent():type() == 'qualified_identifier'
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

local pack = vim.tbl_extend('force', c, {
  query = c.query .. [[
    (function_declarator declarator: (field_identifier) @local.definition.method)
    ; ponytail: `namespace a::b::c` names three levels; a fourth needs one more pattern
    (namespace_definition name: (nested_namespace_specifier (namespace_identifier) @local.definition.namespace))
    (namespace_definition name: (nested_namespace_specifier
      (nested_namespace_specifier (namespace_identifier) @local.definition.namespace)))
    (namespace_alias_definition name: (namespace_identifier) @local.definition.namespace)
    (for_range_loop) @local.scope
    (for_range_loop declarator: (identifier) @local.definition.var)
    (structured_binding_declarator (identifier) @local.definition.var)
    (lambda_capture_initializer left: (identifier) @local.definition.var)
    (variadic_type_parameter_declaration (type_identifier) @local.definition.type)
    (optional_type_parameter_declaration name: (type_identifier) @local.definition.type)
  ]],
  -- names in a class or namespace are reached with `x.name` / `X::name` and by bare name inside
  member_scopes = { struct_specifier = 'both', class_specifier = 'both', declaration_list = 'both' },
  group = 'c',
  keywords = c.keywords
    .. ' alignas alignof bool catch class concept const_cast constexpr decltype delete dynamic_cast explicit export false friend mutable namespace new noexcept nullptr operator private protected public reinterpret_cast requires static_cast template this throw true try typeid typename using virtual',

  def = function(node, kind)
    local ptype = node:parent():type()
    if TEMPLATE[ptype] or node:type() == 'nested_namespace_specifier' then
      return false -- the stock query takes the call `f<int>(1)` and the text `a::b` for definitions
    elseif ptype == 'nested_namespace_specifier' then
      -- only the `a` of `namespace a::b::c {}` is a top-level name
      local outermost = node:parent():parent():type() == 'namespace_definition'
      return { member = node:prev_sibling() ~= nil or not outermost }
    elseif ptype == 'qualified_identifier' then
      return { member = true, kind = kind == 'function' and 'method' or kind } -- `void A::f() {}`
    end
    local owner = c.declaration(node)
    local otype, outer = owner:type(), owner:parent() or owner
    if kind == 'function' and outer:type() == 'field_declaration_list' then
      return false -- a constructor names its class
    end

    local rule = c.def(node, kind) or {}
    if rule.ns == 'tag' then
      rule.ns = nil -- `struct S` and `S` are the same name in C++
      if rule.weak and FORWARD[outer:type()] then
        rule.weak = nil -- `class A;` declares A where it stands; `friend class A;` only names it
      end
    elseif rule.scope == 'global' and kind == 'function' then
      rule = { kind = 'var' } -- `std::string s(name);` in a body parses like a prototype
    end
    if node:type() == 'field_identifier' then
      if outer:type() == 'field_declaration_list' and CLASS[outer:parent():type()] then
        rule.member = false -- bound in the class body, so `x` finds it as well as `this->x`
      end
      rule.decl = otype == 'field_declaration' and kind == 'method'
    elseif otype == 'enumerator' then
      rule.member = has(outer:parent(), 'class', 'struct') or nil -- `enum class`: only `E::name`
    elseif otype:find('parameter_declaration$') then
      -- the stock query makes the declarator of `void A::f(int x) {}` a scope without the body
      local name = outer:parent():field('declarator')[1]
      name = name and name:type() == 'qualified_identifier' and name:field('name')[1]
      if name and name:type() == 'identifier' then
        rule.scope = 'parent'
      end
    elseif outer:type() == 'template_declaration' then
      -- ponytail: a name can leave only one scope, so a template is bound at the top level or,
      -- inside a namespace/class, by member name only. Exact once the core can skip a scope.
      if outer:parent():type() == 'translation_unit' then
        rule.scope = 'global'
      elseif CLASS[otype] then
        rule.scope = 'local' -- the injected class name: visible in its own body at least
      else
        rule.member = true
      end
    elseif outer:parent() and outer:parent():type() == 'namespace_definition' then
      rule.private = rule.private or #outer:parent():field('name') == 0 -- `namespace { ... }`
    end
    return rule
  end,

  ref = function(node)
    if qualified(node) then
      return { member = true }
    end
    local rule = c.ref(node)
    if rule and rule.ns == 'tag' then
      return nil
    end
    return rule
  end,
})
pack._query = nil -- the parsed query cached for C
return pack
