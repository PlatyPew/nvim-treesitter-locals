local js = require('nvim-treesitter-locals.lang.javascript')

-- Types and values share one namespace here: a class is both, and `type T` next to `const T` is rare.
return vim.tbl_extend('force', js, {
  query = js.ecma
    .. [[
    (abstract_class_declaration) @local.scope
    (interface_declaration) @local.scope
    (type_alias_declaration) @local.scope
    (function_signature) @local.scope
    (method_signature) @local.scope
    (abstract_method_signature) @local.scope
    (function_type) @local.scope
    (constructor_type) @local.scope
    (call_signature) @local.scope
    (construct_signature) @local.scope
    (index_signature) @local.scope
    (conditional_type) @local.scope
    (internal_module) @local.scope
    (enum_body) @local.scope

    (abstract_class_declaration name: (type_identifier) @local.definition.class)
    (interface_declaration name: (type_identifier) @local.definition.interface)
    (type_alias_declaration name: (type_identifier) @local.definition.type)
    (enum_declaration name: (identifier) @local.definition.enum)
    (internal_module name: (identifier) @local.definition.namespace)
    (internal_module name: (nested_identifier
      object: (identifier) @local.definition.namespace
      property: (property_identifier) @local.definition.namespace))
    (internal_module name: (nested_identifier
      object: (member_expression
        object: (identifier) @local.definition.namespace
        property: (property_identifier) @local.definition.namespace)
      property: (property_identifier) @local.definition.namespace))
    (nested_identifier property: (property_identifier) @local.reference)
    (import_alias . (identifier) @local.definition.var)
    (assignment_expression "using" left: (identifier) @local.definition.var)
    (function_signature name: (identifier) @local.definition.function)
    (import_require_clause (identifier) @local.definition.import)
    (type_parameter name: (type_identifier) @local.definition.type)
    (mapped_type_clause name: (type_identifier) @local.definition.type)
    (infer_type (type_identifier) @local.definition.type)
    (index_signature name: (identifier) @local.definition.parameter)
    (type_identifier) @local.reference
    (literal_type (string . (string_fragment) @local.reference .) (#lua-match? @local.reference "^[%a_$][%w_$]*$"))

    (public_field_definition name: [(property_identifier) (private_property_identifier)] @local.definition.field)
    (property_signature name: (property_identifier) @local.definition.field)
    (method_signature name: (property_identifier) @local.definition.method)
    (abstract_method_signature name: (property_identifier) @local.definition.method)
    (enum_body name: (property_identifier) @local.definition.field)
    (enum_assignment name: (property_identifier) @local.definition.field)
  ]],
  imports = js.imports
    .. [[
    (import_statement (import_require_clause (identifier) @import.alias source: (string) @import.path))
  ]],
})
