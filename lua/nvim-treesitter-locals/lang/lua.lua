local langs = require('nvim-treesitter-locals.lang')
local is_field = langs.is_field
local get_text = vim.treesitter.get_node_text

local IDENT = '^[%a_][%w_]*$'
local REQUIRE = [[(function_call
  name: (identifier) @_fn (#eq? @_fn "require")
  arguments: (arguments . (string content: (string_content) @import.path) .))]]
local PCALL = [[(function_call
  name: (identifier) @_pcall (#eq? @_pcall "pcall")
  arguments: (arguments . (identifier) @_fn (#eq? @_fn "require")
    . (string content: (string_content) @import.path) .))]]

--- `local f = function` / `M.f = function`: a single name assigned a function literal.
local function assigns_function(list)
  local stmt = list:parent()
  local values = stmt and stmt:type() == 'assignment_statement' and stmt:named_child(1)
  local first = values and list:named_child_count() == 1 and values:named_child(0)
  return first and first:type() == 'function_definition' or false
end

--- Whether the variables of `list` are only reset: `f = nil`, `a, b = nil, nil`.
local function assigns_nil(list)
  local values = list:next_named_sibling()
  return values ~= nil
    and vim.iter(values:iter_children()):all(function(value)
      return not value:named() or value:type() == 'nil'
    end)
end

--- Nearest function around `node`; a function `node` is part of the name of does not count.
local function enclosing(node)
  local fn = node:parent()
  while fn do
    local ftype = fn:type()
    if
      ftype == 'function_definition'
      or ftype == 'function_declaration' and not is_field(node, 'name')
    then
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
-- are written: `{ x = 1 }` where the table is made, `M.x` through its name, `self.x` in a method,
-- `obj.x` in a constructor. nil means the default, '' the table without a name
-- that the file returns, '@' and where it stands the others without one (see `place`), `<name>@<byte>` an
-- object known only there.
local recv_of, made

local BINDINGS = [[
  (variable_declaration) @var
  (function_declaration) @fn
  (function_definition) @fn
  (for_statement) @loop
  (assignment_statement) @set
  (function_call name: (identifier) @_fn (#eq? @_fn "setmetatable")) @meta
]]

---@class tsl.lua.Binding
---@field s integer
---@field e integer bytes the name is visible between
---@field value? TSNode what a local is set to where it is declared
---@field at? TSNode declaration of a local
---@field fn? TSNode function it is a parameter of
---@field loop? true
---@field import? boolean bound to a module
---@field class? TSNode its metatable
---@field owner? string
---@field set? TSNode[] every value it is given
---@field unknown? boolean see is_unknown
---@field path? string|false see global_path

--- What binds the names of a file: every local, parameter and loop variable by name, in source
--- order, the globals it sets, and the names of its imports. The last file is kept: the hooks run
--- once per name.
local file ---@type { root: TSNode, names: table<string, tsl.lua.Binding[]>, globals: table<string, tsl.lua.Binding>, imports: table<string, true>, functions: table<string, true> }

--- Binding of `name` visible at a byte.
-- ponytail: linear in the file's bindings of that name; bisect if thousands of them show up slow.
---@return tsl.lua.Binding?
local function find(name, pos)
  local list = file.names[name] or {}
  for i = #list, 1, -1 do
    if list[i].s <= pos and pos <= list[i].e then
      return list[i]
    end
  end
end

local function start_of(node)
  return (select(3, node:start()))
end

local function end_of(node)
  return (select(3, node:end_()))
end

local function read_bindings(node, source)
  local root = node:root()
  if file and file.root:id() == root:id() then -- `file.root` is alive, so its id is not reused
    return
  end
  file = { root = root, names = {}, globals = {}, imports = {}, functions = {} }
  local function add(name, binding)
    file.names[name] = file.names[name] or {}
    table.insert(file.names[name], binding)
  end
  local imported = {}
  local imports = langs.query('lua', 'imports')
  for id, name in (imports and imports:iter_captures(root, source) or function() end) do
    if imports.captures[id] == 'import.name' then
      imported[name:id()], file.imports[get_text(name, source)] = true, true
    end
  end
  local query = vim.treesitter.query.parse('lua', BINDINGS)
  local calls, sets = {}, {}
  for id, item in query:iter_captures(root, source) do
    local cap = query.captures[id]
    if cap == 'var' then
      local list = item:named_child(0)
      local values = list and list:type() == 'assignment_statement' and list:named_child(1)
      list = values and list:named_child(0) or list
      values = values and values:field('value') or {}
      local e = end_of(item:parent())
      for i, name in ipairs(list and list:field('name') or {}) do
        add(
          get_text(name, source),
          { s = end_of(item), e = e, at = item, value = values[i], import = imported[name:id()] }
        )
      end
    elseif cap == 'fn' then
      local params = item:field('parameters')[1]
      local s, e = start_of(params or item), end_of(item)
      if is_method(item) then
        add('self', { s = s, e = e, fn = item })
      elseif item:child(0):type() == 'local' then
        file.functions[get_text(item:field('name')[1], source)] = true
      end
      for _, param in ipairs(params and params:field('name') or {}) do
        add(get_text(param, source), { s = s, e = e, fn = item })
      end
    elseif cap == 'loop' then
      local clause, body = item:field('clause')[1], item:field('body')[1]
      clause = clause and clause:type() == 'for_generic_clause' and clause:named_child(0) or clause
      for _, name in ipairs(clause and body and clause:field('name') or {}) do
        add(get_text(name, source), { s = start_of(body), e = end_of(body), loop = true })
      end
    elseif cap == 'meta' then
      calls[#calls + 1] = item
    elseif cap == 'set' then
      sets[#sets + 1] = item
    end
  end
  for _, list in pairs(file.names) do
    table.sort(list, function(a, b)
      return a.s < b.s
    end)
  end
  for _, stmt in ipairs(sets) do
    local values = stmt:named_child(1) and stmt:named_child(1):field('value') or {}
    for i, name in ipairs(stmt:named_child(0):field('name')) do
      if name:type() == 'identifier' then
        local text = get_text(name, source)
        local binding = find(text, end_of(stmt))
        if not binding then
          file.globals[text] = file.globals[text] or {}
          binding = file.globals[text]
        end
        binding.set = binding.set or {}
        table.insert(binding.set, values[i] or values[#values]) -- `local ok, d = pcall(new)`
      end
    end
  end
  for _, call in ipairs(calls) do -- `setmetatable(x, Class)`, `x = setmetatable({}, Class)`
    local args = call:field('arguments')[1]
    local class = args and args:named_child(1)
    local function set(name, at)
      local binding = name
        and name:type() == 'identifier'
        and find(get_text(name, source), end_of(at))
      if binding then
        binding.class = binding.class or class
      end
    end
    if class then
      set(args:named_child(0), call)
      set(target(call))
    end
  end
end

--- Whether `tbl` is the table of all globals and `name` in it one, which nothing local in the file is called like.
local function is_global(tbl, name, source)
  if tbl:byte_length() ~= 2 or get_text(tbl, source) ~= '_G' then
    return false
  end
  read_bindings(tbl, source)
  return not (file.names._G or file.names[name] or file.functions[name])
end

--- How any file reaches a table through a global that this one does not define: `vim.fn` for itself, for `_G.vim.fn` and
--- for `fn` after `local fn = vim.fn`. nil for any other table.
---@param own? boolean not for a local with a name of its own
local function global_path(tbl, source, own)
  local ttype = tbl:type()
  if ttype ~= 'identifier' and ttype ~= 'dot_index_expression' then
    return nil
  end
  local name, rest = get_text(tbl, source), ''
  if ttype ~= 'identifier' then
    name, rest = name:match('^([%a_][%w_]*)([%w_.]*)$') -- (nil for `f().x`)
  end
  if not name or name == 'self' or file.functions[name] or file.globals[name] then
    return nil
  end
  local binding = find(name, start_of(tbl))
  if not binding then
    return name == '_G' and rest ~= '' and rest:sub(2) or name .. rest
  elseif binding.path == nil then
    local value = not binding.import and binding.set and #binding.set == 1 and binding.value
    if
      value
      and value:type() == 'function_call'
      and get_text(value:field('name')[1], source) == 'assert'
    then
      value = value:field('arguments')[1]:named_child(0) -- `local vim = assert(vim)`
    end
    binding.path = value and global_path(value, source) or false
  end
  return binding.path and (not own or binding.path == name) and binding.path .. rest or nil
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

--- Owner told by the functions around `node`: `T` anywhere inside `function T.f`.
local function around(node, source)
  local fn, owner = enclosing(node), nil
  while fn and not owner do
    owner, fn = fn_owner(fn, source), enclosing(fn)
  end
  return owner
end

--- Owner of the objects with this metatable: the table it looks names up in, or itself.
local function class_owner(class, source)
  local ctype = class:type()
  local binding = ctype == 'identifier' and find(get_text(class, source), start_of(class))
  local ctor = binding and binding.value or class
  for field in (ctor:type() == 'table_constructor' and ctor:iter_children() or function() end) do
    local name, value = field:field('name')[1], field:field('value')[1]
    if name and value and value:type() == 'identifier' and get_text(name, source) == '__index' then
      return recv_of(value, source)
    end
  end
  return recv_of(class, source)
end

--- Owner of the object a local name stands for; nil: its own name.
---@param b tsl.lua.Binding
local function object_owner(b, name, source)
  if name == 'self' and (b.loop or b.fn and b.fn:parent():type() == 'arguments') then
    return 'self@' .. b.s -- a callback's own `self` is not the object of the code around it
  elseif name == 'self' and b.fn then
    return fn_owner(b.fn, source)
  elseif b.import then
    return nil
  end
  local vtype = b.value and b.value:type()
  if vtype == 'dot_index_expression' then
    return recv_of(b.value, source) -- another name of that object
  elseif vtype == 'identifier' then
    local text = get_text(b.value, source)
    local other = find(text, start_of(b.value))
    if text == 'self' or not (other and other.fn) then
      return recv_of(b.value, source)
    end
  end
  local top = b.at and not b.at:parent():parent()
  if name == 'self' then
    -- a constructor (`function M.new`) makes an `M`; elsewhere the metatable tells
    local fn = b.at and enclosing(b.at)
    local maker = fn and not is_method(fn) and fn_owner(fn, source)
    return maker or b.class and class_owner(b.class, source) or fn and around(b.at, source)
  end
  -- `local M = setmetatable({}, mt)` is a module of its own, one in a function an instance
  return b.class and not top and class_owner(b.class, source) or nil
end

local OPAQUE = { function_call = true, bracket_index_expression = true, vararg_expression = true }

--- Whether a variable is ever given an object of unknown type (`d = a.new()`, `x or a.new()`, `list[1]`,
--- `setmetatable({}, Class)`), so that `d.name = v` may set the member of any class.
-- ponytail: not when another file sets the global, nor for fields (`self.item.name = v`): plain tables
-- are written like that too. See the Accuracy section of the help file.
local function is_unknown(tbl, source)
  local name = tbl:type() == 'identifier' and get_text(tbl, source)
  local binding = name and (find(name, start_of(tbl)) or file.globals[name])
  -- the object of a method is known, whatever `self = self or ...` gives it
  if not binding or binding.import or binding.fn or name == 'self' and not binding.at then
    return false
  end
  local function opaque(value)
    local vtype = value:type()
    if vtype == 'binary_expression' or vtype == 'parenthesized_expression' then
      return vim.iter(value:iter_children()):any(opaque)
    elseif vtype == 'identifier' then
      return is_unknown(value, source)
    elseif
      vtype == 'function_call' and get_text(value:field('name')[1], source) == 'setmetatable'
    then
      local class = value:field('arguments')[1]:named_child(1)
      return class
          and class_owner(class, source)
          and not (binding.at and object_owner(binding, name, source))
        or false
    end
    return OPAQUE[vtype] or false
  end
  if binding.unknown == nil then
    binding.unknown = false -- for `a = b; b = a`
    binding.unknown = vim.iter(binding.set or {}):any(opaque)
  end
  return binding.unknown
end

--- Owner of the table that `name` stands for at a byte. A name that hides an import is not it.
local function named(name, binding, source)
  if not binding then
    return file.imports[name] and name .. '@' or name
  elseif not binding.owner then
    local own = file.imports[name] and not binding.import and name .. '@' .. binding.s or name
    binding.owner = own -- for `setmetatable(x, x)`
    binding.owner = object_owner(binding, name, source) or own
  end
  return binding.owner
end

--- Owner of the table stored under a key: the key, told apart from an import of that name.
local function keyed(key)
  return file.imports[key] and '.' .. key or key
end

--- Owner of the table stored under a string key; nil for a key that no `.name` can reach.
local function string_keyed(node, source)
  local content = node:type() == 'string' and node:field('content')[1]
  local key = content and get_text(content, source)
  return key and key:find(IDENT) and keyed(key) or nil
end

--- Name a member is reached through: the last name of the chain, the last part of the path for
--- `require('a.b')`, the owner of the object for a local name.
function recv_of(tbl, source)
  read_bindings(tbl, source)
  local ttype = tbl:type()
  if ttype == 'dot_index_expression' then
    return keyed(get_text(tbl:field('field')[1], source))
  elseif ttype == 'bracket_index_expression' then
    return string_keyed(tbl:field('field')[1], source)
  elseif ttype == 'function_call' and get_text(tbl:field('name')[1], source) == 'require' then
    return get_text(tbl:field('arguments')[1], source):match('([%w_-]+)["\']%s*%)?$')
  elseif ttype == 'identifier' or ttype == 'global' then
    local name = get_text(tbl, source)
    local binding = find(name, start_of(tbl))
    if name == 'self' and not binding then -- a missing `local`
      return around(tbl, source)
    end
    return named(name, binding, source)
  end
end

--- Owner of the list a value is put into; lists that locals of the same name stand for are not the same one.
---@param at? integer byte where the local is known
local function listed(list, source, at)
  local owner = recv_of(list, source) or ''
  local binding = list:type() == 'identifier'
    and owner == get_text(list, source)
    and find(owner, at or start_of(list))
  return binding and owner .. '@' .. binding.s or owner
end

--- Where a value without a name stands: the function it is given to and as which argument, the one that returns it, or
--- the owner of the list it is in. Tables that stand in the same place have the same keys.
local function place(node, source)
  local parent = node:parent()
  while
    parent and (parent:type() == 'binary_expression' or parent:type() == 'parenthesized_expression')
  do
    node, parent = parent, parent:parent()
  end
  local ptype = parent and parent:type()
  if ptype == 'field' then
    local ctor = parent:parent()
    local var, stmt = target(ctor:type() == 'table_constructor' and ctor or node)
    return var and listed(var, source, end_of(stmt)) or (made(ctor, source):gsub('^@', ''))
  elseif ptype == 'arguments' then
    local i = 1
    while not parent:named_child(i - 1):equal(node) do
      i = i + 1
    end
    local name = parent:parent():field('name')[1]
    name = name
      and (
        name:field('field')[1]
        or name:field('method')[1]
        or name:type() == 'identifier' and name
      )
    name = name and get_text(name, source) or ''
    return name == 'insert' and i > 1 and listed(parent:named_child(0), source) or name .. '#' .. i
  elseif ptype == 'expression_list' and parent:parent():type() == 'return_statement' then
    local fn = enclosing(parent)
    local name = fn and (fn:field('name')[1] or target(fn))
    name = name and (name:field('field')[1] or name:field('method')[1] or name)
    return name and get_text(name, source) or fn and place(fn, source) or ''
  end
  local var = parent and target(node)
  local list = var and var:field('table')[1] -- `list[1] = {}`
  return list and listed(list, source) or ''
end

--- Owner of the fields in a table constructor: the name the table is stored under, or its class.
function made(ctor, source)
  if ctor:type() ~= 'table_constructor' then
    return '' -- half-typed code: fields without their table
  end
  read_bindings(ctor, source)
  local node, parent = ctor, ctor:parent()
  local function climb() -- `M or {}`, `({})`
    while parent:type() == 'binary_expression' or parent:type() == 'parenthesized_expression' do
      node, parent = parent, parent:parent()
    end
  end
  climb()
  local class
  if parent:type() == 'arguments' and parent:named_child(0):equal(node) then
    local call = parent:parent()
    if
      call:type() == 'function_call' and get_text(call:field('name')[1], source) == 'setmetatable'
    then
      class = parent:named_child(1)
      node, parent = call, call:parent()
      climb()
    end
  end
  if parent:type() == 'field' then
    local name = parent:field('name')[1]
    if name and not name:prev_sibling() then
      return keyed(get_text(name, source))
    end
    local key = name and string_keyed(name, source)
    if key then
      return key
    end
  end
  local var, stmt = target(node)
  local name = var and get_text(var, source)
  local binding = var and var:type() == 'identifier' and find(name, end_of(stmt))
  if binding then
    return named(name, binding, source)
  end
  local owner = var and recv_of(var, source)
  local top = stmt and not stmt:parent():parent()
  local list = parent:type() == 'expression_list' and parent:parent()
  local returned = list and list:type() == 'return_statement' and list:parent():type() == 'chunk'
  return top and owner
    or class and class_owner(class, source)
    or owner
    or returned and ''
    or '@' .. place(node, source)
end

---@type tsl.Pack
return {
  query = [[
    (variable_declaration (variable_list name: (identifier) @local.definition.var))
    (field name: (identifier) @local.definition.field)
    (label_statement (identifier) @local.definition.var)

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
  -- a variable named `global` is not an (identifier): the word is a keyword of Lua 5.5, which
  -- older parsers do not know, such as the one that nvim-treesitter's master branch installs
  query_newer = [[
    "global" @local.reference
    (field name: "global" @local.definition.field)
    (assignment_statement (variable_list
      name: (dot_index_expression table: "global" field: (identifier) @local.definition.var)))
  ]],
  imports = REQUIRE .. PCALL .. [[
    (variable_declaration (assignment_statement
      (variable_list . name: (identifier) @import.name .)
      (expression_list . value: [
        ]] .. REQUIRE .. [[
        (dot_index_expression table: ]] .. REQUIRE .. [[ field: (identifier) @import.item)
      ] .)))
    (variable_declaration (assignment_statement
      (variable_list . name: (identifier) . name: (identifier) @import.name .)
      (expression_list . value: ]] .. PCALL .. [[ .)))

    ; what `require` gives: the first value the file returns
    (chunk (return_statement (expression_list . [
      (identifier) @export
      (table_constructor) @export
      (function_call
        name: (identifier) @_meta (#eq? @_meta "setmetatable")
        arguments: (arguments . [(identifier) (table_constructor)] @export))
    ])))
    ; `local M = ns.list`: the members of `M` are owned by `list`, see object_owner
    (chunk
      (variable_declaration (assignment_statement
        (variable_list . name: (identifier) @_local)
        (expression_list . value: [
          (identifier) @export
          (dot_index_expression field: (identifier) @export)
        ])))
      (return_statement (expression_list . (identifier) @_returned))
      (#eq? @_local @_returned))
  ]],
  -- the values of a `for` header are evaluated outside of its variables' scope
  ordered = { variable_declaration = true, for_generic_clause = true, for_numeric_clause = true },
  ordered_root = true,
  -- of strings and files, which are called with a `:`
  colon_methods = true,
  builtin_methods = langs.set(
    'byte find format gmatch gsub len lower match rep reverse sub upper close flush lines read seek setvbuf write'
  ),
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
      local fn = assigns_function(parent:parent())
      if is_global(tbl, name, source) then
        return { weak = true, kind = fn and 'function' or nil }
      end
      local owner = recv_of(tbl, source)
      return {
        member = true,
        kind = fn and 'function' or kind == 'var' and 'field' or kind,
        recv = owner,
        loose = is_unknown(tbl, source),
        path = global_path(tbl, source, true),
      }
    elseif ptype == 'field' and is_field(node, 'name') then
      if node:type() ~= 'string' and node:prev_sibling() then
        return false -- `{ [name] = v }`: the value of a variable
      end
      local value = parent:field('value')[1]
      return {
        member = true,
        kind = value and value:type() == 'function_definition' and 'method' or 'field',
        recv = made(parent:parent(), source),
      }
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
        or stmt:type() == 'assignment_statement'
          and stmt:parent():type() == 'variable_declaration'
      if declared then
        local forward = stmt:type() == 'variable_declaration' -- `local f`
        return {
          ns = ns,
          private = true,
          ordered = true,
          forward = forward,
          kind = assigns_function(parent) and 'function' or nil,
        }
      elseif stmt:type() == 'assignment_statement' then
        -- `self = v` in a method writes its parameter (or local): a reference
        return not ns
          and {
            weak = true,
            kind = assigns_function(parent) and 'function' or nil,
            unset = assigns_nil(parent),
          }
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
    if
      node:type() == 'global'
      and (ptype == 'variable_declaration' or ptype == 'function_declaration')
    then
      return false -- the keyword of `global x = 1`
    elseif tbl and is_global(tbl, name, source) then
      return {}
    elseif tbl then
      return { member = true, recv = recv_of(tbl, source), path = global_path(tbl, source) }
    elseif ptype == 'goto_statement' then
      return { ns = 'label' }
    elseif ptype == 'attribute' then
      return false -- `<const>`, `<close>`
    end
    return { ns = self_ns(node, name) }
  end,
}
