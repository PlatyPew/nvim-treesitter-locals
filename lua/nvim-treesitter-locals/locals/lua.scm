; The language pack (lang/lua.lua) adds fields, labels and the branches of an `if`.

[
  (chunk)
  (do_statement)
  (while_statement)
  (repeat_statement)
  (for_statement)
  (function_declaration)
  (function_definition)
] @local.scope

; `x = 1`, `local x`, `for k, v in`; `M.x = 1`
(variable_list name: (identifier) @local.definition.var)
(variable_list name: (dot_index_expression field: (identifier) @local.definition.var))

(for_numeric_clause name: (identifier) @local.definition.var)

(parameters name: (identifier) @local.definition.parameter)

(function_declaration name: [
  (identifier) @local.definition.function
  (dot_index_expression field: (identifier) @local.definition.function)
  (method_index_expression method: (identifier) @local.definition.method)
])

(identifier) @local.reference
