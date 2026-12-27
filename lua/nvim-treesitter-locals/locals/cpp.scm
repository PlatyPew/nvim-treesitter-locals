; inherits: c
; The language pack (lang/cpp.lua) adds methods, names with `::`, range loops and structured
; bindings, and decides what a definition really is.

[
  (class_specifier)
  (struct_specifier)
  (declaration_list)
  (template_declaration)
  (lambda_expression)
  (catch_clause)
  (requires_expression)
] @local.scope

(class_specifier name: (type_identifier) @local.definition.type)
(alias_declaration name: (type_identifier) @local.definition.type)
(concept_definition name: (identifier) @local.definition.type)
(type_parameter_declaration (type_identifier) @local.definition.type)
(namespace_definition name: (namespace_identifier) @local.definition.namespace)

; `int &x`, `int x = 1` and `int... x` as parameters
(reference_declarator (identifier) @local.definition.var)
(variadic_declarator (identifier) @local.definition.parameter)
(optional_parameter_declaration declarator: (identifier) @local.definition.parameter)

(namespace_identifier) @local.reference
