local langs = require('nvim-treesitter-locals.lang')
local is_field = langs.is_field

local ts = vim.treesitter

local SCOPE = langs.set(
  'class_definition function_definition lambda generator_expression list_comprehension set_comprehension'
    .. ' dictionary_comprehension'
)

--- The scope node around `node` and its child holding `node`; for a function or class that child
--- is the `block`, or part of the header (name, parameters, annotations, bases).
-- Walks down from the root: every node:parent() does that by itself, so climbing up is quadratic.
local function around(node)
  local at, scope, child = node:tree():root(), nil, nil
  while not at:equal(node) do
    local next_node = at:child_with_descendant(node)
    if not next_node then
      break
    end
    if SCOPE[at:type()] then
      scope, child = at, next_node
    end
    at = next_node
  end
  return scope, child
end

--- Whether `name` is one of the words in the text of `node`.
local function mentions(node, name, source)
  return node ~= nil
    and (' ' .. ts.get_node_text(node, source):gsub('[^%w_\128-\255]+', ' ') .. ' '):find(
        ' ' .. name .. ' ',
        1,
        true
      )
      ~= nil
end

---@class tsl.python.Class
---@field id string node id
---@field name string
---@field path string name after those of the classes and functions around it (`A.Meta`)
---@field body table<string, integer> names bound in the class body, to the byte after the first binding
---@field fields table<string, true> names assigned through self or the class name
---@field bases { name: string, class: tsl.python.Class? }[] as written (`mod.Base`), and class when it is in this file

---@class tsl.python.Facts
---@field root TSNode
---@field governed table<string, table<string, 'global'|'nonlocal'>> scope node id -> name
---@field ruled table<string, true> every name in a global or nonlocal statement
---@field bound table<string, true> scope node id .. name; filled in by `def`
---@field functions table<string, TSNode> function_definition by id of the scope it is bound in .. name
---@field classes table<string, tsl.python.Class> by node id
---@field named table<string, tsl.python.Class> by path
---@field count table<string, integer> classes (paths) with that name
---@field modules table<string, true> dotted modules imported whole (`import a.b`)
---@field parsed table<string, true> variables set to what `parse_args()` returns, the options of the command line
---@field replace table<string, true> names the `replace` of dataclasses or copy is imported under

--- Names of the function or class `node` and of those around it, joined by dots.
local function path_of(node, source)
  local names = {}
  while node do
    local name = node:field('name')[1]
    if name then
      table.insert(names, 1, ts.get_node_text(name, source))
    end
    node = around(node)
  end
  return table.concat(names, '.')
end

--- The class around `node`.
---@return tsl.python.Class?
local function class_around(node, facts)
  repeat
    node = around(node)
  until not node or node:type() == 'class_definition'
  return node and facts.classes[node:id()]
end

--- The class of this file that the expression `object` stands for: `self` and `cls` the one around
--- them, `Name` the one visible under that name, `A.Meta` the one inside of A.
---@return tsl.python.Class?
local function class_of(object, facts, source)
  if object:type() == 'attribute' then
    local text = ts.get_node_text(object:field('attribute')[1], source)
    local outer = facts.count[text] and class_of(object:field('object')[1], facts, source)
    return outer and facts.named[outer.path .. '.' .. text] or nil
  elseif object:type() ~= 'identifier' then
    return nil
  end
  local text = ts.get_node_text(object, source)
  if text == 'self' or text == 'cls' then
    return class_around(object, facts)
  elseif not facts.count[text] then
    return nil
  end
  local scope, child = around(object)
  local direct = true
  while scope do
    -- names of a class body are seen from that body only
    if
      scope:type() == 'function_definition'
      or (direct and scope:type() == 'class_definition' and child:type() == 'block')
    then
      local class = facts.named[path_of(scope, source) .. '.' .. text]
      if class then
        return class
      end
    end
    direct = direct and child:type() ~= 'block'
    scope, child = around(scope)
  end
  return facts.named[text]
end

--- The class whose bases `object` reaches, when that is `super()` or `super(Name, self)`.
---@return tsl.python.Class?
local function super_of(object, facts, source)
  local callee = object:type() == 'call' and object:field('function')[1]
  if callee and ts.get_node_text(callee, source) == 'super' then
    local named = object:field('arguments')[1]:named_child(0)
    return named and class_of(named, facts, source) or class_around(object, facts)
  end
end

local query ---@type vim.treesitter.Query
local last ---@type tsl.python.Facts?

