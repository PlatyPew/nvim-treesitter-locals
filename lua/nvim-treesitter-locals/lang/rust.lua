local is_field = require('nvim-treesitter-locals.lang').is_field

local USE = { scoped_identifier = true, use_as_clause = true, scoped_use_list = true, use_list = true, use_wildcard = true }

--- Whether `node` is a path starting at `crate::`, `self::` or `super::`.
local function local_path(node)
  local root = node:field('path')[1]
  local rtype = root and root:type()
  return rtype == 'crate' or rtype == 'self' or rtype == 'super'
end

---@type tsl.Pack
return {
  query = [[
    ; items with generics or parameters the stock query leaves at file level
    [(trait_item) (union_item) (type_item) (mod_item) (function_signature_item) (function_type)] @local.scope
    ; the body, not the item, is the member scope: `impl<T>` parameters stay lexical
    (impl_item body: (declaration_list) @local.scope)
    (trait_item body: (declaration_list) @local.scope)

    (static_item name: (identifier) @local.definition.var)
    (type_item name: (type_identifier) @local.definition.type)
    (union_item name: (type_identifier) @local.definition.type)
    (trait_item name: (type_identifier) @local.definition.interface)
    (associated_type name: (type_identifier) @local.definition.type)
    (function_signature_item name: (identifier) @local.definition.function)
    (type_parameter name: (type_identifier) @local.definition.parameter)
    (const_parameter name: (identifier) @local.definition.parameter)
    (lifetime_parameter (lifetime (identifier) @local.definition.parameter))
    (loop_expression (label (identifier) @local.definition.label))
    (for_expression (label (identifier) @local.definition.label))
    (while_expression (label (identifier) @local.definition.label))
    (block (label (identifier) @local.definition.label))

    ; pattern bindings
    (field_pattern name: (shorthand_field_identifier) @local.definition.var)
    (field_pattern pattern: (identifier) @local.definition.var)
    (slice_pattern (identifier) @local.definition.var)
    (reference_pattern (identifier) @local.definition.var)
    (ref_pattern (identifier) @local.definition.var)
    (mut_pattern (identifier) @local.definition.var)
    (captured_pattern . (identifier) @local.definition.var)
    ; ponytail: `None =>` / `MAX =>` parse like a binding; lower case is taken as one
    ((match_pattern . (identifier) @local.definition.var) (#lua-match? @local.definition.var "^[a-z_]"))
    ((or_pattern (identifier) @local.definition.var) (#lua-match? @local.definition.var "^[a-z_]"))
    ; ...and upper case inside a pattern as a constant or unit variant: `(None, x)`, `Some(MAX)`
    ((tuple_pattern (identifier) @local.definition.constant) (#lua-match? @local.definition.constant "^[A-Z]"))
    ((tuple_struct_pattern (identifier) @local.definition.constant) (#lua-match? @local.definition.constant "^[A-Z]"))
    ((slice_pattern (identifier) @local.definition.constant) (#lua-match? @local.definition.constant "^[A-Z]"))
    ((reference_pattern (identifier) @local.definition.constant) (#lua-match? @local.definition.constant "^[A-Z]"))
    ((field_pattern pattern: (identifier) @local.definition.constant) (#lua-match? @local.definition.constant "^[A-Z]"))
  ]],
  -- a binding is visible after its `let` statement / `if let` condition
  ordered = { let_declaration = true, let_condition = true },
  member_scopes = { declaration_list = 'member', mod_item = 'both' },
  qualified = true,
  keywords = 'as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while abstract become box do final macro override priv try typeof unsized virtual yield',

  def = function(node, kind)
    local parent = node:parent()
    local ptype = parent:type()
    if kind == 'constant' or ptype == 'tuple_struct_pattern' and is_field(node, 'type') or ptype == 'scoped_identifier' and kind == 'var' then
      return false -- `(None, x)`, `Some(x)`, `if let a::B = x`: the stock query takes these for bindings
    elseif ptype == 'label' or ptype == 'lifetime' then
      return { ns = ptype, private = true }
    elseif kind == 'parameter' then
      return { private = true } -- private: only at file level when the parser lost the item around it
    elseif ptype == 'macro_definition' then
      return { ns = 'macro' }
    elseif ptype == 'enum_variant' then
      return { member = true }
    elseif ptype == 'function_signature_item' then
      return { decl = true }
    elseif ptype == 'mod_item' then
      return { decl = parent:field('body')[1] == nil } -- `mod name;`
    elseif kind == 'import' then
      local use = parent
      while use:type() ~= 'use_declaration' and use:type() ~= 'extern_crate_declaration' do
        use = use:parent()
      end
      local mod = use:parent():parent()
      if mod and mod:type() == 'mod_item' then
        return false -- not a member of the module: a use of the outer name
      end
    elseif kind == 'var' then
      local binder, alt = parent, false
      while binder:type():find('_pattern$') do
        alt = alt or binder:type() == 'or_pattern'
        binder = binder:parent()
      end
      local btype = binder:type()
      -- parameters, match arms, `for` patterns and items are visible in their whole scope.
      -- ponytail: so is `if let A(x) | B(x) = e`, else its two `x` would be two symbols
      return {
        ordered = btype == 'let_declaration' or btype == 'let_condition' and not alt,
        private = btype ~= 'const_item' and btype ~= 'static_item',
      }
    end
  end,

  ref = function(node)
    local parent = node:parent()
    local ptype = parent:type()
    local outer = parent
    while outer:type() == 'token_tree' or outer:type() == 'scoped_identifier' do
      outer = outer:parent()
    end
    local use, list = parent, nil -- the statement a path sits in and its innermost `{...}`
    while USE[use:type()] do
      list = list or use:type() == 'use_list' and use
      use = use:parent()
    end
    if outer:type() == 'attribute' then
      return false -- `#[cfg(test)]`, `#[test]` never name an item of the file
    elseif list and list:parent():type() == 'scoped_use_list' and not local_path(list:parent()) then
      return { member = true } -- `use a::{b as c, d::e}`: `b`, `d`, `e` live in `a`, not in this file
    elseif ptype == 'scoped_identifier' or ptype == 'scoped_type_identifier' then
      if local_path(parent) and (use:type() == 'use_declaration' or ptype == 'scoped_type_identifier') then
        return nil -- `use crate::helper`: an item of this file, or a free name
      end
      -- ponytail: `crate::env::set()` in a body is a member too, lexically it would bind to a
      -- local `env`; make it lexical again once a reference can be resolved at file level only
      return (is_field(node, 'name') or local_path(parent)) and { member = true } or nil
    elseif ptype == 'type_binding' then
      return is_field(node, 'name') and { member = true } or nil -- `Iterator<Item = T>`
    elseif ptype == 'label' or ptype == 'lifetime' then
      return { ns = ptype }
    elseif ptype == 'macro_invocation' then
      return is_field(node, 'macro') and { ns = 'macro' } or nil
    elseif ptype == 'token_tree' then
      local prev, next = node:prev_sibling(), node:next_sibling()
      local sep = prev and prev:type()
      if sep == '.' or sep == '::' then
        return { member = true } -- `println!("{}", v.len())`
      end
      return next and next:type() == '!' and { ns = 'macro' } or nil -- `m!(inner!(x))`
    end
  end,
}
