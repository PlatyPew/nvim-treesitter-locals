; The language pack (lang/c.lua) adds tags of unions, enumerators and pointer or array fields, and
; decides what a definition really is.

[
  (function_definition)
  (preproc_function_def)
  (compound_statement)
  (for_statement)
  (if_statement)
  (while_statement)
  (do_statement)
  (switch_statement)
] @local.scope

; `int f(void)`; `int x, *p, v[2] = ..`: the name is a child of its (innermost) declarator
(function_declarator declarator: (identifier) @local.definition.function)
(function_declarator declarator: (parenthesized_declarator (identifier) @local.definition.function))
(declaration declarator: (identifier) @local.definition.var)
(init_declarator declarator: (identifier) @local.definition.var)
(pointer_declarator declarator: (identifier) @local.definition.var)
(array_declarator declarator: (identifier) @local.definition.var)
(parameter_declaration declarator: (identifier) @local.definition.parameter)

(preproc_def name: (identifier) @local.definition.macro)
(preproc_function_def name: (identifier) @local.definition.macro)

(struct_specifier name: (type_identifier) @local.definition.type)
(enum_specifier name: (type_identifier) @local.definition.type)
(type_definition declarator: (type_identifier) @local.definition.type)
(field_declaration declarator: (field_identifier) @local.definition.field)
(labeled_statement label: (statement_identifier) @local.definition)

[
  (identifier)
  (type_identifier)
  (field_identifier)
  (statement_identifier)
] @local.reference
