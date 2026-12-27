; The language pack (lang/rust.lua) adds to these and decides what a definition really is.

[
  (block)
  (function_item)
  (closure_expression)
  (struct_item)
  (enum_item)
  (impl_item)
  (if_expression)
  (while_expression)
  (loop_expression)
  (for_expression)
  (match_arm)
] @local.scope

(function_item name: (identifier) @local.definition.function)
(function_item
  name: (identifier) @local.definition.method
  parameters: (parameters (self_parameter)))
(struct_item name: (type_identifier) @local.definition.type)
(enum_item name: (type_identifier) @local.definition.type)
(enum_variant name: (identifier) @local.definition.field)
(field_declaration name: (field_identifier) @local.definition.field)
(const_item name: (identifier) @local.definition.var)
(mod_item name: (identifier) @local.definition.namespace)
(macro_definition name: (identifier) @local.definition.macro)

; imports
(use_declaration argument: (identifier) @local.definition.import)
(use_declaration argument: (scoped_identifier name: (identifier) @local.definition.import))
(use_as_clause alias: (identifier) @local.definition.import)
(use_list (identifier) @local.definition.import)
(extern_crate_declaration name: (identifier) @local.definition.import)

; bindings
(self_parameter (self) @local.definition.var)
(parameter pattern: (identifier) @local.definition.var)
(closure_parameters (identifier) @local.definition.var)
(let_declaration pattern: (identifier) @local.definition.var)
(let_condition pattern: (identifier) @local.definition.var)
(for_expression pattern: (identifier) @local.definition.var)
(tuple_pattern (identifier) @local.definition.var)
(tuple_struct_pattern (identifier) @local.definition.var)

[
  (identifier)
  (type_identifier)
  (field_identifier)
  (shorthand_field_identifier)
] @local.reference