--- What the hooks need to know about the whole file, collected once per tree.
---@return tsl.python.Facts
local function facts_of(node, source)
  local root = node:tree():root()
  if last and last.root:equal(root) then
    return last
  end
  query = query
    or ts.query.parse(
      'python',
      [[
    (global_statement (identifier) @global)
    (nonlocal_statement (identifier) @nonlocal)
    (import_statement name: (dotted_name (identifier) . (identifier)) @module)
    (class_definition) @class
    (class_definition name: (identifier) @bound)
    (function_definition name: (identifier) @bound)
    (assignment left: [(identifier) @bound (pattern_list (identifier) @bound) (tuple_pattern (identifier) @bound)])
    (assignment left: [(attribute) @field (pattern_list (attribute) @field)])
    (as_pattern_target (attribute) @field)
    (assignment left: (identifier) @parsed right: (call function: (attribute attribute: (identifier) @_call))
      (#eq? @_call "parse_args"))
    (import_from_statement module_name: (dotted_name) @_from name: [
      (dotted_name) @replace (aliased_import name: (dotted_name) @replace)]
      (#any-of? @_from "dataclasses" "copy") (#eq? @replace "replace"))
  ]]
    )
  local facts = {
    root = root,
    governed = {},
    ruled = {},
    bound = {},
    functions = {},
    classes = {},
    named = {},
    count = {},
    modules = {},
    parsed = {},
    replace = {},
  }
  for id, n in query:iter_captures(root, source) do
    local cap = query.captures[id]
    if cap == '_from' or cap == '_call' then -- only there for its predicate
    elseif cap == 'parsed' then
      facts.parsed[ts.get_node_text(n, source)] = true
    elseif cap == 'replace' then
      facts.replace[ts.get_node_text(n:parent():field('alias')[1] or n, source)] = true
    elseif cap == 'module' then
      facts.modules[ts.get_node_text(n, source)] = true
    elseif cap == 'class' then
      local name = ts.get_node_text(n:field('name')[1], source)
      local class =
        { id = n:id(), name = name, path = path_of(n, source), body = {}, fields = {}, bases = {} }
      for base in (n:field('superclasses')[1] or n:field('name')[1]):iter_children() do
        base = base:type() == 'subscript' and base:field('value')[1] or base -- `Generic[T]`
        local last_name = base:type() == 'attribute' and base:field('attribute')[1] or base
        if last_name:type() == 'identifier' then
          class.bases[#class.bases + 1] =
            { name = ts.get_node_text(base, source), class = class_of(base, facts, source) }
        end
      end
      facts.classes[n:id()] = class
      if not facts.named[class.path] then
        facts.named[class.path] = class
        facts.count[name] = (facts.count[name] or 0) + 1
      end
    elseif cap == 'field' then
      local class = class_of(n:field('object')[1], facts, source)
      if class then
        class.fields[ts.get_node_text(n:field('attribute')[1], source)] = true
      end
    else
      local parent = n:parent()
      local named = SCOPE[parent:type()]
      local scope = around(named and parent or n)
      if parent:type() == 'function_definition' then
        -- ponytail: of several (overloads, `if`/`else`) the last one, as an occurrence has one symbol
        facts.functions[(scope or root):id() .. ts.get_node_text(n, source)] = parent
      end
      if scope and cap ~= 'bound' then
        local names = facts.governed[scope:id()] or {}
        facts.governed[scope:id()] = names
        local name = ts.get_node_text(n, source)
        names[name], facts.ruled[name] = cap, true
      elseif scope and scope:type() == 'class_definition' then
        while not named and parent:type() ~= 'assignment' do
          parent = parent:parent()
        end
        local body, name = facts.classes[scope:id()].body, ts.get_node_text(n, source)
        body[name] = body[name] or select(3, parent:end_())
      end
    end
  end
  last = facts
  return facts
end

--- What members of `class` carry as their owner: its name, or its path when the file has several
--- classes of that name (`class Meta` in two models).
local function label(class, facts)
  return facts.count[class.name] > 1 and class.path or class.name
end

--- Label of the class that defines the member `name` of `class`, searching its bases: a field
--- assigned through self belongs to the base that has it. For a member found nowhere, the first
--- base from another file (second result), as it may come from there. With `inherited`, only the
--- bases are searched.
---@param class tsl.python.Class
---@return string? owner, string? foreign
local function defining(class, name, facts, inherited)
  if not inherited and class.body[name] then
    return label(class, facts)
  end
  local foreign
  for _, base in ipairs(class.bases) do
    local owner, from = nil, base.name
    if base.class then
      owner, from = defining(base.class, name, facts)
    end
    if owner then
      return owner
    end
    foreign = foreign or from
  end
  return not inherited and class.fields[name] and label(class, facts) or nil, foreign
end

--- What the member `name` of an object of `class` carries as its owner.
local function owner_in(class, name, facts)
  local owner, foreign = defining(class, name, facts)
  return owner or foreign or label(class, facts)
end

--- Class a member reached through `object` belongs to; nil when `object` names no known class.
local function owner_of(object, name, facts, source)
  local class = class_of(object, facts, source)
  if class then
    return owner_in(class, name, facts)
  end
  class = super_of(object, facts, source)
  if class then
    -- ponytail: of several bases from other files the first one, and never the sibling a mixin
    -- gets there; more needs a list of owners in `recv`
    local owner, foreign = defining(class, name, facts, true)
    return owner or foreign or 'object'
  end
end

--- 'global' or 'nonlocal' when a statement in the function or class body that binds `name` for
--- `node` says so. With `reading`, a function around that body can say it too, as long as no
--- function in between binds the name.
local function declared(node, name, source, reading)
  local facts = facts_of(node, source)
  local direct = true
  while facts.ruled[name] do
    local scope, child = around(node)
    if not scope then
      return nil
    end
    local id, stype, body = scope:id(), scope:type(), child:type() == 'block'
    if stype == 'function_definition' or stype == 'class_definition' then
      -- names of a class body are seen from that body only
      if body and (direct or stype == 'function_definition') then
        local how = (facts.governed[id] or {})[name]
        if how or not reading or facts.bound[id .. name] then
          return how
        end
      end
      direct = direct and not body
    elseif facts.bound[id .. name] then
      return nil -- a lambda or comprehension with a variable of that name
    end
    node = scope
  end
end

--- The parameter `name` of the function `fn`.
---@return TSNode?
local function parameter(fn, name, source)
  local params = fn:field('parameters')[1]
  for param in (params or fn):iter_children() do
    while param and param:named() and param:type() ~= 'identifier' do
      param = param:field('name')[1] or param:named_child(0)
    end
    if params and param and param:named() and ts.get_node_text(param, source) == name then
      return param
    end
  end
end

--- Whether the function around the type parameter `node` has a value parameter of that name.
local function also_value(node, name, source)
  local scope, child = around(node)
  return scope ~= nil and child:type() == 'type_parameter' and parameter(scope, name, source) ~= nil
end

--- The function of this file that the bare name `node` stands for.
---@return TSNode?
local function function_of(node, facts, source)
  local name, direct = ts.get_node_text(node, source), true
  local scope, child = around(node)
  while scope do
    local stype, body = scope:type(), child:type() == 'block'
    local class = stype == 'class_definition'
    -- names of a class body are seen from that body only, those of a function not from its header
    if (body or not class and stype ~= 'function_definition') and (direct or not class) then
      local key = scope:id() .. name
      if facts.functions[key] or facts.bound[key] then
        return facts.functions[key]
      end
    end
    direct = direct and not body
    scope, child = around(scope)
  end
  return facts.functions[facts.root:id() .. name]
end

--- The method `name` of `class` or, with `inherited`, only of its bases.
---@param class tsl.python.Class
---@return TSNode?
local function method_of(class, name, facts, inherited)
  if not inherited and (facts.functions[class.id .. name] or class.body[name]) then
    return facts.functions[class.id .. name]
  end
  for _, base in ipairs(class.bases) do
    local found = base.class and method_of(base.class, name, facts)
    if found then
      return found
    end
  end
end

--- The function of this file whose parameter `name` the keyword argument `node` (`f(name=1)`) sets.
-- ponytail: a method of an object of unknown type and a function of another file are not found; both
-- need the index. A rename counts them, see `keyword_arguments` in symbols.lua.
---@return TSNode?
local function called(node, name, source)
  local call = node:parent():parent():parent()
  local callee = call and call:type() == 'call' and call:field('function')[1]
  if not callee then
    return nil
  end
  local facts, fn = facts_of(node, source), nil
  local class = class_of(callee, facts, source)
  if class then
    fn = method_of(class, '__init__', facts) or method_of(class, '__new__', facts)
  elseif callee:type() == 'identifier' then
    fn = function_of(callee, facts, source)
  elseif callee:type() == 'attribute' then
    local object = callee:field('object')[1]
    local super = super_of(object, facts, source)
    class = super or class_of(object, facts, source)
    fn = class
      and method_of(
        class,
        ts.get_node_text(callee:field('attribute')[1], source),
        facts,
        super ~= nil
      )
  end
  local param = fn and parameter(fn, name, source)
  -- `f(kwargs=1)` is an entry of `**kwargs`
  return param and not param:parent():type():find('splat') and fn or nil
end

--- `x` in `f(x=1)`: a field when the call builds a class without a constructor of its own (a
--- dataclass, a named tuple) or copies such an object (`replace(obj, x=1)`, `obj._replace(x=1)`),
--- else a parameter of the callee (see called), kept apart from members by `ns`.
-- A capitalized callee from another file is taken for such a class; one with an `__init__` is told by the
-- index, see `Links:sets_parameter` in symbols.lua.
---@return tsl.RefRule|false
local function keyword(node, name, source)
  local call = node:parent():parent():parent()
  local callee = call and call:type() == 'call' and call:field('function')[1]
  local last_name = callee and callee:type() == 'attribute' and callee:field('attribute')[1]
    or callee
  if not last_name or last_name:type() ~= 'identifier' then
    return false
  end
  local facts, text = facts_of(node, source), ts.get_node_text(last_name, source)
  local object = callee:field('object')[1]
  local from = object and ts.get_node_text(object, source)
  local copied
  if text == '_replace' then
    copied = object
  elseif
    not object and facts.replace[text]
    or text == 'replace' and (from == 'dataclasses' or from == 'copy')
  then
    copied = node:parent():parent():named_child(0)
  end
  if copied then
    return { member = true, recv = owner_of(copied, name, facts, source) }
  end
  local class = class_of(callee, facts, source)
  if class then
    return not defining(class, '__init__', facts)
      and not defining(class, '__new__', facts)
      and { member = true, recv = owner_of(callee, name, facts, source) }
  end
  local class_like = text:find('^_*%u')
  return {
    member = true,
    recv = text,
    ns = not class_like and 'argument' or nil,
    kind = class_like and 'argument' or nil,
  }
end

local TYPEPARAM = [[(type_parameter (type [
      (identifier) @local.definition.typeparam
      (splat_type (identifier) @local.definition.typeparam)
      (constrained_type . (type (identifier) @local.definition.typeparam))]))]]

---@type tsl.Pack
return {
  query = ([[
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
      (_ (identifier) @local.definition.var)
      (tuple (_ (identifier) @local.definition.var))
      (tuple (tuple (_ (identifier) @local.definition.var)))
      (list (_ (identifier) @local.definition.var))])

    (keyword_argument name: (identifier) @local.definition.parameter)
    (case_pattern (dotted_name . (identifier) @local.definition.var .))
    (keyword_pattern (dotted_name . (identifier) @local.definition.var .))
    (case_pattern (as_pattern (identifier) @local.definition.var))
    (splat_pattern (identifier) @local.definition.var)

    (type_alias_statement left: (type (identifier) @local.definition.type))
    ((type_alias_statement left: (type (generic_type . (identifier) @local.definition.type (type_parameter)))) @local.scope
      (#set! definition.type.scope "parent"))
    (type_alias_statement left: (type (generic_type TYPEPARAM)))
    (function_definition type_parameters: TYPEPARAM)
    (class_definition type_parameters: TYPEPARAM)
    (typed_parameter [(list_splat_pattern (identifier) @local.definition.parameter)
      (dictionary_splat_pattern (identifier) @local.definition.parameter)])

    ; names in strings: `-> 'Node | None'`, `-> t.Optional['Node']`, `cast('Node', x)`, `__all__ = ['Node']`
    (type (string (string_content) @local.references))
    (type (subscript subscript: (string (string_content) @local.references)))
    ((call function: (_) @_cast arguments: (argument_list . (string (string_content) @local.references)))
      (#any-of? @_cast "cast" "typing.cast" "t.cast"))
    ((_ left: (identifier) @_all right: [(list (string (string_content) @local.reference)) (tuple (string (string_content) @local.reference))])
      (#eq? @_all "__all__") (#lua-match? @local.reference "^[%a_][%w_]*$"))
    ; and the attributes in `__slots__ = ('a', 'b')`
    (class_definition body: (block (expression_statement (assignment left: (identifier) @_slots right: [
      (string (string_content) @local.reference)
      (_ (string (string_content) @local.reference))]))
      (#any-of? @_slots "__slots__" "__match_args__") (#lua-match? @local.reference "^[%a_][%w_]*$")))
  ]]):gsub('TYPEPARAM', TYPEPARAM),

  -- `import a.b` binds `a`, and `a.b` as receiver (see ref)
  imports = [[
    (import_statement name: (dotted_name . (identifier) @import.path @import.name))
    (import_statement name: (dotted_name (identifier) . (identifier)) @import.path @import.name)
    (import_statement name: (aliased_import name: (dotted_name) @import.path alias: (identifier) @import.alias))
    (import_from_statement module_name: (_) @import.path name: [
      (dotted_name) @import.name
      (aliased_import name: (dotted_name) @import.item alias: (identifier) @import.name)])
    (import_from_statement module_name: (_) @import.path (wildcard_import))
  ]],

  -- the stock query makes every import statement a scope of its own
  scope = function(node)
    if node:type():find('import') then
      return false
    end
  end,

  member_scopes = { class_definition = 'member' },
  globals = false, -- a name nothing in the file binds is a builtin
  -- methods of strings, bytes, lists, dicts, sets and files
  builtin_methods = langs.set(
    'add append capitalize casefold center clear close copy count decode difference difference_update discard'
      .. ' encode endswith expandtabs extend find fileno flush format format_map fromhex fromkeys get hex index insert intersection'
      .. ' intersection_update isalnum isalpha isascii isdecimal isdigit isdisjoint isidentifier islower isnumeric isprintable isspace'
      .. ' issubset issuperset istitle isupper items join keys ljust lower lstrip maketrans partition pop popitem read readable readline'
      .. ' readlines remove removeprefix removesuffix replace reverse rfind rindex rjust rpartition rsplit rstrip seek seekable'
      .. ' setdefault sort split splitlines startswith strip swapcase symmetric_difference symmetric_difference_update tell title'
      .. ' translate truncate union update upper values writable write writelines zfill'
  ),
  empty_bases = langs.set('object ABC Generic Protocol'),
  qualified = true, -- `mod.name` reaches the top-level `name` of mod.py
  keywords = 'False None True and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield',

  def = function(node, kind, name, source)
    local parent = node:parent()
    local ptype = parent:type()
    if ptype == 'keyword_argument' then
      -- not a definition, but only a weak one can name the scope it is looked up in
      local fn = called(node, name, source)
      return fn and { weak = 'scope', scope = fn } or false
    elseif node:type() == 'as_pattern_target' or ptype == 'subscript' then
      return false -- stock captures the wrapper of `as (a, b)`, and `d` and `k` of `d[k] = 1` in a class
    elseif ptype == 'attribute' then
      -- `self.x = 1` defines a member of the class; the receiver is a plain reference
      local owner = owner_of(parent:field('object')[1], name, facts_of(node, source), source)
      return is_field(node, 'attribute') and { member = true, recv = owner, loose = not owner }
    elseif
      (
        ptype == 'default_parameter'
        or ptype == 'typed_default_parameter'
        or ptype == 'named_expression'
      ) and not is_field(node, 'name')
    then
      return false -- stock also captures the value of `a=b` / `(a := b)`
    elseif
      kind == 'import'
      and ptype == 'dotted_name'
      and node:prev_sibling()
      and parent:parent():type() == 'import_statement'
    then
      return false -- `import os.path` binds only `os`
    elseif kind == 'parameter' then
      local facts, scope = facts_of(node, source), around(node)
      if scope then
        facts.bound[scope:id() .. name] = true
      end
      return nil
    elseif kind == 'typeparam' then
      -- lexical in a class too; `def f[T](T: T)` has two different T
      return { member = false, ns = also_value(node, name, source) and 'type' or nil }
    end
    local facts = facts_of(node, source)
    local home = around(SCOPE[ptype] and parent or node) -- where the name is bound, but for `:=`
    local lifted
    if ptype == 'named_expression' then
      -- `:=` in comprehensions binds in the function around them, in a header outside of it
      local scope, child = around(node)
      while scope and scope:type() ~= 'lambda' and child:type() ~= 'block' do
        lifted = scope
        scope, child = around(scope)
      end
      home = scope
      if scope and scope:type() == 'lambda' then
        return lifted and { scope = lifted:parent(), range = node } or nil
      end
    end
    if home then
      facts.bound[home:id() .. name] = true
    end
    local how = declared(node, name, source)
    if how == 'global' then
      return { scope = 'global' }
    elseif how then
      return { weak = true } -- a use of the variable of whichever function around has it
    elseif lifted then
      return { scope = lifted:parent(), range = node }
    end
    local class = home and facts.classes[home:id()]
    return {
      decl = ptype == 'assignment' and not parent:field('right')[1] or nil, -- `x: int`
      recv = class and label(class, facts),
    }
  end,

  ref = function(node, name, source)
    local parent = node:parent()
    local ptype = parent:type()
    if node:type() == 'string_content' then
      local holder = parent:parent()
      local first = holder:type() == 'type' and not holder:prev_named_sibling()
      local slots = holder:type() == 'assignment' and holder or holder:parent()
      local class = slots:type() == 'assignment' and class_around(node, facts_of(node, source))
      if class and ts.get_node_text(slots:field('left')[1], source) ~= '__all__' then
        return { member = true, recv = owner_in(class, name, facts_of(node, source)) }
      elseif holder:type() == 'type' and holder:parent():type() == 'type_parameter' then
        holder = holder:parent():parent()
      elseif holder:type() ~= 'type' and holder:type() ~= 'subscript' then
        return { scope = 'global' } -- in `__all__` or `cast()`
      end
      local head = ts.get_node_text(holder:child(0), source):match('[%w_]+$')
      if head == 'Literal' or (head == 'Annotated' and not first) then
        return false -- plain strings
      end
    end
    if ptype == 'attribute' then
      if is_field(node, 'attribute') then
        local facts, object = facts_of(node, source), parent:field('object')[1]
        local path = object:type() == 'attribute' and ts.get_node_text(object, source)
        local owner = path and facts.modules[path] and path or owner_of(object, name, facts, source)
        local parsed = object:type() == 'identifier'
          and facts.parsed[ts.get_node_text(object, source)]
        return { member = true, recv = owner, loose = parsed and not owner or nil }
      end
    elseif ptype == 'keyword_argument' then
      if is_field(node, 'name') then
        return keyword(node, name, source)
      end
    elseif ptype == 'keyword_pattern' then
      -- `x` in `case Point(x=px)`
      local pattern = parent:parent():parent()
      local class = pattern and pattern:type() == 'class_pattern' and pattern:named_child(0)
      local last_name = class and class:named_child(class:named_child_count() - 1)
      return {
        member = true,
        recv = last_name
            and (owner_of(last_name, name, facts_of(node, source), source) or ts.get_node_text(
              last_name,
              source
            ))
          or nil,
      }
    elseif ptype == 'global_statement' then
      return { scope = 'global' }
    elseif ptype == 'dotted_name' then
      local outer = parent:parent()
      local otype = outer:type()
      if otype == 'aliased_import' and outer:parent():type() == 'import_from_statement' then
        return { ns = 'import' } -- `c` in `from m import c as d`: a name of the other module
      elseif otype == 'import_statement' and node:prev_sibling() then
        return { member = true } -- `path` in `import os.path`
      elseif otype:find('import') then
        return false -- module path
      elseif node:prev_sibling() then
        return { member = true } -- `RED` in `case Color.RED | Color.BLUE`
      end
      return nil
    end
    -- defaults, annotations and bases are evaluated outside the scope they are written in, as is
    -- the first iterable of a comprehension; only type parameters are seen from there
    local scope, child = around(node)
    local stype = scope and scope:type()
    local outside
    if stype == 'function_definition' or stype == 'class_definition' then
      if child:type() ~= 'block' then
        if mentions(scope:field('type_parameters')[1], name, source) then
          return { ns = 'type', fallback = true }
        end
        outside = true
      elseif stype == 'class_definition' then
        -- in `x = x` the right side is still the global x (Python skips even functions in between)
        local bound = facts_of(node, source).classes[scope:id()].body[name]
        if bound and select(3, node:start()) < bound then
          return { scope = 'global' }
        end
      end
    elseif stype == 'lambda' then
      outside = child:type() == 'lambda_parameters'
    elseif stype then
      local first = scope:named_child(1)
      while first and first:type() ~= 'for_in_clause' do -- a comment
        first = first:next_named_sibling()
      end
      local iterable = first and first:equal(child) and first:field('right')[1]
      outside = iterable and select(3, node:start()) >= select(3, iterable:start())
    end
    if declared(outside and scope or node, name, source, true) == 'global' then
      return { scope = 'global' }
    end
    return outside and { scope = 'parent' } or nil
  end,
}
