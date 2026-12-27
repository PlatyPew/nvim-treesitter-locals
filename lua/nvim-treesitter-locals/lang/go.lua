local is_field = require('nvim-treesitter-locals.lang').is_field

-- Literal types whose `key: value` keys are expressions, not field names.
local EXPR_KEYS = { map_type = true, slice_type = true, array_type = true, implicit_length_array_type = true }

--- Type node of a `{...}` literal; for an elided one (`[]T{{...}}`) the element type of the outer
--- literal. nil when unknown (the outer type is a named type).
local function literal_type(value)
  local parent = value:parent()
  if parent:type() == 'composite_literal' then
    return parent:field('type')[1]
  end
  local holder = parent:parent() -- parent is a literal_element inside a keyed_element or literal_value
  local outer = literal_type(holder:type() == 'keyed_element' and holder:parent() or holder)
  return outer and outer:field(outer:type() == 'map_type' and 'value' or 'element')[1]
end

---@type tsl.Pack
return {
  query = [[
    [(type_spec) (type_alias) (function_type) (method_elem) (type_switch_statement) (select_statement)
     (expression_case) (default_case) (type_case) (communication_case)] @local.scope

    (field_declaration name: (field_identifier) @local.definition.field)
    (method_elem name: (field_identifier) @local.definition.method)
    (type_alias name: (type_identifier) @local.definition.type)
    (type_parameter_declaration name: (identifier) @local.definition.parameter)
    (method_declaration receiver: (parameter_list (parameter_declaration type: [
      (generic_type type_arguments: (type_arguments (type_elem (type_identifier) @local.definition.parameter)))
      (pointer_type (generic_type type_arguments: (type_arguments (type_elem (type_identifier) @local.definition.parameter))))
    ])))
    (type_switch_statement alias: (expression_list (identifier) @local.definition.var))
    (receive_statement left: (expression_list (identifier) @local.definition.var))
    (import_spec name: (package_identifier) @local.definition.import)
    (labeled_statement label: (label_name) @local.definition.label)
    (label_name) @local.reference
  ]],
  -- parameter_list: a parameter is visible after its own list, so the package in `func f(url string,
  -- v url.Values)` is not the parameter, and `g := func(x int) { x }` does not wait for the `:=`.
  ordered = {
    short_var_declaration = true,
    var_spec = true,
    const_spec = true,
    range_clause = true,
    receive_statement = true,
    parameter_list = true,
  },
  qualified = true,
  keywords = 'break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var',

  def = function(node)
    local parent = node:parent()
    local ptype = parent:type()
    if node:type() == 'label_name' then
      return { ns = 'label' }
    elseif ptype == 'package_clause' then
      return { ns = 'package' } -- `package main` is not `func main`
    elseif ptype == 'type_spec' or ptype == 'type_alias' then
      -- a type declared inside a function is visible from its name on
      return { ordered = parent:parent():parent():type() ~= 'source_file' }
    elseif ptype == 'expression_list' then
      local stmt = parent:parent()
      local stype = stmt:type()
      if (stype == 'range_clause' or stype == 'receive_statement') and stmt:child(1):type() ~= ':=' then
        return false -- `for k = range xs`, `case k = <-ch`: assignment
      end
    end
  end,

  ref = function(node)
    local ntype = node:type()
    if ntype == 'label_name' then
      return { ns = 'label' }
    elseif ntype ~= 'identifier' and ntype ~= 'type_identifier' then
      return -- node:parent() is slow in big files; selector fields and packages need no rule
    end
    local parent = node:parent()
    local ptype = parent:type()
    if ptype == 'qualified_type' then
      return is_field(node, 'name') and { member = true } or nil -- `pkg.Type`
    elseif ptype == 'literal_element' and is_field(parent, 'key') then
      -- ponytail: `Named{k: v}` is taken as a struct literal; a named map/slice type with a
      -- variable key needs the type's declaration, which a pack cannot look up by name.
      local t = literal_type(parent:parent():parent())
      return { member = not (t and EXPR_KEYS[t:type()]) }
    end
  end,
}
