local is_field = require('nvim-treesitter-locals.lang').is_field

--- Whether declaration `node` carries the anonymous keyword `token` (`pub`, `extern`).
local function has(node, token)
  for child in node:iter_children() do
    if child:type() == token then
      return true
    end
  end
  return false
end

---@type tsl.Pack
return {
  query = [[
    [(union_declaration) (opaque_declaration) (function_signature) (switch_case) (catch_expression)
     (errdefer_statement) (else_clause) (labeled_statement) (labeled_type_expression)
     (if_expression) (for_expression) (while_expression) (switch_expression)] @local.scope

    (error_set_declaration (identifier) @local.definition.field)
    (variable_declaration (identifier) @local.definition.import
      [(builtin_function (builtin_identifier) @_f)
       (field_expression object: (builtin_function (builtin_identifier) @_f))]
      (#eq? @_f "@import"))
  ]],
  ordered = { variable_declaration = true },
  member_scopes = {
    struct_declaration = 'both',
    enum_declaration = 'both',
    union_declaration = 'both',
    opaque_declaration = 'both',
  },
  qualified = true,
  keywords = 'addrspace align allowzero and anyframe anytype asm break callconv catch comptime const continue defer else enum errdefer error export extern fn for if inline linksection noalias noinline nosuspend opaque or orelse packed pub resume return struct suspend switch test threadlocal try union unreachable var volatile while',

  def = function(node)
    local parent = node:parent()
    local ptype = parent:type()
    if ptype == 'variable_declaration' then
      local kw = node:prev_sibling()
      if not kw or (kw:type() ~= 'const' and kw:type() ~= 'var') then
        return false -- `x = 1;`, `_ = x;` and the value of `const a = b;` are plain uses
      end
      return { private = not has(parent, 'pub'), decl = has(parent, 'extern') }
    elseif ptype == 'function_declaration' then
      return { private = not has(parent, 'pub'), decl = not parent:field('body')[1] }
    elseif ptype == 'container_field' then
      return is_field(node, 'name') and { member = true } -- the stock query also defines the type
    elseif ptype == 'error_set_declaration' then
      return { member = true }
    elseif ptype == 'parameter' then
      return { private = true } -- only reaches the top level while its function is unfinished
    elseif ptype == 'payload' then
      -- `const v = if (opt) |x| x else 0;`: visible inside the declaration
      return { ordered = false, private = true }
    elseif ptype == 'block_label' then
      return { ns = 'label', kind = 'label' }
    end
  end,

  ref = function(node)
    local ptype = node:parent():type()
    if ptype == 'field_expression' then
      return is_field(node, 'member') and { member = true } or nil -- `a.b`, `.b`
    elseif ptype == 'error_type' then
      return { member = true } -- `error.Bad`
    elseif ptype == 'break_label' then
      return { ns = 'label' }
    elseif ptype == 'asm_output_item' or ptype == 'asm_input_item' then
      if not node:prev_named_sibling() then
        return false -- `[ret] "={r0}" (x)`: `ret` names an operand of the template
      end
    end
  end,
}
