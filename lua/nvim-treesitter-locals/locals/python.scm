; The language pack (lang/python.lua) adds lambdas, generator expressions, `as`, `case` and names in
; tuples and lists on the left of an assignment.

[
  (function_definition)
  (class_definition)
  (list_comprehension)
  (set_comprehension)
  (dictionary_comprehension)
] @local.scope

(function_definition name: (identifier) @local.definition.function)
(class_definition name: (identifier) @local.definition.type)
(class_definition body: (block [
  (function_definition name: (identifier) @local.definition.method)
  (decorated_definition definition: (function_definition name: (identifier) @local.definition.method))
  (expression_statement (assignment left: (identifier) @local.definition.field))
]))

; `import a.b` binds `a`
(import_statement name: (dotted_name . (identifier) @local.definition.import))
(import_from_statement name: (dotted_name (identifier) @local.definition.import))
(aliased_import alias: (identifier) @local.definition.import)

(parameters [
  (identifier) @local.definition.parameter
  (list_splat_pattern (identifier) @local.definition.parameter)
  (dictionary_splat_pattern (identifier) @local.definition.parameter)
])
(typed_parameter . (identifier) @local.definition.parameter)
; also those of a lambda
(default_parameter name: (identifier) @local.definition.parameter)
(typed_default_parameter name: (identifier) @local.definition.parameter)

(assignment left: (identifier) @local.definition.var)
(assignment left: (attribute object: (identifier) attribute: (identifier) @local.definition.field))
(named_expression name: (identifier) @local.definition.var)
(for_statement left: (identifier) @local.definition.var)
(for_in_clause left: (identifier) @local.definition.var)

(identifier) @local.reference
