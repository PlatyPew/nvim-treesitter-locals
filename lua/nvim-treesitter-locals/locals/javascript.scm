; inherits: ecma

(formal_parameters (identifier) @local.definition.parameter)
(field_definition property: [(property_identifier) (private_property_identifier)] @local.definition.field)
; `this.x = 1`: often the only declaration of a field (TypeScript requires a real one)
(assignment_expression left: (member_expression
  object: (this)
  property: (property_identifier) @local.definition.field))
