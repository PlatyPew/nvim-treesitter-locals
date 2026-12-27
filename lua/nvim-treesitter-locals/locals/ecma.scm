; Shared by javascript, typescript and tsx. The language packs (lang/javascript.lua and
; lang/typescript.lua) add classes, destructuring, labels, object keys and everything about types.

[
  (statement_block)
  (function_declaration)
  (function_expression)
  (arrow_function)
  (method_definition)
  (for_statement)
  (for_in_statement)
  (catch_clause)
] @local.scope

(variable_declarator name: (identifier) @local.definition.var)
(function_declaration name: (identifier) @local.definition.function)
(arrow_function parameter: (identifier) @local.definition.parameter)

(import_specifier (identifier) @local.definition.import)
(namespace_import (identifier) @local.definition.import)

(method_definition name: (property_identifier) @local.definition.method)

[
  (identifier)
  (shorthand_property_identifier)
] @local.reference
