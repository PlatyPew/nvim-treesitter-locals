local is_field = require('nvim-treesitter-locals.lang').is_field
local get_text = vim.treesitter.get_node_text

local IDENT = '^[%a_][%w_]*$'
local REQUIRE = [[(function_call
  name: (identifier) @_fn (#eq? @_fn "require")
  arguments: (arguments . (string content: (string_content) @import.path) .))]]

--- `local f = function` / `M.f = function`: a single name assigned a function literal.
local function assigns_function(list)
  local stmt = list:parent()
  local values = stmt and stmt:type() == 'assignment_statement' and stmt:named_child(1)
  local first = values and list:named_child_count() == 1 and values:named_child(0)
  return first and first:type() == 'function_definition' or false
end

--- Nearest function around `node`; a function `node` is part of the name of does not count.
local function enclosing(node)
  local fn = node:parent()
  while fn do
    local ftype = fn:type()
    if ftype == 'function_definition' or ftype == 'function_declaration' and not is_field(node, 'name') then
      return fn
    end
    node, fn = fn, fn:parent()
  end
end

--- What a value is assigned to: `T.f` in `T.f = function`, `y` in `local x, y = 1, {}`.
local function target(value)
  local values = value:parent()
  local stmt = values:type() == 'expression_list' and values:parent()
  if stmt and stmt:type() == 'assignment_statement' then
    for i, v in ipairs(values:field('value')) do
      if v:equal(value) then
        return stmt:named_child(0):field('name')[i], stmt
      end
    end
  end
end

local function is_method(fn)
  local name = fn:type() == 'function_declaration' and fn:field('name')[1]
  return name and name:type() == 'method_index_expression' or false
end

local function has_param(fn, name, source)
  local params = fn:field('parameters')[1]
  for param in (params and params:iter_children() or function() end) do
    if get_text(param, source) == name then
      return true
    end
  end
  return false
end

--- Namespace of the name `self` inside `function T:f`, one per method, so that it never resolves
--- to a `self` outside of it. A `self` declared inside the method is found there as usual; else
--- the name is the implicit parameter, which has no text to define or rename: a free name.
local function self_ns(node, name)
  local fn = name == 'self' and enclosing(node)
  while fn do
    if is_method(fn) then
      return 'self@' .. select(3, fn:start())
    end
    fn = enclosing(fn)
  end
end

--- The table a member name is indexed on (`M` in `M.name`, `M:name`, `M['name']`); nil for a
--- node that is not a member name.
local function indexed(node)
  local parent = node:parent()
  local ptype = parent:type()
  if
    ptype == 'dot_index_expression' and is_field(node, 'field')
    or ptype == 'method_index_expression' and is_field(node, 'method')
    or ptype == 'bracket_index_expression' and node:type() == 'string'
  then
    return parent:field('table')[1]
  end
end

-- Owners. The members of one table have to end up with the same owner name (`recv`), however they
-- are written: `{ x = 1 }` where the table is made, `M.x` through its name, `self.x` in a method.
-- nil means the default, '' a table without a name, `self@<byte>` an object known only there.
local recv_of, made

--- Class in `setmetatable(t, Class)`.
local function class_of(call, source)
  if call:type() == 'function_call' and get_text(call:field('name')[1], source) == 'setmetatable' then
    return call:field('arguments')[1]:named_child(1)
  end
end

--- Owner of the table a function is stored in: `T` for `function T.f`, `T.f = function` and
--- `T = { f = function }`.
local function fn_owner(fn, source)
  if fn:parent():type() == 'field' then
    return made(fn:parent():parent(), source)
  end
  local name = fn:type() == 'function_declaration' and fn:field('name')[1] or target(fn)
  local tbl = name and name:field('table')[1]
  return tbl and recv_of(tbl, source)
end

--- Owner of the object in a `local self`, given its name node.
local function local_self_owner(var, source)
  local value
  local list = var:parent()
  local stmt = list:parent()
  if stmt:type() == 'assignment_statement' then
    for i, v in ipairs(list:field('name')) do
      value = v:equal(var) and stmt:named_child(1):field('value')[i] or value
    end
  end
  local fn = enclosing(var)
  local vtype = value and value:type()
  local named = vtype == 'identifier' or vtype == 'dot_index_expression'
  if named and not (fn and has_param(fn, get_text(value, source), source)) then
    return recv_of(value, source) -- another name of that object
  end
  -- a constructor (`function M.new`) makes an `M`; elsewhere the metatable tells
  local class = value and (not fn or is_method(fn) or not fn_owner(fn, source)) and class_of(value, source)
  local owner = class and recv_of(class, source)
  while fn and not owner do
    owner, fn = fn_owner(fn, source), enclosing(fn)
  end
  return owner
end

--- Name node of the last `local self` among the statements of `block` before `stmt`.
local function local_self(block, stmt, source)
  local found
  for child in block:iter_children() do
    if child:equal(stmt) then
      break
    elseif child:type() == 'variable_declaration' then
      local list = child:named_child(0)
      if list and list:type() == 'assignment_statement' then
        list = list:named_child(0)
      end
      for _, name in ipairs(list and list:field('name') or {}) do
        found = get_text(name, source) == 'self' and name or found
      end
    end
  end
  return found
end

--- Owner of the object `self` is at `node`, told by what binds the name there.
local function self_owner(node, source)
  local child, parent = node, node:parent()
  while parent do
    local ptype = parent:type()
    if ptype == 'block' then
      local var = local_self(parent, child, source)
      if var then
        return local_self_owner(var, source)
      end
    elseif ptype == 'for_statement' and is_field(child, 'body') then
      local clause = parent:field('clause')[1]
      for _, name in ipairs((clause:type() == 'for_generic_clause' and clause:named_child(0) or clause):field('name')) do
        if get_text(name, source) == 'self' then
          return 'self@' .. select(3, parent:start())
        end
      end
    elseif
      (ptype == 'function_definition' or ptype == 'function_declaration' and not is_field(child, 'name'))
      and (is_method(parent) or has_param(parent, 'self', source))
    then
      -- a callback's own `self` is not the object of the code around it
      local callback = parent:parent():type() == 'arguments'
      return callback and 'self@' .. select(3, parent:start()) or fn_owner(parent, source)
    end
    child, parent = parent, parent:parent()
  end
  local fn = enclosing(node) -- a `self` of the whole file, or a missing `local`
  while fn do
    local owner = fn_owner(fn, source)
    if owner then
      return owner
    end
    fn = enclosing(fn)
  end
end

--- Name a member is reached through: the last name of the chain, the last part of the path for
--- `require('a.b')`, the owner of the object for `self`.
function recv_of(tbl, source)
  local ttype = tbl:type()
  if ttype == 'dot_index_expression' then
    return get_text(tbl:field('field')[1], source)
  elseif ttype == 'function_call' and get_text(tbl:field('name')[1], source) == 'require' then
    return get_text(tbl:field('arguments')[1], source):match('([%w_-]+)["\']%s*%)?$')
  elseif ttype == 'identifier' or ttype == 'global' then
    local text = get_text(tbl, source)
    if text == 'self' then
      return self_owner(tbl, source)
    end
    return text
  end
end

--- Owner of the fields in a table constructor: the name the table is stored under, or its class.
function made(ctor, source)
  local node, parent = ctor, ctor:parent()
  local function climb() -- `M or {}`, `({})`
    while parent:type() == 'binary_expression' or parent:type() == 'parenthesized_expression' do
      node, parent = parent, parent:parent()
    end
  end
  climb()
  local class
  if parent:type() == 'arguments' and parent:named_child(0):equal(node) then
    class = class_of(parent:parent(), source)
    if class then
      node = parent:parent()
      parent = node:parent()
      climb()
    end
  end
  if parent:type() == 'field' then
    local name = parent:field('name')[1]
    if name and name:type() ~= 'string' and not name:prev_sibling() then
      return get_text(name, source)
    end
    return class and recv_of(class, source) or ''
  end
  local var, stmt = target(node)
  local text = var and get_text(var, source)
  local declared = stmt and stmt:parent():type() == 'variable_declaration'
  if text == 'self' then
    return (declared and local_self_owner or recv_of)(var, source) or 'self'
  end
  local top = stmt and (declared and stmt:parent() or stmt):parent():type() == 'chunk'
  local owner = var and recv_of(var, source)
  -- `local M = setmetatable({ x = 1 }, mt)` is a module of its own, one in a function an instance
  return top and owner or class and recv_of(class, source) or owner or ''
end

---@type tsl.Pack
return {
  query = [[
    (variable_declaration (variable_list name: (identifier) @local.definition.var))
    (field name: (identifier) @local.definition.field)
    (label_statement (identifier) @local.definition.var)

    ; a variable named `global` is not an (identifier): the word is a keyword of Lua 5.5
    "global" @local.reference
    (field name: "global" @local.definition.field)
    (assignment_statement (variable_list
      name: (dot_index_expression table: "global" field: (identifier) @local.definition.var)))

    ; `M['name'] = v`, `{ ['name'] = v }`, `M['name']`
    (assignment_statement (variable_list
      name: (bracket_index_expression field: (string content: (string_content) @local.definition.field))))
    (field name: (string content: (string_content) @local.definition.field))
    (bracket_index_expression field: (string content: (string_content) @local.reference))

    ; the branches of an `if` do not see each other's locals
    (if_statement consequence: (block) @local.scope)
    (elseif_statement) @local.scope
    (else_statement) @local.scope
  ]],
  imports = REQUIRE .. [[
    (variable_declaration (assignment_statement
      (variable_list . name: (identifier) @import.name .)
      (expression_list . value: [
        ]] .. REQUIRE .. [[
        (dot_index_expression table: ]] .. REQUIRE .. [[ field: (identifier) @import.item)
      ] .)))
    (variable_declaration (assignment_statement
      (variable_list . name: (identifier) . name: (identifier) @import.name .)
      (expression_list . value: (function_call
        name: (identifier) @_pcall (#eq? @_pcall "pcall")
        arguments: (arguments . (identifier) @_fn (#eq? @_fn "require")
          . (string content: (string_content) @import.path) .)) .)))
  ]],
  declare = 'local %s = %s',
  -- the values of a `for` header are evaluated outside of its variables' scope
  ordered = { variable_declaration = true, for_generic_clause = true, for_numeric_clause = true },
  ordered_root = true,
  keywords = 'and break do else elseif end false for function goto if in local nil not or repeat return then true until while',

  def = function(node, kind, name, source)
    if node:type() == 'string_content' then
      if not name:find(IDENT) then
        return false
      end
      node = node:parent()
    end
    local parent = node:parent()
    local ptype = parent:type()
    local tbl = indexed(node)
    if tbl then
      local fn = kind == 'var' and assigns_function(parent:parent())
      return { member = true, kind = fn and 'function' or kind == 'var' and 'field' or kind, recv = recv_of(tbl, source) }
    elseif ptype == 'field' and is_field(node, 'name') then
      if node:type() ~= 'string' and node:prev_sibling() then
        return false -- `{ [name] = v }`: the value of a variable
      end
      local value = parent:field('value')[1]
      return { member = true, kind = value and value:type() == 'function_definition' and 'method' or 'field', recv = made(parent:parent(), source) }
    elseif ptype == 'label_statement' then
      return { ns = 'label', kind = 'label', private = true }
    end
    local ns = self_ns(node, name)
    if ptype == 'function_declaration' then
      if parent:child(0):type() == 'local' then
        -- in scope from its own name on: its body may call it, code above it may not
        return { ns = ns, private = true, ordered = true, from = select(3, node:start()) }
      end
      return not ns and { weak = true } -- `function f()` assigns a global, or an existing local
    elseif ptype == 'variable_list' then
      local stmt = parent:parent()
      local declared = stmt:type() == 'variable_declaration'
        or stmt:type() == 'assignment_statement' and stmt:parent():type() == 'variable_declaration'
      if declared then
        return { ns = ns, private = true, ordered = true, kind = assigns_function(parent) and 'function' or nil }
      elseif stmt:type() == 'assignment_statement' then
        -- `self = v` in a method writes its parameter (or local): a reference
        return not ns and { weak = true, kind = assigns_function(parent) and 'function' or nil }
      end
    end
    return { ns = ns }
  end,

  ref = function(node, name, source)
    if node:type() == 'string_content' then
      if not name:find(IDENT) then
        return false
      end
      node = node:parent()
    end
    local tbl = indexed(node)
    local ptype = node:parent():type()
    if node:type() == 'global' and (ptype == 'variable_declaration' or ptype == 'function_declaration') then
      return false -- the keyword of `global x = 1`
    elseif tbl then
      return { member = true, recv = recv_of(tbl, source) }
    elseif ptype == 'goto_statement' then
      return { ns = 'label' }
    elseif ptype == 'attribute' then
      return false -- `<const>`, `<close>`
    end
    return { ns = self_ns(node, name) }
  end,
}
