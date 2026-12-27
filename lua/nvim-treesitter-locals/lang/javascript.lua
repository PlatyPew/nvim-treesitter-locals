local is_field = require('nvim-treesitter-locals.lang').is_field

-- Valid for javascript, typescript and tsx.
local ecma = [[
  (generator_function_declaration) @local.scope
  (generator_function) @local.scope
  (class) @local.scope
  (switch_body) @local.scope

  (generator_function_declaration name: (identifier) @local.definition.function)
  (function_expression name: (identifier) @local.definition.function)
  (generator_function name: (identifier) @local.definition.function)
  (class_declaration name: (_) @local.definition.class)
  (class name: (_) @local.definition.class)
  (variable_declarator name: (identifier) @local.definition.function value: [(arrow_function) (function_expression)])
  (import_clause (identifier) @local.definition.import)
  (variable_declarator
    name: [
      (identifier) @local.definition.import
      (object_pattern [
        (shorthand_property_identifier_pattern) @local.definition.import
        (pair_pattern value: (identifier) @local.definition.import)
      ])
    ]
    value: (call_expression function: (identifier) @_f (#eq? @_f "require")))
  (export_specifier alias: (identifier) @local.definition.var)
  (namespace_export (identifier) @local.definition.var)

  (for_in_statement kind: _ left: (identifier) @local.definition.var)
  (catch_clause parameter: (identifier) @local.definition.parameter)
  (array_pattern (identifier) @local.definition.var)
  (assignment_pattern left: (identifier) @local.definition.var)
  (object_pattern (shorthand_property_identifier_pattern) @local.definition.var)
  (object_assignment_pattern left: (shorthand_property_identifier_pattern) @local.definition.var)
  (pair_pattern value: (identifier) @local.definition.var)
  (rest_pattern (identifier) @local.definition.var)

  (labeled_statement label: (statement_identifier) @local.definition.label)
  (break_statement label: (statement_identifier) @local.reference)
  (continue_statement label: (statement_identifier) @local.reference)

  (method_definition name: (private_property_identifier) @local.definition.method)
  (pair key: (property_identifier) @local.definition.field)
  (assignment_expression left: (member_expression
    object: (_) @_e (#any-of? @_e "exports" "module.exports")
    property: (property_identifier) @local.definition.field))
  (member_expression property: [(property_identifier) (private_property_identifier)] @local.reference)
  (pair_pattern key: (property_identifier) @local.reference)
]]
-- Not valid for typescript (no JSX there).
-- A lowercase tag (`<form>`) is an intrinsic element: a name of its own, never the variable `form`.
local jsx = [[
  (jsx_attribute (property_identifier) @local.reference)
  ([(jsx_opening_element name: (identifier) @local.definition.label)
    (jsx_closing_element name: (identifier) @local.definition.label)
    (jsx_self_closing_element name: (identifier) @local.definition.label)]
    (#lua-match? @local.definition.label "^%l"))
]]

local function set(names)
  local t = {}
  for name in names:gmatch('%S+') do
    t[name] = true
  end
  return t
end

local MEMBER = set('property_identifier private_property_identifier')
local PATTERN = set('array_pattern object_pattern pair_pattern assignment_pattern object_assignment_pattern rest_pattern')
local PARAM = set('formal_parameters required_parameter optional_parameter arrow_function catch_clause')
local BLOCK = set('statement_block for_statement for_in_statement catch_clause switch_body')
local FUNCTION = set(
  'function_declaration function_expression arrow_function method_definition generator_function_declaration'
    .. ' generator_function class_static_block internal_module module'
)
local MODIFIER = set('accessibility_modifier readonly override_modifier')
local TYPE_SCOPE = set(
  'function_type constructor_type index_signature method_signature call_signature construct_signature'
)

--- Where a `var` is bound: it belongs to the function (or file), not to the block it is written in.
-- ponytail: DefRule.scope reaches one scope up at most, so a `var` nested two or more blocks deep
-- inside a function stays in its block. Needs a core way to name the target scope.
local function var_scope(node)
  local depth = 0
  node = node:parent()
  while node do
    local t = node:type()
    if FUNCTION[t] then
      return depth == 2 and 'parent' or nil
    elseif BLOCK[t] then
      depth = depth + 1
    end
    node = node:parent()
  end
  return depth > 0 and 'global' or nil
end

--- Top-level names of a file without import/export are globals; in a module they are private.
-- Asked once per top-level definition, so the answer is kept for the last tree.
local last_root, last_module
local function is_module(node)
  local root = node:tree():root()
  if not (last_root and last_root:equal(root)) then
    last_root, last_module = root, false
    for child in root:iter_children() do
      local t = child:type()
      if t == 'import_statement' or t == 'export_statement' then
        last_module = true
        break
      end
    end
  end
  return last_module
end

---@type tsl.Pack
return {
  ecma = ecma,
  jsx = jsx,
  query = ecma .. jsx,
  group = 'ecma',
  qualified = true, -- `import * as ns` / `require()`: `ns.name`
  keywords = 'await break case catch class const continue debugger default delete do else enum export extends false'
    .. ' finally for function if implements import in instanceof interface let new null package private protected'
    .. ' public return static super switch this throw true try typeof var void while with yield',

  def = function(node, kind)
    local parent = node:parent()
    local ptype = parent:type()
    if MEMBER[node:type()] then
      return { member = true, kind = kind == 'function' and 'method' or kind == 'var' and 'field' or kind }
    elseif ptype == 'labeled_statement' then
      return { ns = 'label', private = true }
    elseif ptype:find('^jsx_') then
      return { ns = 'jsx', private = true }
    elseif ptype == 'import_specifier' then
      -- `{ orig as alias }`: `orig` names the export of the other module, it binds nothing here
      return parent:field('alias')[1] and is_field(node, 'name') and { ns = 'module' } or nil
    elseif ptype == 'export_specifier' or ptype == 'namespace_export' then
      return { ns = 'module', scope = 'global' } -- `export { a as b }`: `b` is only visible outside
    elseif ptype == 'function_expression' or ptype == 'generator_function' or ptype == 'class' then
      return { scope = 'local' } -- the name of a function/class expression is only visible inside
    elseif ptype == 'infer_type' then
      -- `T extends (a: infer A) => infer R ? R : 0`: bound by the conditional type
      -- ponytail: one scope up at most, like `var_scope`
      local depth, n = 0, parent:parent()
      while n and n:type() ~= 'conditional_type' do
        depth = depth + (TYPE_SCOPE[n:type()] and 1 or 0)
        n = n:parent()
      end
      return { scope = depth == 1 and 'parent' or nil }
    end

    local decl = parent
    while PATTERN[decl:type()] do
      decl = decl:parent()
    end
    local dtype = decl:type()
    if PARAM[dtype] then
      if dtype == 'required_parameter' or dtype == 'optional_parameter' then
        if decl:parent():type() == 'tuple_type' then
          return { ns = 'label', kind = 'label', private = true } -- `[first: string, n?: number]`
        end
        if ptype == dtype and not is_field(node, 'pattern') then
          return false -- stock typescript query: the default value in `(a = b)`
        end
        for child in decl:iter_children() do
          if MODIFIER[child:type()] then
            return { member = true, kind = 'field' } -- `constructor(private x: T)`
          end
        end
      end
      return { kind = 'parameter' }
    end

    local stmt, var = decl, false
    if dtype == 'variable_declarator' then
      stmt = decl:parent()
      var = stmt:type() == 'variable_declaration'
    elseif dtype == 'for_in_statement' then
      local keyword = decl:field('kind')[1]
      if not keyword then
        return false -- `for ([a, b] of list)` assigns
      end
      var = keyword:type() == 'var'
    elseif ptype ~= dtype then
      return false -- destructuring assignment: `[a, b] = [b, a]`
    end

    local scope = var and var_scope(node) or nil
    local outer = stmt:parent() or stmt -- broken code: a name directly under the root
    local ambient = outer:type() == 'ambient_declaration' -- `declare function f(): void`
    if ambient or outer:type() == 'expression_statement' then
      outer = outer:parent()
    end
    local top = scope == 'global' or outer:type() == 'program'
    return {
      scope = scope,
      decl = ambient or dtype == 'function_signature' or nil,
      private = top and is_module(node),
    }
  end,

  ref = function(node)
    local ntype = node:type()
    local parent = node:parent()
    if ntype == 'private_property_identifier' then
      return { member = true }
    elseif ntype == 'statement_identifier' then
      return { ns = 'label' }
    elseif parent:type() == 'jsx_namespace_name' then
      return false -- `<svg:rect xlink:href>` names no variable
    elseif ntype == 'type_identifier' then
      return parent:type() == 'nested_type_identifier' and is_field(node, 'name') and { member = true } or nil
    elseif parent:type() == 'export_specifier' and parent:parent():parent():field('source')[1] then
      return { ns = 'module' } -- `export { a } from './m'` does not use the local `a`
    end
  end,
}
