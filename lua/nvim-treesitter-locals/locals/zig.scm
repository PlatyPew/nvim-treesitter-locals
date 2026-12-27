; The language pack (lang/zig.lua) adds the scopes of expressions, imports and error sets, and tells
; the declared name of a `variable_declaration` from the other names in it.

[
  (function_declaration)
  (struct_declaration)
  (enum_declaration)
  (block)
  (if_statement)
  (for_statement)
  (while_statement)
] @local.scope

(variable_declaration (identifier) @local.definition.var)
(variable_declaration (identifier) @local.definition.type
  [(struct_declaration) (enum_declaration) (union_declaration) (opaque_declaration) (error_set_declaration)])
(function_declaration name: (identifier) @local.definition.function)
[
  (struct_declaration (function_declaration name: (identifier) @local.definition.method))
  (enum_declaration (function_declaration name: (identifier) @local.definition.method))
  (union_declaration (function_declaration name: (identifier) @local.definition.method))
  (opaque_declaration (function_declaration name: (identifier) @local.definition.method))
]
(parameter name: (identifier) @local.definition.parameter)
(payload (identifier) @local.definition.var)
(container_field name: (identifier) @local.definition.field)
(block_label (identifier) @local.definition)

(identifier) @local.reference
