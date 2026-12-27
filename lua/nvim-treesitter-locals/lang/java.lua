local is_field = require('nvim-treesitter-locals.lang').is_field

--- What the core cannot tell about a declared name: the type whose body it sits in (bodies are
--- the scopes, the name is on the declaration around them), and the declaration itself where the
--- core would take too much for it: after the constants of an enum (`enum_body_declarations` is
--- no container) and for a record component.
---@param node TSNode
---@param source integer|string
---@return tsl.DefRule
local function context(node, source)
  local rule = {}
  local parent = node:parent()
  while parent and parent:type() ~= 'block' do
    local ptype, up = parent:type(), parent:parent()
    if ptype:find('body$') then
      local owner = up:field('name')[1]
      rule.recv = owner and vim.treesitter.get_node_text(owner, source) or nil
      break
    elseif ptype == 'formal_parameters' and up:type() == 'record_declaration' then
      rule.range = node -- the core names the record as owner
      break
    elseif ptype == 'enum_body_declarations' then
      rule.range = rule.range or node
    end
    node, parent = parent, up
  end
  return rule
end

--- Types of the variables and fields declared around `node`, by name; the innermost one wins.
---@param node TSNode
---@param source integer|string
---@return table<string, string>
local function declared_types(node, source)
  local types = {}
  local function declare(declaration)
    local dtype = declaration:field('type')[1]
    if not dtype or declaration:type() == 'method_declaration' then
      return
    end
    local declarators = declaration:field('declarator')
    for _, declarator in ipairs(#declarators > 0 and declarators or { declaration }) do
      local declared = declarator:field('name')[1]
      local name = declared and vim.treesitter.get_node_text(declared, source)
      if name and not types[name] then
        types[name] = vim.treesitter.get_node_text(dtype, source)
      end
    end
  end

  local parent = node:parent()
  while parent and parent:type() ~= 'program' do
    local members = parent:type():find('body') and parent:type() ~= 'constructor_body'
    declare(parent) -- `for (T x : xs)`
    for child in parent:iter_children() do
      if not members and child:equal(node) then
        break -- a local is declared before its use
      elseif child:type() == 'formal_parameters' or child:type() == 'resource_specification' then
        vim.iter(child:named_children()):each(declare)
      else
        declare(child)
      end
    end
    node, parent = parent, parent:parent()
  end
  return types
end

-- types whose `case` labels are constants looked up like any other name
local CONSTANT_TYPES = {}
for name in ('byte char short int long Byte Character Short Integer Long String'):gmatch('%a+') do
  CONSTANT_TYPES[name] = true
end

-- the switch looked at last, for its labels come one after the other
local last_switch, last_types, last_selector ---@type TSNode?, table<string, string>, string?

--- A bare `case NAME:` label: a constant of the enum that is switched over, or an ordinary name.
--- With a selector of unknown type it is taken for an enum constant, unless a variable or field
--- of a constant type has that name.
---@param node TSNode
---@param name string
---@param source integer|string
---@return tsl.RefRule?
local function label_rule(node, name, source)
  local switch = node:parent()
  while switch and switch:type() ~= 'switch_expression' do
    switch = switch:parent()
  end
  if not switch then
    return { member = true } -- broken code
  end
  if not last_switch or not last_switch:equal(switch) then
    last_switch, last_types = switch, declared_types(switch, source)
    local selector = switch:field('condition')[1]:named_child(0)
    last_selector = selector and last_types[vim.treesitter.get_node_text(selector, source)]
    if last_selector == 'var' then
      last_selector = nil
    end
  end
  if CONSTANT_TYPES[last_selector or last_types[name]] then
    return nil
  end
  return { member = true, recv = last_selector and last_selector:match('^[%w_$]+$') }
end

--- Text of a type written with its package (`a.b.C`), nil for any other node. Only the naming
--- convention tells it from a nested type or a field: in an expression, where `x.MAX` is usual,
--- the last name needs a lowercase letter too.
---@param node TSNode?
---@param source integer|string
---@return string?
local function type_path(node, source)
  local ntype = node and node:type()
  if ntype ~= 'field_access' and ntype ~= 'scoped_type_identifier' and ntype ~= 'scoped_identifier' then
    return nil
  end
  local path = vim.treesitter.get_node_text(node, source)
  if not path:find('^[%l_][%w_$.]*%.%u[%w_$]*$') or path:find('^this%.') or path:find('^super%.') then
    return nil
  end
  return (ntype ~= 'field_access' or path:find('%l[%w_$]*$')) and path or nil
end

---@type tsl.Pack
return {
  query = [[
    ; scopes the stock query misses
    (class_declaration) @local.scope
    (interface_declaration) @local.scope
    (record_declaration) @local.scope
    (class_body) @local.scope
    (interface_body) @local.scope
    (annotation_type_body) @local.scope
    (try_with_resources_statement) @local.scope
    (switch_block) @local.scope
    (switch_rule) @local.scope ; `case T t ->` binds `t` for this rule only

    (interface_declaration name: (identifier) @local.definition.type)
    (annotation_type_declaration name: (identifier) @local.definition.type)
    (annotation_type_element_declaration name: (identifier) @local.definition.method)
    (enum_constant name: (identifier) @local.definition.constant)
    (constant_declaration declarator: (variable_declarator name: (identifier) @local.definition.field))
    (record_declaration
      parameters: (formal_parameters (formal_parameter name: (identifier) @local.definition.field)))
    (type_parameter (type_identifier) @local.definition.type)
    (spread_parameter (variable_declarator name: (identifier) @local.definition.parameter))
    (resource name: (identifier) @local.definition.var)
    (instanceof_expression name: (identifier) @local.definition.var)
    (type_pattern (identifier) @local.definition.var)
    (record_pattern_component (identifier) @local.definition.var)
    (labeled_statement . (identifier) @local.definition.label)
  ]],
  -- `import a.b.C;` and `import static a.b.C.m;` bind the last name; `import a.b.*;` and the
  -- file's own package make every name of those files visible. A type inside a path (`a.b.C` of
  -- `import a.b.C.D;`) and a type written with its package anywhere else are listed under their
  -- full name, the receiver `ref` gives to that segment; see `type_path`.
  imports = [[
    (import_declaration (scoped_identifier name: (identifier) @import.name) @import.path . ";")
    (import_declaration [(identifier) (scoped_identifier)] @import.path (asterisk))
    ((import_declaration [(identifier) (scoped_identifier)] @import.path @import.name (asterisk))
      (#lua-match? @import.path "%f[%w_$]%u[^.]*$"))
    ((scoped_identifier scope: (_) @import.path @import.name)
      (#has-ancestor? @import.path import_declaration)
      (#lua-match? @import.path "%f[%w_$]%u[^.]*$"))
    ([(scoped_type_identifier) @import.path @import.name
      (_ name: (scoped_identifier) @import.path @import.name)]
      (#lua-match? @import.path "^[%l_][%w_$.]*%.%u[%w_$]*$"))
    ((field_access) @import.path @import.name
      (#lua-match? @import.path "^[%l_][%w_$.]*%.%u[%w_$]*$")
      (#lua-match? @import.path "%l[%w_$]*$"))
    (package_declaration [(identifier) (scoped_identifier)] @import.path)
  ]],
  declare = 'var %s = %s;',
  -- a local is visible from its own declarator on: no declaration node delays it
  ordered = {},
  member_scopes = {
    class_body = 'both',
    interface_body = 'both',
    enum_body = 'both',
    annotation_type_body = 'both',
    record_declaration = 'both', -- holds the components
  },
  -- `pkg.Type`, an imported nested type or static member (an extern here, a member where it is
  -- defined), and inherited members used bare (externs) all meet the definition by name
  qualified = true,
  ident = '^[%a_$\128-\255][%w_$\128-\255]*$',
  keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum'
    .. ' extends false final finally float for goto if implements import instanceof int interface long native new'
    .. ' null package private protected public return short static strictfp super switch synchronized this throw'
    .. ' throws transient true try void volatile while',

  def = function(node, kind, _, source)
    local parent = node:parent()
    local ptype = parent:type()
    local rule = context(node, source)
    if kind == 'namespace' then
      return false -- `package foo;` defines nothing in this file
    elseif kind == 'import' then
      -- only the last segment of `import a.b.C;` names something, and nothing does in `import a.b.*;`
      if parent:parent():type() ~= 'import_declaration' or not is_field(node, 'name') or parent:next_named_sibling() then
        return false
      end
    elseif ptype == 'inferred_parameters' and parent:parent():type() ~= 'lambda_expression' then
      return false -- arguments of a `super(...)` after other statements, which the parser rejects
    elseif ptype == 'method_declaration' then
      rule.decl = parent:field('body')[1] == nil
    elseif ptype == 'type_parameter' then
      rule.member = false -- `record Box<V>(V value)`: the record's scope holds members
    elseif ptype == 'labeled_statement' then
      rule.ns = 'label'
    elseif ptype == 'instanceof_expression' then
      -- `if (!(o instanceof T t)) return;` binds `t` after the `if`
      local negated = false
      parent = parent:parent()
      while parent:type():find('_expression$') do
        negated = negated or parent:type() == 'unary_expression'
        parent = parent:parent()
      end
      if negated and parent:type() == 'if_statement' then
        rule.scope = 'parent'
      end
    end
    return rule
  end,

  ref = function(node, name, source)
    local parent = node:parent()
    local ptype = parent:type()
    if ptype == 'package_declaration' or (name == 'var' and node:type() == 'type_identifier') then
      return false -- `var x = 1;` names no type
    elseif ptype == 'field_access' then
      if is_field(node, 'field') then
        return { member = true, recv = type_path(parent, source) or type_path(parent:field('object')[1], source) }
      end
    elseif ptype == 'method_invocation' then
      -- methods have their own namespace: `int size = size();`
      if is_field(node, 'name') then
        return { member = true, recv = type_path(parent:field('object')[1], source) }
      end
    elseif ptype == 'method_reference' then
      return node:prev_sibling() and { member = true, recv = type_path(parent:child(0), source) } or nil -- `this::name`
    elseif ptype == 'element_value_pair' then
      return is_field(node, 'key') and { member = true } or nil -- `@A(key = 1)`
    elseif ptype == 'switch_label' then
      return label_rule(node, name, source)
    elseif ptype == 'break_statement' or ptype == 'continue_statement' then
      return { ns = 'label' }
    elseif ptype == 'scoped_identifier' or ptype == 'scoped_type_identifier' or ptype == 'import_declaration' then
      local top = parent
      while top:parent():type() == ptype do
        top = top:parent()
      end
      local owner = ptype == 'import_declaration' and parent or top:parent()
      if owner:type() == 'import_declaration' and name:find('^%u') then
        -- `C` in `import a.b.C.D;` and `import static a.b.C.*;`: see `imports`
        local path = is_field(node, 'name') and parent or node
        return { member = true, recv = vim.treesitter.get_node_text(path, source) }
      elseif ptype ~= 'scoped_type_identifier' and not owner:type():find('annotation$') then
        return false -- `package a.b;`
      elseif name:find('^[%l_]') and vim.treesitter.get_node_text(top, source):find('%.%u') then
        return false -- a package segment of `a.b.C`
      end
      return node:prev_sibling() and { member = true, recv = type_path(parent, source) } or nil -- `Outer.Inner`
    end
  end,
}
