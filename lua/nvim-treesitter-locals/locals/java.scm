; The language pack (lang/java.lua) adds the other type bodies and declarations, resources, patterns
; and labels, and decides what an import binds.

[
  (enum_body)
  (method_declaration)
  (constructor_declaration)
  (lambda_expression)
  (block)
  (if_statement)
  (while_statement)
  (for_statement)
  (enhanced_for_statement)
  (catch_clause)
] @local.scope

(class_declaration name: (identifier) @local.definition.type)
(record_declaration name: (identifier) @local.definition.type)
(enum_declaration name: (identifier) @local.definition.enum)

(method_declaration name: (identifier) @local.definition.method)
; a constructor's name is a use of its class: they are renamed together

(field_declaration declarator: (variable_declarator name: (identifier) @local.definition.field))
(local_variable_declaration declarator: (variable_declarator name: (identifier) @local.definition.var))
(enhanced_for_statement name: (identifier) @local.definition.var)

(formal_parameter name: (identifier) @local.definition.parameter)
(catch_formal_parameter name: (identifier) @local.definition.parameter)
(inferred_parameters (identifier) @local.definition.parameter) ; `(x, y) -> ..`
(lambda_expression parameters: (identifier) @local.definition.parameter) ; `x -> ..`

(import_declaration (scoped_identifier name: (identifier) @local.definition.import))

[
  (identifier)
  (type_identifier)
] @local.reference
