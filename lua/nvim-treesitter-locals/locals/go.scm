; The language pack (lang/go.lua) adds the clauses of switch and select, fields, interface methods,
; type parameters, imports and labels.

[
  (function_declaration)
  (method_declaration)
  (func_literal)
  (block)
  (if_statement)
  (for_statement)
  (expression_switch_statement)
] @local.scope

(function_declaration name: (identifier) @local.definition.function)
(method_declaration name: (field_identifier) @local.definition.method)
(type_spec name: (type_identifier) @local.definition.type)

; Parameters and constants are `var` too: only that kind is visible from its declaration on.
(parameter_declaration name: (identifier) @local.definition.var)
(variadic_parameter_declaration name: (identifier) @local.definition.var)
(const_spec name: (identifier) @local.definition.var)
(var_spec name: (identifier) @local.definition.var)
(short_var_declaration left: (expression_list (identifier) @local.definition.var))
(range_clause left: (expression_list (identifier) @local.definition.var))

[
  (identifier)
  (type_identifier)
  (field_identifier)
  (package_identifier)
] @local.reference
