local is_field = require('nvim-treesitter-locals.lang').is_field

-- `struct S`, `union U`, `enum E` (and `class C` for the C++ pack built on this one)
local TAGS = { struct_specifier = true, union_specifier = true, enum_specifier = true, class_specifier = true }

--- The declaration a declared name belongs to: its first ancestor that is not a declarator.
---@param node TSNode
---@return TSNode
local function declaration(node)
  local n = node:parent()
  while n:type():find('_declarator$') do
    n = n:parent()
  end
  return n
end

--- Whether a declaration carries the storage class `word` (`static`, `extern`).
local function storage(decl, word)
  for child in decl:iter_children() do
    if child:type() == 'storage_class_specifier' and child:child(0):type() == word then
      return true
    end
  end
  return false
end

---@type tsl.Pack
return {
  declaration = declaration, -- shared with the C++ pack
  query = [[
    (union_specifier name: (type_identifier) @local.definition.type body: (_))
    (enumerator name: (identifier) @local.definition.var)
    (pointer_declarator declarator: (type_identifier) @local.definition.type)
    (array_declarator declarator: (type_identifier) @local.definition.type)
    (function_declarator declarator: (type_identifier) @local.definition.type)
    (pointer_declarator declarator: (field_identifier) @local.definition.field)
    (array_declarator declarator: (field_identifier) @local.definition.field)
    (preproc_params (identifier) @local.definition.parameter)

    ; parameters of prototypes, function pointers and function typedefs end with their declarator
    ((function_declarator parameters: (parameter_list) @local.scope) @_fn
      (#not-has-parent? @_fn function_definition pointer_declarator reference_declarator))
    (declaration declarator: (pointer_declarator
      declarator: (function_declarator parameters: (parameter_list) @local.scope)))
    (field_declaration declarator: (pointer_declarator
      declarator: (function_declarator parameters: (parameter_list) @local.scope)))
    (parameter_declaration declarator: (pointer_declarator
      declarator: (function_declarator parameters: (parameter_list) @local.scope)))
    ((function_declarator parameters: (parameter_list) @local.scope) @_fn
      (#has-parent? @_fn pointer_declarator reference_declarator)
      (#not-has-ancestor? @_fn function_definition))
  ]],
  ordered = {}, -- a variable is visible right after its own name: `int x = x;` is the new x
  merge_exports = true,
  keywords = 'auto break case char const continue default do double else enum extern float for goto if inline int long register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while',

  def = function(node, kind)
    local owner = declaration(node)
    local otype = owner:type()
    if otype == 'labeled_statement' then
      return { ns = 'label', kind = 'label' }
    elseif kind == 'macro' then
      return { scope = 'global' } -- `#define` ignores blocks
    elseif TAGS[otype] then
      if #owner:field('body') == 0 then
        -- `struct S s;` declares the tag only when no `struct S { ... }` is in sight
        return { ns = 'tag', weak = true, decl = true }
      end
      return { ns = 'tag' }
    elseif kind == 'var' and otype:find('parameter_declaration$') then
      return { kind = 'parameter' } -- `char *s`, `int v[]`, `int (*cb)(int)`
    elseif otype == 'declaration' or otype == 'function_definition' then
      if owner:parent():type() == 'function_definition' then
        return { ordered = false } -- K&R `int f(a) int a; { }`: also names the `a` in the list
      end
      local decl = kind == 'function' and otype == 'declaration' or storage(owner, 'extern')
      -- a prototype or `extern` inside a function body still names the global
      local block = decl and owner:parent():type() == 'compound_statement'
      return {
        private = storage(owner, 'static'),
        decl = decl,
        scope = block and 'global' or nil,
      }
    end
  end,

  ref = function(node)
    local parent = node:parent()
    local ptype = parent:type()
    if ptype == 'call_expression' and is_field(node, 'function') then
      parent = parent:parent() -- `__attribute__((format(printf, 1, 2)))`
    end
    local gnu = parent:type() == 'argument_list' and parent:parent():type() == 'attribute_specifier'
    if gnu or ptype == 'attribute' then
      return false -- `__attribute__((unused))`, `[[nodiscard]]`: not a name of the program
    elseif ptype == 'goto_statement' then
      return { ns = 'label' }
    elseif TAGS[ptype] and is_field(node, 'name') then
      return { ns = 'tag' } -- `enum E e;`
    end
  end,
}
