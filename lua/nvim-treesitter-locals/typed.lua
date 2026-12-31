-- What the code says about the type of a declared name, read from the syntax tree: the type written
-- with it, or the value it is made from. What those names mean is up to definition.lua.

local ts = vim.treesitter
local set = require('nvim-treesitter-locals.lang').set

local M = {}

---@class tsl.Written
---@field type? TSNode the type of the variable, or of what the function returns
---@field value? TSNode what the variable is set to
---@field unset? true a variable without a value

-- What stands around a declared name: declarators, and patterns that take the whole value.
local WRAPS = set(
  'pointer_declarator reference_declarator array_declarator function_declarator init_declarator'
    .. ' parenthesized_declarator attributed_declarator variable_declarator qualified_identifier rest_pattern mut_pattern'
    .. ' ref_pattern reference_pattern list_splat_pattern dictionary_splat_pattern member_expression attribute'
)
-- The fields a declared name is in. (Some have none: see `written`.)
local DECLARED = set('declarator name pattern left property attribute')
-- Declarations with the name behind a type that has no field of its own, all of them Java.
local BEHIND = set(
  'spread_parameter catch_formal_parameter instanceof_expression type_pattern record_pattern_component'
)
local VALUE =
  { assignment = 'right', assignment_expression = 'right', short_var_declaration = 'right' }
for holder in
  pairs(
    set(
      'variable_declarator init_declarator var_spec const_spec let_declaration const_item static_item'
        .. ' public_field_definition field_definition named_expression resource required_parameter'
    )
  )
do
  VALUE[holder] = 'value'
end
local INFERRED = set('auto var') -- a word in the place of the type

local function field_of(node, parent)
  for child, field in parent:iter_children() do
    if child:equal(node) then
      return field
    end
  end
end

