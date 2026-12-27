local is_field = require('nvim-treesitter-locals.lang').is_field

local SCOPE = {
  class_definition = 'class',
  function_definition = 'function',
  lambda = 'function',
  generator_expression = 'comprehension',
  list_comprehension = 'comprehension',
  set_comprehension = 'comprehension',
  dictionary_comprehension = 'comprehension',
}

--- 'class', 'function' or 'comprehension' for the nearest such ancestor, nil at module level.
local function enclosing(node)
  local parent = node:parent()
  while parent do
    if SCOPE[parent:type()] then
      return SCOPE[parent:type()]
    end
    parent = parent:parent()
  end
end

-- `global x` / `nonlocal x`: assignments to x in that function bind outside it. A pack cannot read
-- names, so the query pairs them up, one pattern per nesting depth.
-- ponytail: 12 levels (about five nested blocks); walk the function body in `def` once packs are
-- given the name.
local function declared(stmt, kind)
  local pattern = ([[
    ((block (STMT (identifier) @_name) OPEN [
      (assignment left: [(identifier) @CAP (pattern_list (identifier) @CAP)])
      (for_statement left: [(identifier) @CAP (pattern_list (identifier) @CAP)])
      (aliased_import alias: (identifier) @CAP)
    ] CLOSE) (#eq? @_name @CAP))
  ]]):gsub('STMT', stmt):gsub('CAP', 'local.definition.' .. kind)
  local out = {}
  for depth = 0, 12 do
    out[#out + 1] = pattern:gsub('OPEN', ('(_ '):rep(depth)):gsub('CLOSE', (')'):rep(depth))
  end
  return table.concat(out)
end

--- Whether a `global`/`nonlocal` statement of the function around `node` can govern it. The query
--- above also reaches into nested functions, which have their own locals.
local function governed(node, stmt)
  local parent = node:parent()
  while parent and not SCOPE[parent:type()] do
    if parent:type() == 'block' then
      for child in parent:iter_children() do
        if child:type() == stmt then
          return true
        end
      end
    end
    parent = parent:parent()
  end
  return false
end

---@type tsl.Pack
return {
  query = [[
    (lambda) @local.scope
    (generator_expression) @local.scope
    (lambda_parameters (identifier) @local.definition.parameter)
    (lambda_parameters (list_splat_pattern (identifier) @local.definition.parameter))
    (lambda_parameters (dictionary_splat_pattern (identifier) @local.definition.parameter))

    (pattern_list [(identifier) @local.definition.var (list_splat_pattern (identifier) @local.definition.var)])
    (tuple_pattern [(identifier) @local.definition.var (list_splat_pattern (identifier) @local.definition.var)])
    (list_pattern [(identifier) @local.definition.var (list_splat_pattern (identifier) @local.definition.var)])
    (assignment left: (pattern_list (attribute attribute: (identifier) @local.definition.field)))

    (as_pattern_target [
      (identifier) @local.definition.var
      (_ (identifier) @local.definition.var)])

    (case_pattern (dotted_name . (identifier) @local.definition.var .))
    (keyword_pattern (dotted_name . (identifier) @local.definition.var .))
    (case_pattern (as_pattern (identifier) @local.definition.var))
    (splat_pattern (identifier) @local.definition.var)

    (type_alias_statement left: (type [
      (identifier) @local.definition.type
      (generic_type . (identifier) @local.definition.type)]))
    (function_definition type_parameters: (type_parameter (type [
      (identifier) @local.definition.typeparam
      (splat_type (identifier) @local.definition.typeparam)
      (constrained_type . (type (identifier) @local.definition.typeparam))])))
    (typed_parameter [(list_splat_pattern (identifier) @local.definition.parameter)
      (dictionary_splat_pattern (identifier) @local.definition.parameter)])
  ]] .. declared('global_statement', 'global') .. declared('nonlocal_statement', 'nonlocal'),

  member_scopes = { class_definition = 'member' },
  qualified = true,
  keywords = 'False None True and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield',

  def = function(node, kind)
    local parent = node:parent()
    local ptype = parent:type()
    if kind == 'global' or kind == 'nonlocal' then
      if not governed(node, kind .. '_statement') then
        return { kind = 'var' }
      elseif kind == 'global' then
        return { kind = 'var', scope = 'global' }
      end
      return { kind = 'var', scope = 'parent', range = node }
    elseif kind == 'import' then
      if ptype == 'dotted_name' and node:prev_sibling() and parent:parent():type() == 'import_statement' then
        return { member = true, kind = 'field', decl = true } -- `import os.path` binds only `os`
      end
      -- the stock query makes the import statement a scope of its own
      return { scope = enclosing(node) and 'parent' or 'global' }
    elseif node:type() == 'as_pattern_target' then
      return false -- stock captures the wrapper (`(a, b)`), the query above the names inside
    elseif ptype == 'attribute' then
      return is_field(node, 'attribute') and { member = true } -- the receiver is a plain reference
    elseif ptype == 'subscript' then
      return false -- `d[k] = 1` in a class body
    elseif ptype == 'default_parameter' or ptype == 'typed_default_parameter' or ptype == 'named_expression' then
      if not is_field(node, 'name') then
        return false -- stock also captures the value of `a=b` / `(a := b)`
      elseif ptype == 'named_expression' and enclosing(node) == 'comprehension' then
        return { scope = 'parent', range = node } -- `:=` in a comprehension binds in the function around it
      end
    elseif ptype == 'assignment' and not parent:field('right')[1] then
      return { decl = true } -- `x: int`
    end
  end,

  ref = function(node)
    local parent = node:parent()
    local ptype = parent:type()
    if ptype == 'attribute' then
      return is_field(node, 'attribute') and { member = true } or nil
    elseif ptype == 'keyword_argument' then
      return is_field(node, 'name') and { member = true } or nil
    elseif ptype == 'keyword_pattern' then
      return { member = true } -- `x` in `case Point(x=px)`
    elseif ptype == 'dotted_name' then
      local outer = parent:parent()
      local otype = outer:type()
      if otype == 'aliased_import' and outer:parent():type() == 'import_from_statement' then
        return { ns = 'import' } -- `c` in `from m import c as d`: a name of the other module
      elseif otype:find('import') then
        return false -- module path
      elseif node:prev_sibling() then
        return { member = true } -- `RED` in `case Color.RED | Color.BLUE`
      end
    end
  end,
}
