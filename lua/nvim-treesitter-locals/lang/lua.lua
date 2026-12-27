local is_field = require('nvim-treesitter-locals.lang').is_field

--- `local f = function` / `M.f = function`: a single name assigned a function literal.
local function assigns_function(list)
  local stmt = list:parent()
  local values = stmt and stmt:type() == 'assignment_statement' and stmt:named_child(1)
  local first = values and list:named_child_count() == 1 and values:named_child(0)
  return first and first:type() == 'function_definition' or false
end

---@type tsl.Pack
return {
  query = [[
    (variable_declaration (variable_list name: (identifier) @local.definition.var))
    (field name: (identifier) @local.definition.field)
    (label_statement (identifier) @local.definition.var)
  ]],
  imports = [[
    (function_call
      name: (identifier) @_fn (#eq? @_fn "require")
      arguments: (arguments . (string content: (string_content) @import.path) .))
    (variable_declaration (assignment_statement
      (variable_list . name: (identifier) @import.name .)
      (expression_list . value: (function_call
        name: (identifier) @_fn (#eq? @_fn "require")
        arguments: (arguments . (string content: (string_content) @import.path) .)) .)))
  ]],
  declare = 'local %s = %s',
  ordered = { variable_declaration = true },
  ordered_root = true,
  keywords = 'and break do else elseif end false for function goto if in local nil not or repeat return then true until while',

  def = function(node, kind)
    local parent = node:parent()
    local ptype = parent:type()
    if ptype == 'dot_index_expression' or ptype == 'method_index_expression' then
      local fn = kind == 'var' and assigns_function(parent:parent())
      return { member = true, kind = fn and 'function' or kind == 'var' and 'field' or kind }
    elseif ptype == 'field' then
      return { member = true, kind = parent:field('value')[1]:type() == 'function_definition' and 'method' or 'field' }
    elseif ptype == 'label_statement' then
      return { ns = 'label', kind = 'label' }
    elseif ptype == 'function_declaration' then
      if parent:child(0):type() == 'local' then
        return { private = true }
      end
      return { weak = true } -- `function f()` assigns a global, or an existing local
    elseif ptype == 'variable_list' then
      local stmt = parent:parent()
      local declared = stmt:type() == 'variable_declaration'
        or stmt:type() == 'assignment_statement' and stmt:parent():type() == 'variable_declaration'
      if declared then
        return { private = true, kind = assigns_function(parent) and 'function' or nil }
      elseif stmt:type() == 'assignment_statement' then
        return { weak = true, kind = assigns_function(parent) and 'function' or nil }
      end
    end
  end,

  ref = function(node)
    local ptype = node:parent():type()
    if ptype == 'dot_index_expression' then
      return is_field(node, 'field') and { member = true } or nil
    elseif ptype == 'method_index_expression' then
      return is_field(node, 'method') and { member = true } or nil
    elseif ptype == 'goto_statement' then
      return { ns = 'label' }
    elseif ptype == 'attribute' then
      return false -- `<const>`, `<close>`
    end
  end,
}