--- The value for `node`, one of the names in a Go declaration `a, b := x, y`.
local function same_place(node, names, values)
  for i, name in ipairs(#names == #values and names or {}) do
    if name:equal(node) then
      return values[i]
    end
  end
end

--- What is written where `node` is declared or set. nil when that is not so, or not alone: `a, b = f()`.
---@param node TSNode a name
---@param source integer|string
---@return tsl.Written?
function M.written(node, source)
  local value, result
  local parent = node:parent()
  while parent and (WRAPS[parent:type()] or parent:type() == 'expression_list') do
    local ptype, field = parent:type(), field_of(node, parent)
    if
      field and not DECLARED[field]
      or ptype == 'function_declarator' and node:type() == 'parenthesized_declarator'
    then
      return nil -- (`User (*callback)(int)`)
    elseif VALUE[ptype] then
      value = parent:field('value')[1]
      result = result or parent:field('type')[1]
    elseif ptype == 'function_declarator' then
      for child in parent:iter_children() do
        result = child:type() == 'trailing_return_type' and child or result
      end
    elseif ptype == 'expression_list' then
      local right = parent:parent():field('right')[1]
      if parent:parent():type() ~= 'short_var_declaration' or not right then
        return nil
      end
      return { value = same_place(node, parent:named_children(), right:named_children()) }
    end
    node, parent = parent, parent:parent()
    if
      ptype == 'variable_declarator'
      and parent
      and #parent:field('type') == 0
      and not BEHIND[parent:type()]
    then -- JavaScript
      return {
        type = result or value and value:field('return_type')[1],
        value = value,
        unset = not value or nil,
      }
    end
  end
  if not parent then
    return nil
  end
  local ptype, field = parent:type(), field_of(node, parent)
  local behind = BEHIND[ptype] and node:prev_named_sibling()
  if field and not DECLARED[field] or not field and not behind and node:prev_named_sibling() then
    return nil
  end
  local type = result
    or behind
    or parent:field('return_type')[1]
    or parent:field('result')[1]
    or parent:field('type')[1]
  if VALUE[ptype] then
    value = parent:field(VALUE[ptype])[1]
    if value and value:type() == 'expression_list' then
      value = same_place(node, parent:field('name'), value:named_children())
    end
  elseif ptype == 'variable_declaration' then -- Zig
    value = parent:named_child(parent:named_child_count() - 1)
  end
  if type and INFERRED[ts.get_node_text(type, source)] then
    type = nil
  end
  return { type = type or value and value:field('return_type')[1], value = value }
end

local PATTERN = set(
  'pattern_list tuple_pattern list_pattern array_pattern object_pattern pair_pattern assignment_pattern as_pattern_target'
)
local BINDS = set(
  'for_statement for_in_statement for_in_clause as_pattern augmented_assignment augmented_assignment_expression'
)

--- Whether `node` is one of several names that are set, or set by a loop or the like.
---@param node TSNode
---@return boolean
function M.rebound(node)
  local parent, inside = node:parent(), false
  while parent and PATTERN[parent:type()] do
    node, parent, inside = parent, parent:parent(), true
  end
  return parent ~= nil
    and (inside or BINDS[parent:type()] ~= nil and field_of(node, parent) == 'left')
end

-- Types that are not the one a name in them stands for: functions, those without a name, `keyof T`, `T['a']`.
local OTHER = set(
  'function_type constructor_type function_signature object_type struct_type interface_type type_query index_type_query'
    .. ' lookup_type literal_type template_literal_type type_predicate_annotation asserts_annotation decltype'
    .. ' field_declaration_list enumerator_list annotation marker_annotation call list lifetime builtin_function'
    .. ' struct_declaration enum_declaration union_declaration opaque_declaration'
)
-- Names with a path in front, by the field of the last one ('': it is the last child).
local QUALIFIED = {
  qualified_type = 'name',
  qualified_identifier = 'name',
  nested_type_identifier = 'name',
  scoped_identifier = 'name',
  scoped_type_identifier = '',
  attribute = 'attribute',
  field_expression = 'member',
  member_expression = 'property',
  selector_expression = 'field',
  struct_specifier = 'name',
  union_specifier = 'name',
  enum_specifier = 'name',
  class_specifier = 'name',
}

--- The names in a type that it may be of: `User` and `Order` of `Map<User, a.Order[]>`.
---@param node TSNode?
---@param source integer|string
---@param out? TSNode[]
---@return TSNode[]
function M.names(node, source, out)
  out = out or {}
  local ntype = node and node:type() or 'comment'
  local last = QUALIFIED[ntype]
  if
    not node
    or OTHER[ntype]
    or ntype == 'type_descriptor'
      and #node:field('declarator') > 0
      and node:field('declarator')[1]:type():find('function')
  then -- (`std::function<User(int)>`)
    return out
  elseif last then
    return M.names(
      last == '' and node:named_child(node:named_child_count() - 1) or node:field(last)[1],
      source,
      out
    )
  elseif ntype == 'generic_type' or ntype == 'subscript' then
    local word = ts.get_node_text(node, source):match('^[%w_.]-([%w_]+)%s*%[') -- Python
    if word == 'Literal' or word == 'Callable' then
      return out
    elseif word == 'Annotated' then
      local args = ntype == 'subscript' and node:field('subscript')[1] or node:named_child(1)
      return M.names(
        args and args:type() == 'type_parameter' and args:named_child(0) or args,
        source,
        out
      )
    end
  elseif ntype == 'string' or node:named_child_count() == 0 and ntype:find('identifier$') then
    out[#out + 1] = node
  end
  for _, child in ipairs(ntype ~= 'string' and node:named_children() or {}) do
    M.names(child, source, out)
  end
  return out
end

-- What may stand around the name of a type while its values are still of that type, and what makes lists of it.
local AROUND_TYPE = set(
  'pointer_type reference_type nullable_type type_annotation parenthesized_type union_type literal_type optional_type readonly_type'
    .. ' trailing_return_type type_descriptor annotated_type dynamic_type abstract_type lifetime dimensions error_union_type'
)
local LISTS = set('array_type slice_type implicit_length_array_type')
local REST = set('spread_parameter variadic_parameter_declaration') -- `Pet... rest`

--- Whether a value declared with the type at `node` is of the one that is named there, and not of `Map<K, V>`; with
--- `element` whether what it holds is.
---@param node TSNode
---@param element? boolean
---@return boolean
function M.plain(node, element)
  local lists = REST[node:parent():type()] and 1 or 0
  local function plain(part)
    local ptype = part:type()
    local last = QUALIFIED[ptype]
    if last then
      part = last == '' and part:named_child(part:named_child_count() - 1) or part:field(last)[1]
      return part ~= nil and plain(part)
    end
    lists = lists + (LISTS[ptype] and 1 or 0)
    return (part:named_child_count() == 0 or (LISTS[ptype] or AROUND_TYPE[ptype]) ~= nil)
      and vim.iter(part:named_children()):all(plain)
  end
  return plain(node) and lists == (element and 1 or 0)
end

-- Expressions that make an object, by the field of its type.
local MAKES = {
  composite_literal = 'type',
  compound_literal_expression = 'type',
  object_creation_expression = 'type',
  struct_expression = 'name',
}
local EMPTY = set('none null undefined')

---@class tsl.Made
---@field type? TSNode
---@field class? TSNode what is called, which makes an object if it is a class
---@field called? true without a `new`
---@field path? TSNode what stands in front of that: `User` of `User::new()`
---@field name? TSNode another variable
---@field empty? boolean

--- What the value `node` is made from.
---@param node TSNode?
---@param source integer|string
---@return tsl.Made
function M.made(node, source)
  local ntype = node and node:type() or ''
  if not node or EMPTY[ntype] or ntype == 'identifier' then
    return {
      empty = EMPTY[ntype] or node and ts.get_node_text(node, source) == 'undefined',
      name = node,
    }
  elseif ntype == 'reference_expression' then
    return M.made(node:field('value')[1], source)
  elseif ntype == 'unary_expression' and ts.get_node_text(node, source):find('^&') then
    return M.made(node:field('operand')[1], source)
  elseif ntype == 'try_expression' and node:child(0):type() == 'try' then -- Zig
    return M.made(node:named_child(0), source)
  elseif MAKES[ntype] then
    return { type = node:field(MAKES[ntype])[1] }
  elseif ntype == 'struct_initializer' then
    return { type = node:named_child(0) }
  elseif ntype == 'new_expression' then
    return { type = node:field('type')[1], class = M.names(node:field('constructor')[1], source)[1] }
  elseif ntype == 'call' or ntype == 'call_expression' then
    local called = node:field('function')[1]
    return {
      called = true,
      class = M.names(called, source)[1],
      path = called and (called:field('path')[1] or called:field('object')[1]),
    }
  end
  return {}
end

-- What stands around the object, or gives it, by the field of what is inside, or its place among the children.
local AROUND = {
  call_expression = 'function',
  call = 'function',
  method_invocation = 'name',
  new_expression = 'constructor',
  cast_expression = 'type',
  type_assertion_expression = 'type',
  type_descriptor = 'type',
  as_expression = -1,
  scoped_type_identifier = -1,
}
for wrap in
  pairs(
    set(
      'try_expression await_expression non_null_expression parenthesized_expression pointer_expression'
        .. ' unary_expression index_expression subscript_expression subscript array_access await struct_initializer'
    )
  )
do
  AROUND[wrap] = 0
end
local CALLS = set('call_expression call method_invocation')
local MADE =
  set('struct_initializer new_expression cast_expression type_assertion_expression as_expression')

--- The name of what gives the value of the expression `node`: `b` for `a.b`, `f` for `f()` and `f[1]`.
---@param node TSNode?
---@return TSNode?
---@return boolean? element it is one of what that name holds: `f[1]`
---@return 'called'|'made'|nil how the name is called to get it, or that of its type: `new F()`, `(F *)p`
function M.base(node)
  local element, how = false, nil
  while node do
    if node:named_child_count() == 0 then
      return node, element, how
    end
    local ntype = node:type()
    if
      ntype == 'unary_expression'
      and node:child(0):type() ~= '&'
      and node:child(0):type() ~= '*'
    then
      return nil -- `!a`, `typeof a`
    end
    how = (MADE[ntype] or MAKES[ntype]) and 'made' or CALLS[ntype] and 'called' or how
    element = element
      or ntype:find('^index') ~= nil
      or ntype:find('^subscript') ~= nil
      or ntype == 'array_access'
    local inside = AROUND[ntype] or QUALIFIED[ntype] or MAKES[ntype]
    if type(inside) == 'number' then
      node = node:named_child(inside % node:named_child_count())
    else
      node = inside and (node:field(inside)[1] or MADE[ntype] and node:field('type')[1])
        or node:field('field')[1]
    end
  end
end

--- `M.base` of the object in front of the member name `node`: `a` or `b` for the `c` of `a.c` or `a.b.c`.
---@param node TSNode
---@return TSNode?
---@return boolean? element
---@return 'called'|'made'|nil how
function M.object(node)
  local parent = node:parent()
  for _, field in ipairs(parent and { 'object', 'value', 'argument', 'operand' } or {}) do
    local object = parent:field(field)[1]
    if object and not object:equal(node) then
      return M.base(object)
    end
  end
end

return M
