; inherits: ecma

; `name` is the label in a tuple type, `[first: string, n?: number]`
(required_parameter [pattern: (identifier) name: (identifier)] @local.definition.parameter)
(optional_parameter [pattern: (identifier) name: (identifier)] @local.definition.parameter)
