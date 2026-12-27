local is_field = require('nvim-treesitter-locals.lang').is_field

---@type tsl.Pack
return {
  query = [[
    ; scopes the stock query misses
    (class_declaration) @local.scope
    (interface_declaration) @local.scope
    (record_declaration) @local.scope
    (class_body) @local.scope
    (interface_body) @local.scope
    (annotation_type_body) @local.scope
    (try_with_resources_statement) @local.scope
    (switch_block) @local.scope
    (switch_rule) @local.scope ; `case T t ->` binds `t` for this rule only

    (interface_declaration name: (identifier) @local.definition.type)
    (annotation_type_declaration name: (identifier) @local.definition.type)
    (annotation_type_element_declaration name: (identifier) @local.definition.method)
    (enum_constant name: (identifier) @local.definition.constant)
    (constant_declaration declarator: (variable_declarator name: (identifier) @local.definition.field))
    (record_declaration
      parameters: (formal_parameters (formal_parameter name: (identifier) @local.definition.field)))
    (type_parameter (type_identifier) @local.definition.type)
    (spread_parameter (variable_declarator name: (identifier) @local.definition.parameter))
    (resource name: (identifier) @local.definition.var)
    (instanceof_expression name: (identifier) @local.definition.var)
    (type_pattern (identifier) @local.definition.var)
    (record_pattern_component (identifier) @local.definition.var)
    (labeled_statement . (identifier) @local.definition.label)
  ]],
  -- a local is visible from its own declarator on: no declaration node delays it
  ordered = {},
  member_scopes = {
    class_body = 'both',
    interface_body = 'both',
    enum_body = 'both',
    annotation_type_body = 'both',
    record_declaration = 'both', -- holds the components
  },
  qualified = true, -- `pkg.Type`
  keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum'
    .. ' extends false final finally float for goto if implements import instanceof int interface long native new'
    .. ' null package private protected public return short static strictfp super switch synchronized this throw'
    .. ' throws transient true try void volatile while',

  def = function(node, kind)
    local parent = node:parent()
    local ptype = parent:type()
    if kind == 'import' then
      -- only the last segment of `import a.b.C;` names something, and nothing does in `import a.b.*;`
      local decl = parent:parent()
      if decl:type() ~= 'import_declaration' or not is_field(node, 'name') or parent:next_named_sibling() then
        return false
      end
      if decl:child(1):type() == 'static' then
        return { member = true, decl = true, kind = 'method' }
      end
    elseif ptype == 'method_declaration' then
      return { decl = parent:field('body')[1] == nil }
    elseif ptype == 'labeled_statement' then
      return { ns = 'label' }
    elseif ptype == 'instanceof_expression' then
      -- `if (!(o instanceof T t)) return;` binds `t` after the `if`
      local negated = false
      parent = parent:parent()
      while parent:type():find('_expression$') do
        negated = negated or parent:type() == 'unary_expression'
        parent = parent:parent()
      end
      if negated and parent:type() == 'if_statement' then
        return { scope = 'parent' }
      end
    end
  end,

  ref = function(node)
    local ptype = node:parent():type()
    if ptype == 'field_access' then
      return is_field(node, 'field') and { member = true } or nil
    elseif ptype == 'method_invocation' then
      -- methods have their own namespace: `int size = size();`
      return is_field(node, 'name') and { member = true } or nil
    elseif ptype == 'method_reference' or ptype == 'scoped_type_identifier' then
      return node:prev_sibling() and { member = true } or nil -- `this::name`, `Outer.Inner`
    elseif ptype == 'element_value_pair' then
      return is_field(node, 'key') and { member = true } or nil -- `@A(key = 1)`
    elseif ptype == 'switch_label' then
      return { member = true } -- `case RED:` an enum constant (or a constant field)
    elseif ptype == 'break_statement' or ptype == 'continue_statement' then
      return { ns = 'label' }
    elseif ptype == 'scoped_identifier' then
      local top = node:parent()
      while top:type() == 'scoped_identifier' do
        top = top:parent()
      end
      if not top:type():find('annotation$') then
        return false -- `package a.b;`
      end
      return node:prev_sibling() and { member = true } or nil -- `@Outer.Inner`
    end
  end,
}
