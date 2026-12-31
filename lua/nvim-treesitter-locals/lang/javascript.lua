local langs = require('nvim-treesitter-locals.lang')
local is_field, set = langs.is_field, langs.set
local text = vim.treesitter.get_node_text

-- Valid for javascript, typescript and tsx.
local ecma = [[
  (generator_function_declaration) @local.scope
  (generator_function) @local.scope
  (class) @local.scope
  (class_declaration) @local.scope
  (switch_body) @local.scope

  (generator_function_declaration name: (identifier) @local.definition.function)
  (function_expression name: (identifier) @local.definition.function)
  (generator_function name: (identifier) @local.definition.function)
  (class_declaration name: (_) @local.definition.class)
  (class name: (_) @local.definition.class)
  (variable_declarator name: (identifier) @local.definition.function value: [(arrow_function) (function_expression)])
  (import_clause (identifier) @local.definition.import)
  (export_specifier alias: (identifier) @local.definition.var)
  (namespace_export (identifier) @local.definition.var)

  (for_in_statement kind: _ left: (identifier) @local.definition.var)
  (catch_clause parameter: (identifier) @local.definition.parameter)
  (array_pattern (identifier) @local.definition.var)
  (assignment_pattern left: (identifier) @local.definition.var)
  (object_pattern (shorthand_property_identifier_pattern) @local.definition.var)
  (object_assignment_pattern left: (shorthand_property_identifier_pattern) @local.definition.var)
  (pair_pattern value: (identifier) @local.definition.var)
  (rest_pattern (identifier) @local.definition.var)

  (labeled_statement label: (statement_identifier) @local.definition.label)
  (break_statement label: (statement_identifier) @local.reference)
  (continue_statement label: (statement_identifier) @local.reference)

  (method_definition name: (private_property_identifier) @local.definition.method)
  (pair key: (property_identifier) @local.definition.field)
  (assignment_expression left: (member_expression
    object: (_) @_e (#eq? @_e "module.exports")
    property: (property_identifier) @local.definition.field))
  (assignment_expression left: (member_expression
    object: (identifier)
    property: (property_identifier) @local.definition.field))
  (assignment_expression left: (member_expression
    object: (member_expression property: (property_identifier) @_p (#eq? @_p "prototype"))
    property: (property_identifier) @local.definition.field))
  (member_expression property: [(property_identifier) (private_property_identifier)] @local.reference)
  (assignment_expression left: (member_expression) right: (object (pair key: (property_identifier) @local.reference)))
  (pair_pattern key: (property_identifier) @local.reference)
  (subscript_expression index: (string . (string_fragment) @local.reference .) (#lua-match? @local.reference "^[%a_$][%w_$]*$"))
]]
-- Not valid for typescript (no JSX there).
local jsx = [[
  (jsx_attribute (property_identifier) @local.reference)
]]

-- One match per bound name; the nameless patterns cover `import './m'`, `export * from './m'` and
-- calls whose result is not bound to a plain name.
local imports = [[
  (import_statement source: (string) @import.path)
  (export_statement source: (string) @import.path)
  (import_statement
    (import_clause [
      (identifier) @import.alias
      (named_imports (import_specifier name: (_) @import.name !alias))
      (named_imports (import_specifier name: (_) @import.item alias: (identifier) @import.name))
    ])
    source: (string) @import.path)
  (import_statement (import_clause (namespace_import (identifier) @import.alias)) source: (string) @import.path (#set! import.star))
  (export_statement
    (export_clause (export_specifier name: [(_) "default"] @import.name alias: (_)? @import.as))
    source: (string) @import.path)
  (export_statement (namespace_export (identifier) @import.alias) source: (string) @import.path (#set! import.star))
  (assignment_expression left: (_) @_l right: [(identifier) (object)] @export (#eq? @_l "module.exports"))
  (export_statement value: [(identifier) (object)] @export)
  (export_statement "default" declaration: (_ name: (_) @export))
  (call_expression
    function: [(import) (identifier) @_f]
    arguments: (arguments . [(string) (template_string)] @import.path)
    (#eq? @_f "require"))
  (variable_declarator
    name: [
      (identifier) @import.alias
      (object_pattern (shorthand_property_identifier_pattern) @import.name)
      (object_pattern (pair_pattern key: (_) @import.item value: (identifier) @import.name))
    ]
    value: [
      (call_expression
        function: (identifier) @_f
        arguments: (arguments . [(string) (template_string)] @import.path))
      (await_expression (call_expression
        function: (import)
        arguments: (arguments . [(string) (template_string)] @import.path)))
    ]
    (#eq? @_f "require"))
]]

local MEMBER = set('property_identifier private_property_identifier')
local PATTERN = set(
  'array_pattern object_pattern pair_pattern assignment_pattern object_assignment_pattern rest_pattern'
)
local PARAM =
  set('formal_parameters required_parameter optional_parameter arrow_function catch_clause')
local FUNCTION = set(
  'function_declaration function_expression arrow_function method_definition generator_function_declaration'
    .. ' generator_function class_static_block internal_module module'
)
local FUNCTION_VALUE = set('arrow_function function_expression generator_function')
local SPACE = set('internal_module enum_declaration import_alias') -- what `ns` in the type `ns.T` can name
local MODIFIER = set('accessibility_modifier readonly override_modifier')
-- Bodies that own their members, what may stand between one and its name, and where the name is.
local BODY = set('object object_type class_body interface_body')
local WRAPPER = set(
  'parenthesized_expression as_expression satisfies_expression union_type intersection_type parenthesized_type'
    .. ' type_annotation'
)
local NAMED = {
  variable_declarator = 'name',
  type_alias_declaration = 'name',
  class = 'name',
  class_declaration = 'name',
  abstract_class_declaration = 'name',
  interface_declaration = 'name',
}
local KEYED = {
  pair = 'key',
  property_signature = 'name',
  public_field_definition = 'name',
  field_definition = 'property',
}
-- `Partial<T>` has the keys of `T`, and so have the elements of `Array<T>`
local SAME_KEYS = set('Partial Required Readonly Pick Omit Array ReadonlyArray')

local function is_nullish(node, source)
  return node ~= nil and node:type() == 'literal_type' and text(node, source):find('^[nu]') ~= nil -- null, undefined
end

--- Name of the type whose keys a literal annotated with `node` has: `P` for `P`, `ns.P`, `P<X>`,
--- `P | null` and, for the elements of an array, `P[]`.
local function type_name(node, source)
  while node and node:type() ~= 'type_identifier' do
    local t = node:type()
    if t == 'type_annotation' or t == 'array_type' or t == 'readonly_type' then
      node = node:named_child(0)
    elseif t == 'union_type' then
      local a, b = node:named_child(0), node:named_child(1)
      node = is_nullish(b, source) and a or is_nullish(a, source) and b or nil
    else
      local name = node:field('name')[1]
      local args = node:field('type_arguments')[1]
      node = args and SAME_KEYS[text(name, source)] and args:named_child(0) or name
    end
  end
  local name = node and text(node, source)
  return name ~= 'Record' and name or nil
end

--- What the string type `literal` is a key of: `T['k']`, `Pick<T, 'k' | 'l'>`, `Omit<T, 'k'>`.
---@return boolean key
---@return string? type
local function key_type(literal, source)
  local node = literal
  repeat
    node, literal = node:parent(), node
  until node:type() ~= 'union_type'
  local of = node:named_child(0)
  if node:type() == 'type_arguments' then
    local name = text(node:parent():field('name')[1] or node, source)
    if name ~= 'Pick' and name ~= 'Omit' then
      return false
    end
  elseif node:type() ~= 'lookup_type' then
    return false
  end
  local name = of:type() == 'generic_type'
      and not text(of, source):find('Array<')
      and of:field('name')[1]
    or of
  -- (`ns.T` has to be counted: `T` alone says nothing here)
  return not of:equal(literal), name:type() == 'type_identifier' and type_name(of, source) or nil
end

--- `b` of the path `a.b`, `P` of `P.prototype`.
local function last_name(node, source)
  return text(node, source):gsub('%.prototype$', ''):match('[%w_$]+$')
end

--- Whether `args` are the arguments of `Object.freeze(...)`.
local function is_freeze(args, source)
  local fn = args:type() == 'arguments' and args:parent():field('function')[1]
  -- the type first: the text of `(function () { ... })({})` can be the whole file
  return fn and fn:type() == 'member_expression' and text(fn, source) == 'Object.freeze'
end

--- What is known about the tree of `node`, kept for the last tree: the hooks ask for every name.
local last = {} ---@type { root: TSNode, module: boolean?, spaces: table<string, true>, paths: table<string, true>, owners: table<string, string>, typed: table<string, true>, offers: table<string, string|false>?, blocks: table<string, table<string, table<string, true|string>>> }
local function tree_info(node)
  local root = node:tree():root()
  if not (last.root and last.root:equal(root)) then
    last = { root = root, spaces = {}, paths = {}, owners = {}, typed = {}, blocks = {} }
  end
  return last
end

--- Name the members of an object, type literal or class body are reached through: `a` for
--- `const a = { k: 1 }` and `x.a = { k: 1 }`, the type for `const a: T = { k: 1 }`, `a.b` for the
--- inner one of `const a = { b: { k: 1 } }`. A literal without a name is an owner of its own, told
--- by its position. `typed`: the literals with the keys of a type.
local owner

local function find_owner(body, source)
  local literal = body:type() == 'object'
  local node, element = body:parent(), false
  local row, col = body:start()
  while true do
    if not node then -- in the tree of unfinished code a node may have no parent
      return '@' .. row .. ':' .. col
    end
    local t = node:type()
    local up = node:parent()
    if literal and (t == 'as_expression' or t == 'satisfies_expression') then
      local name = type_name(node:named_child(1), source)
      if name then
        tree_info(body).typed[body:id()] = true
        return name
      end
    elseif literal and t == 'array' then
      element = true
    elseif is_freeze(node, source) then
      up = up:parent()
    elseif not (WRAPPER[t] or t == 'class' and not node:field('name')[1]) then
      break
    end
    node = up
  end
  local t = node:type()
  -- not every node is asked for its type: an argument list can have thousands of children
  local typed = literal
    and (NAMED[t] or KEYED[t] or PARAM[t])
    and type_name(node:field('type')[1], source)
  if typed then
    tree_info(body).typed[body:id()] = true
    return typed
  end
  local field = not element and (NAMED[t] or KEYED[t])
  local name = field and node:field(field)[1]
  if name and name:child_count() == 0 then
    local holder = KEYED[t] and node:parent()
    if not holder then
      return text(name, source)
    elseif BODY[holder:type()] then
      local path = owner(holder, source) .. '.' .. text(name, source)
      local info = tree_info(node)
      info.paths[path] = true -- for the ref hook, which runs after all definitions
      info.typed[body:id()] = info.typed[holder:id()]
      return path
    end
  elseif t == 'assignment_expression' and not element then
    -- `P.prototype = {}` gives `P`, `module.exports = {}` gives `exports`
    local left = last_name(node:field('left')[1], source)
    if left then
      return left
    end
  end
  return '@' .. row .. ':' .. col
end

-- Every key asks, and every answer needs those of the literals around it.
function owner(body, source)
  local owners, id = tree_info(body).owners, body:id()
  owners[id] = owners[id] or find_owner(body, source)
  return owners[id]
end

--- Owner of the members set on `this` at `node`: the class, the object, or the constructor function.
local function this_owner(node, source)
  local bound = false -- passed a function that has its own `this`
  node = node:parent()
  while node do
    local t = node:type()
    if t == 'class_body' or bound and t == 'object' then
      return owner(node, source)
    elseif t == 'function_declaration' or bound and t == 'variable_declarator' then
      local name = node:field('name')[1]
      return name and text(name, source)
    elseif bound and t == 'assignment_expression' then
      local class = text(node:field('left')[1], source):match('^([%w_$]+)%.prototype%.')
      if class then
        return class
      end
    end
    bound = bound or t ~= 'arrow_function' and FUNCTION[t]
    node = node:parent()
  end
end

--- The base class whose members `super` at `node` reaches; nil when it is no plain name.
local function super_class(node, source)
  local child
  repeat
    child, node = node, node:parent()
    if node and node:type() == 'object' and child:type() == 'method_definition' then
      return nil -- the prototype of the object
    end
  until not node or node:type() == 'class_body'
  local base ---@type TSNode?
  for part in (node and node:parent() or child):iter_children() do
    base = part:type() == 'class_heritage' and part:named_child(0) or base
  end
  base = base and base:type() == 'extends_clause' and base:field('value')[1] or base
  if not base or base:type() == 'implements_clause' then
    return 'Object'
  end
  local name = (base:type() == 'identifier' or base:type() == 'member_expression')
    and text(base, source)
  return name and name:match('^[%w_$.\128-\255]+$') or nil
end

--- Whether the member `name` of a class belongs to the class itself: written with `static`, or set on `this`
--- in something that is.
local function is_static(name)
  local node, body = name, name:parent()
  while body and not BODY[body:type()] do
    node, body = body, body:parent()
  end
  return body ~= nil
    and body:type() == 'class_body'
    and (node:type() == 'class_static_block' or langs.has(node, 'static'))
end

--- `a.b` for the expression `a.b`, with the owner of `this` in its place; nil when it is no path.
local function path_of(node, source)
  local t = node:type()
  if t == 'member_expression' then
    local base = path_of(node:field('object')[1], source)
    return base and base .. '.' .. text(node:field('property')[1], source)
  end
  return t == 'this' and this_owner(node, source) or t == 'identifier' and text(node, source) or nil
end

--- `P` when `node` is the `name` of `P.prototype.name`.
local function prototype_owner(node, source)
  local object = node:parent():field('object')[1]
  local property = object and object:field('property')[1]
  if property and text(property, source) == 'prototype' then
    return text(object:field('object')[1], source):match('^[%w_$]+$')
  end
end

--- The objects, functions and classes the statements of `block` declare, each with the names of its members.
local function declared(block, source)
  local blocks, id = tree_info(block).blocks, block:id()
  if blocks[id] then
    return blocks[id]
  end
  local out = {}
  blocks[id] = out
  local function declare(name, value)
    while value and WRAPPER[value:type()] do
      value = value:named_child(0)
    end
    local t = value and value:type() or ''
    -- (the members of `const a: T = {}` are those of `T`)
    if
      name
      and (
        FUNCTION[t]
        or t:find('^class')
        or t:find('^abstract_class')
        or t == 'object' and owner(value, source) == text(name, source)
      )
    then
      local members = {}
      for member in (t == 'object' and value or value:field('body')[1] or value):iter_children() do
        local key = member:field('key')[1] or member:field('name')[1] or member:field('property')[1]
        if key then
          members[text(key, source)] = true
        end
      end
      out[text(name, source)] = members
    end
  end
  for stmt in block:iter_children() do
    stmt = stmt:type() == 'export_statement' and stmt:field('declaration')[1] or stmt
    if stmt:type() == 'lexical_declaration' or stmt:type() == 'variable_declaration' then
      for decl in stmt:iter_children() do
        declare(decl:field('name')[1], decl:field('value')[1])
      end
    else
      declare(stmt:field('name')[1], stmt)
    end
  end
  return out
end

--- Whether `a.name = value` at `target` adds a member to `a`, rather than set one it has.
-- ponytail: only next to the declaration of `a`, not in a nested block or function: there a
-- parameter may have that name; needs a lookup of `a` in the scopes.
local function adds_member(target, name, source)
  local object = text(target:field('object')[1], source)
  if object == 'exports' then
    return true
  end
  local stmt = target:parent()
  while stmt:type() == 'assignment_expression' do -- `a.x = a.y = value`
    stmt = stmt:parent()
  end
  local members = stmt:type() == 'expression_statement' and declared(stmt:parent(), source)[object]
  if not members or members[name] and members[name] ~= target:id() then
    return false
  end
  members[name] = target:id() -- the same tree may be analyzed again, after `:w` for example
  return true
end

--- Whether a variable's value is another module: `require('m')`, `await import('m')`. Of a computed
--- path nothing is known: `require(path.join(dir, 'm'))` is a value like any other.
local function is_require(value, source)
  if value and value:type() == 'await_expression' then
    value = value:named_child(0)
  end
  local fn = value and value:type() == 'call_expression' and value:field('function')[1]
  if
    fn and (fn:type() == 'import' or fn:type() == 'identifier' and text(fn, source) == 'require')
  then
    local path = value:field('arguments')[1]:named_child(0)
    return path ~= nil and (path:type() == 'string' or path:type() == 'template_string')
  end
  return false
end

--- Whether `node` is `exports` or `module.exports`.
local function is_exports(node, source)
  if node:type() == 'member_expression' then
    local object, property = node:field('object')[1], node:field('property')[1]
    return object:type() == 'identifier'
      and text(object, source) == 'module'
      and text(property, source) == 'exports'
  end
  return node:type() == 'identifier' and text(node, source) == 'exports'
end

--- `void 0`, which compilers give a name first.
local function is_void(value, source)
  return value:type() == 'undefined'
    or value:type() == 'unary_expression' and text(value, source) == 'void 0'
end

--- What a script exports of its own names with `exports.b = a` or `module.exports = { b: a }`: `a` for `b`. false for
--- one that gets something else, too.
---@return table<string, string|false>
local function offers(node, source)
  local info = tree_info(node)
  if info.offers then
    return info.offers
  end
  local out, names = {}, {}
  info.offers = out
  for stmt in info.root:iter_children() do
    local t = stmt:type()
    if t == 'lexical_declaration' or t == 'variable_declaration' then
      for decl in stmt:iter_children() do
        local name, value = decl:field('name')[1], decl:field('value')[1]
        if name and name:type() == 'object_pattern' then
          for part in name:iter_children() do
            names[text(part, source)] = part:type() == 'shorthand_property_identifier_pattern'
              or nil
          end
        elseif name and not is_require(value, source) then -- (else a name for another module as a whole)
          names[text(name, source)] = true
        end
      end
    elseif t:find('_declaration$') and stmt:field('name')[1] then
      names[text(stmt:field('name')[1], source)] = true
    end
  end
  if names.exports or names.module then
    return out
  end
  local function offer(name, value)
    if value and is_void(value, source) then
      return
    end
    local own = value
        and value:type():find('identifier$')
        and names[text(value, source)]
        and text(value, source)
      or false
    name = text(name, source)
    out[name] = (out[name] == nil or out[name] == own) and own
  end
  for stmt in info.root:iter_children() do
    local value = stmt:type() == 'expression_statement' and stmt:named_child(0)
    local lefts = {}
    while value and value:type() == 'assignment_expression' do -- `exports.a = exports.b = value`
      lefts[#lefts + 1], value = value:field('left')[1], value:field('right')[1]
    end
    for _, left in ipairs(value and lefts or {}) do
      if left:type() == 'member_expression' and is_exports(left:field('object')[1], source) then
        offer(left:field('property')[1], value)
      elseif
        left:type() == 'member_expression'
        and is_exports(left, source)
        and value:type() == 'object'
      then
        for part in value:iter_children() do
          local short = part:type() == 'shorthand_property_identifier'
          local key = short and part or part:field('key')[1] or part:field('name')[1]
          if key then
            offer(key, short and part or part:field('value')[1])
          end
        end
      end
    end
  end
  out.default = nil -- (importers name that as they like)
  for name, own in pairs(out) do
    if own and own ~= name and out[own] ~= nil and out[own] ~= own then
      out[name] = false -- `exports.get = getAsync; exports.getSync = get`: for importers `get` is the other one
    end
  end
  return out
end

--- Whether a function around `node` has a parameter or variable of its own called `name`.
local function is_shadowed(node, name, source)
  local word = '%f[%w_$]' .. name .. '%f[^%w_$]'
  while node:type() ~= 'program' do -- (its names: see `offers`; `field` goes through all of its children)
    local params = node:field('parameters')[1] or node:field('parameter')[1]
    if params and text(params, source):find(word) then
      return true
    end
    for _, stmt in ipairs(node:type() == 'statement_block' and node:named_children() or {}) do
      local t = stmt:type()
      for _, decl in
        ipairs(
          (t == 'lexical_declaration' or t == 'variable_declaration') and stmt:named_children()
            or {}
        )
      do
        local bound = decl:field('name')[1]
        if bound and text(bound, source):find(word) then
          return true
        end
      end
    end
    node = node:parent()
  end
  return false
end

--- What `exports.name`, or the key `name` in `module.exports = { name: a }`, stands for: see `offers`.
local function offered(node, name, source)
  local own = offers(node, source)[name] -- the table first: every member asks
  if not own then
    return nil
  end
  local parent = node:parent()
  local ptype = parent:type()
  local object = ptype == 'member_expression'
    and not parent:field('object')[1]:equal(node)
    and parent:field('object')[1]
  if ptype == 'pair' then
    local assign = parent:parent():parent()
    object = assign and assign:type() == 'assignment_expression' and assign:field('left')[1]
    object = object and object:type() == 'member_expression' and object
  end
  local root = object and is_exports(object, source) and text(object, source):match('^%w+')
  return root and not is_shadowed(object, root, source) and own or nil
end

--- Where a `var` is bound: its function (next to the parameters) or the file, not its block.
local function var_scope(node)
  node = node:parent()
  while node and not FUNCTION[node:type()] do
    node = node:parent()
  end
  -- a static block or `declare module 'x'` is no scope itself: its body is
  local t = node and node:type()
  return node and ((t == 'class_static_block' or t == 'module') and node:field('body')[1] or node)
    or 'global'
end

--- Whether `require(...)` or `exports` is used: the text finds candidates, the tree tells a name
--- from a comment or a string.
local function is_commonjs(root, source)
  local src = text(root, source)
  local first_row, first_col = root:start()
  for _, pattern in ipairs({ '%f[%w_$]()require%s*%(', '%f[%w_$]()exports%s*[.=%[]' }) do
    local row, line = first_row, 1 - first_col -- row of the candidate and where that row starts
    local newline = src:find('\n', 1, true)
    for pos in src:gmatch(pattern) do
      while newline and newline < pos do
        row, line = row + 1, newline + 1
        newline = src:find('\n', line, true)
      end
      local node = root:descendant_for_range(row, pos - line, row, pos - line + 1)
      if node and node:type():find('identifier$') then
        return true
      end
    end
  end
  return false
end

--- Top-level names of a file without import/export are globals; in a module they are private.
local function is_module(node, source)
  local info = tree_info(node)
  if info.module == nil then
    info.module = false
    for child in info.root:iter_children() do
      local t = child:type()
      if t == 'import_statement' or t == 'export_statement' then
        info.module = true
        break
      end
    end
    info.module = info.module or is_commonjs(info.root, source)
  end
  return info.module
end

-- What may stand between a function and the statement or member that its comment is above.
local HOLDER = set(
  'parenthesized_expression as_expression satisfies_expression variable_declarator lexical_declaration variable_declaration'
    .. ' assignment_expression expression_statement pair public_field_definition field_definition export_statement'
)

--- Where the JSDoc comment above the function has the parameter at `node`: `@param {T} name`, `@param {T} [name.key=1]`.
---@param node TSNode
---@param source integer
---@return integer[][] row, column
local function documented(node, source)
  local out, name = {}, text(node, source)
  local fn = node:parent()
  while fn and not fn:field('parameters')[1] and not fn:field('parameter')[1] do
    if
      fn:type():find('_pattern$')
      and fn:type() ~= 'assignment_pattern'
      and fn:type() ~= 'rest_pattern'
    then
      return out -- `{ name }` is a key of a parameter
    end
    fn = fn:parent()
  end
  local comment = fn and fn:prev_named_sibling()
  while
    fn
    and fn:parent()
    and HOLDER[fn:parent():type()]
    and not (comment and (comment:type() == 'comment' or fn:type() == 'variable_declarator'))
  do
    fn = fn:parent()
    comment = fn:prev_named_sibling()
  end
  while
    comment
    and (
      comment:type() == 'decorator'
      or comment:type() == 'comment' and not text(comment, source):find('^/%*%*')
    )
  do
    comment = comment:prev_named_sibling()
  end
  local doc = comment and comment:type() == 'comment' and text(comment, source) or ''
  for at in doc:gmatch('@param%f[%s{]()') do
    at = doc:match('^[%s*]*()', at)
    at = doc:match('^%b{}[%s*]*()', at) or at
    at = doc:match('^%[%s*()', at) or at
    if doc:match('^[%w_$\128-\255]*', at) == name then
      local before = vim.split(doc:sub(1, at - 1), '\n', { plain = true })
      local row, col = comment:start()
      out[#out + 1] = { row + #before - 1, (#before == 1 and col or 0) + #before[#before] }
    end
  end
  return out
end

--- Where the types in the JSDoc comments of a file name its top-level `name`, and how often they may: also when that is
--- the name of a property, of whatever type.
---@param source string
---@param lang string
---@param name string
---@param member boolean
---@return integer[][] row, column
---@return integer
local function in_docs(source, lang, name, member)
  local out, count = {}, 0
  local word, plain = '%f[%w_$]' .. vim.pesc(name) .. '%f[^%w_$]', vim.pesc(name)
  local root ---@type TSNode?
  local function blank(str)
    return (' '):rep(#str)
  end
  -- ponytail: a `/**` in a string hides the comment behind it
  for start, doc in source:gmatch('()(/%*%*.-%*/)') do
    for tag, first, last in (doc:find(name, 1, true) and doc or ''):gmatch('@(%a+)[%s*]*()%b{}()') do
      local types = doc:sub(first, last - 1)
      if member then
        count = count
          + select(2, types:gsub('[^.]' .. word .. '%s*%??:', ''))
          + select(2, types:gsub('%[%s*["\']' .. plain .. '["\']%s*%]', ''))
          + (
            tag:find('^prop') and doc:find('^[^%S\n]*%[?' .. plain .. '%f[^%w_$]', last) and 1 or 0
          )
      end
      types = types:gsub('"[^"\n]*"', blank):gsub("'[^'\n]*'", blank)
      for at in (member and '' or types):gmatch('()' .. word) do
        if types:sub(at - 1, at - 1) ~= '.' and not types:find('^%s*%??:', at + #name) then
          local before = source:sub(1, start + first + at - 3)
          local row, col =
            select(2, before:gsub('\n', '')),
            (before:reverse():find('\n', 1, true) or #before + 1) - 1
          root = root or vim.treesitter.get_string_parser(source, lang):parse()[1]:root()
          local node = root:descendant_for_range(row, col, row, col + 1)
          if node and node:type() == 'comment' then
            out[#out + 1] = { row, col }
          end
        end
      end
    end
  end
  if source:find('@template[^\n]*' .. word) then
    return {}, count + #out -- (of which one it is)
  end
  return out, count
end

-- What strings, arrays, maps, promises, functions, dates and the elements of a page have.
local METHODS = set(
  'add addEventListener append appendChild apply at bind blur call catch charAt charCodeAt clear click cloneNode close closest'
    .. ' codePointAt concat contains delete disconnect dispatchEvent endsWith entries every exec fill filter finally find findIndex'
    .. ' findLast findLastIndex flat flatMap focus forEach get getAttribute getBoundingClientRect getTime has hasAttribute includes'
    .. ' indexOf insertBefore join keys lastIndexOf localeCompare map match matchAll matches next normalize observe padEnd padStart'
    .. ' pop postMessage prepend preventDefault push querySelector querySelectorAll reduce reduceRight remove removeAttribute'
    .. ' removeChild removeEventListener repeat replace replaceAll replaceChildren replaceWith reverse search set setAttribute shift'
    .. ' slice some sort splice split startsWith stopPropagation subarray substr substring test then toFixed toISOString toJSON'
    .. ' toLocaleString toLowerCase toReversed toSorted toString toUpperCase toggle trim trimEnd trimStart unobserve unshift valueOf values'
)
METHODS.length, METHODS.size = 'field', 'field'

---@type tsl.Pack
return {
  ecma = ecma,
  jsx = jsx,
  query = ecma .. jsx,
  imports = imports,
  builtin_methods = METHODS,
  documented = documented,
  in_docs = in_docs,
  packages = true, -- './m' is a file, 'react' is not
  group = 'ecma', -- .js, .ts and .tsx files import each other
  qualified = true, -- `import * as ns` / `require()`: `ns.name` is a top-level name of the module
  -- filled by the def hook, read by the ref hook
  facts = function(root, known)
    local info = tree_info(root)
    for _, kind in ipairs(known and { 'paths', 'spaces' } or {}) do
      for name in pairs(known[kind]) do
        info[kind][name] = true
      end
    end
    info.offers = known and (known.offers or {}) or info.offers -- (nobody asked: nothing is exported like that)
    return { paths = info.paths, spaces = info.spaces, offers = info.offers }
  end,
  ident = '^#?[%a_$\128-\255][%w_$\128-\255]*$',
  object_members = set(
    'constructor hasOwnProperty isPrototypeOf propertyIsEnumerable toLocaleString toString valueOf'
  ),
  member_scopes = { internal_module = 'both' }, -- TS `namespace NS { ... }`: `NS.name`

  -- the body of a namespace is the namespace scope itself
  scope = function(node)
    if node:type() == 'statement_block' and node:parent():type() == 'internal_module' then
      return false
    end
  end,

  keywords = 'await break case catch class const continue debugger default delete do else enum export extends false'
    .. ' finally for function if implements import in instanceof interface let new null package private protected'
    .. ' public return static super switch this throw true try typeof var void while with yield',

  def = function(node, kind, name, source)
    local parent = node:parent()
    local ptype = parent:type()
    if MEMBER[node:type()] then
      local own = offered(node, name, source)
      if own then -- `exports.b = a` is `export { a as b }`, and `exports.a = a` a use of `a`
        local value = own ~= name
          and (parent:field('value')[1] or parent:parent():field('right')[1])
        return value
          and not is_void(value, source)
          and { ns = 'module', scope = 'global', member = false }
      end
      local object = ptype == 'member_expression' and parent:field('object')[1]:type()
      if object == 'super' or object == 'identifier' and not adds_member(parent, name, source) then
        return false
      end
      -- `key: () => {}`, `field = function () {}`, `exports.name = function () {}`
      -- (an enum body is not asked: it can have thousands of children)
      local value = ptype ~= 'enum_body' and parent:field('value')[1]
        or ptype == 'member_expression' and parent:parent():field('right')[1]
      local rule = { member = true, kind = kind }
      if kind == 'function' or value and FUNCTION_VALUE[value:type()] then
        rule.kind = 'method'
      elseif kind == 'var' then
        rule.kind = 'field'
      end
      local enum = ptype == 'enum_assignment' and parent:parent() or ptype == 'enum_body' and parent
      local enum_name = enum and enum:parent():field('name')[1]
      local static = false
      if enum_name then -- `enum E { A, B = A }`: visible by bare name in the body, reached as `E.A`
        rule.lexical, rule.recv = true, text(enum_name, source)
      elseif BODY[parent:parent():type()] then
        rule.recv, static = owner(parent:parent(), source), is_static(node)
        rule.sets = tree_info(node).typed[parent:parent():id()]
      elseif ptype == 'nested_identifier' then -- `C` in `namespace A.B.C {}`
        rule.recv = last_name(parent:field('object')[1], source)
      elseif ptype == 'member_expression' then
        local this = parent:field('object')[1]:type() == 'this'
        rule.recv = this and this_owner(node, source) or prototype_owner(node, source) or nil
        static = this and is_static(node) or not rule.recv -- `A.name = value`
      end
      if static then
        rule.virtual = false
      end
      return rule
    elseif ptype == 'labeled_statement' then
      return { ns = 'label', private = true, member = false }
    elseif ptype == 'import_specifier' then
      -- `{ orig as alias }`: `orig` names the export of the other module, it binds nothing here
      return parent:field('alias')[1] and is_field(node, 'name') and { ns = 'module' } or nil
    elseif ptype == 'export_specifier' or ptype == 'namespace_export' then
      return { ns = 'module', scope = 'global' } -- `export { a as b }`: `b` is only visible outside
    elseif ptype == 'function_expression' or ptype == 'generator_function' or ptype == 'class' then
      return { scope = 'local' } -- the name of a function/class expression is only visible inside
    elseif ptype == 'infer_type' then
      -- `T extends (a: infer A) => infer R ? R : 0`: bound by the conditional type
      local n = parent
      while n and n:type() ~= 'conditional_type' do
        n = n:parent()
      end
      return { scope = n }
    end

    while ptype == 'nested_identifier' or ptype == 'member_expression' do -- `A` in `namespace A.B.C {}`
      parent = parent:parent()
      ptype = parent:type()
    end
    local decl = parent
    while PATTERN[decl:type()] do
      decl = decl:parent()
    end
    local dtype = decl:type()
    if PARAM[dtype] then
      if dtype == 'required_parameter' or dtype == 'optional_parameter' then
        if decl:parent():type() == 'tuple_type' then
          return { ns = 'label', kind = 'label', private = true } -- `[first: string, n?: number]`
        end
        if ptype == dtype and not is_field(node, 'pattern') then
          return false -- stock typescript query: the default value in `(a = b)`
        end
        for child in decl:iter_children() do
          if MODIFIER[child:type()] then
            -- `constructor(private x: T)`
            return { member = true, lexical = true, kind = 'field', recv = this_owner(node, source) }
          end
        end
      end
      return { kind = 'parameter' }
    end

    local stmt, var = decl, false
    if dtype == 'variable_declarator' then
      kind = is_require(decl:field('value')[1], source) and 'import' or kind
      stmt = decl:parent()
      var = stmt:type() == 'variable_declaration'
    elseif dtype == 'for_in_statement' then
      local keyword = decl:field('kind')[1]
      if not keyword then
        return false -- `for ([a, b] of list)` assigns
      end
      var = keyword:type() == 'var'
    elseif ptype ~= dtype then
      return false -- destructuring assignment: `[a, b] = [b, a]`
    end

    local scope = var and var_scope(node) or nil
    local outer = stmt:parent() or stmt -- broken code: a name directly under the root
    local ambient = outer:type() == 'ambient_declaration' -- `declare function f(): void`
    while
      outer:type():find('^ambient_')
      or outer:type():find('^await_')
      or outer:type() == 'expression_statement'
    do
      outer = outer:parent() or stmt
    end
    local top = scope == 'global' or outer:type() == 'program'
    -- `namespace A.B { export const q }`: the default owner would be `A`
    local block = outer:type() == 'export_statement' and outer:parent() or outer
    if SPACE[dtype] and block:type() ~= 'program' then
      tree_info(node).spaces[name] = true -- for the ref hook, which runs after all definitions
    end
    local space = block:parent()
    local path = space
      and space:type() == 'internal_module'
      and space:field('name')[1]:field('property')[1]
    return {
      kind = kind,
      scope = scope,
      recv = path and text(path, source) or nil,
      decl = ambient or dtype == 'function_signature' or nil,
      private = top and is_module(node, source),
      module = outer:type() == 'export_statement' or nil,
    }
  end,

  ref = function(node, name, source)
    local ntype = node:type()
    local parent = node:parent()
    local ptype = parent:type()
    if ntype == 'private_property_identifier' then
      return { member = true }
    elseif ntype == 'statement_identifier' then
      return { ns = 'label' }
    elseif
      ptype == 'jsx_namespace_name' or (ptype:find('^jsx_.*_element$') and name:find('^%l'))
    then
      return false -- `<svg:rect xlink:href>`, `<form>`: an intrinsic element names no variable
    elseif ptype == 'jsx_attribute' then
      local tag = parent:parent():field('name')[1]
      -- `<button disabled>`: nor is its attribute a prop of the project
      return not (tag and tag:type() ~= 'member_expression' and text(tag, source):find('^%l'))
        and nil
    elseif ntype == 'type_identifier' then
      local module = ptype == 'nested_type_identifier'
        and is_field(node, 'name')
        and parent:field('module')[1]
      return module and { member = true, recv = last_name(module, source) } or nil
    elseif ptype == 'export_specifier' and parent:parent():parent():field('source')[1] then
      return { ns = 'module' } -- `export { a } from './m'` does not use the local `a`
    elseif ptype == 'export_specifier' or ptype == 'export_statement' then
      return { export = true } -- `export { a }`, `export default a`, `export = a`
    end
    local path = parent -- of `a` in `a.b.c`
    while path:type() == 'member_expression' and ntype == 'identifier' do
      path = path:parent()
    end
    if ntype == 'identifier' and path:type():find('^nested_') then
      -- `(checks: checks.Check[])`: a namespace, never the parameter or variable of that name
      -- ponytail: when the file also nests a namespace of that name in another one, a value of
      -- that name around the use still wins; needs a RefRule filter by kind.
      return not tree_info(node).spaces[name] and { scope = 'global' } or nil
    end
    local quoted = ntype == 'string_fragment' -- `a['k']`
    local own = ntype == 'property_identifier' and offered(node, name, source)
    if own then
      return {
        member = false,
        scope = 'global',
        export = own == name,
        ns = own ~= name and 'module' or nil,
      }
    elseif ptype == 'string' and parent:parent():type() == 'literal_type' then
      local key, recv = key_type(parent:parent(), source)
      return key and { member = true, recv = recv, loose = true }
    elseif
      ptype == 'member_expression'
      and name == 'exports'
      and is_exports(parent, source)
      and not is_shadowed(parent, 'module', source)
    then
      return false -- (ponytail: also with a `var module` at the top of the file)
    elseif ntype == 'property_identifier' or quoted then
      parent = quoted and parent:parent() or parent
      local class = not quoted and prototype_owner(node, source) -- `P.prototype.run.call(x)`
        or ptype == 'nested_identifier' and last_name(parent:field('object')[1], source) -- `A.B.C.T`
      local object = not class
        and (quoted or ptype == 'member_expression')
        and parent:field('object')[1]
      if object and object:type() == 'member_expression' then
        -- `a.b.k`: a literal of this file is known by its whole path, not by any `b`
        local paths = tree_info(node).paths
        local path = next(paths) and path_of(object, source)
        class = path and paths[path] and path
      elseif object and object:type() == 'super' then
        class = super_class(object, source)
      end
      local from = ptype == 'pair_pattern' and parent:parent():parent() -- `const { k: b } = a`
      from = from and from:type() == 'variable_declarator' and from:field('value')[1]
      class = class or from and from:type() == 'identifier' and text(from, source)
      return (class or quoted) and { member = true, recv = class or nil, loose = quoted } or nil
    end
    -- `module.exports = a`, `module.exports = { a }`, `export default { a }`
    local assign = ptype == 'object' and parent:parent() or parent
    if assign:type() == 'export_statement' then
      return { export = true }
    end
    local left = assign:type() == 'assignment_expression' and assign:field('left')[1]
    if left and not left:equal(node) and text(left, source) == 'module.exports' then
      return { export = true }
    end
    -- `exports.b = a`, `module.exports = { b: a }`
    local to = ptype == 'pair' and parent:field('key')[1] or left and left:field('property')[1]
    if
      to
      and to:type() == 'property_identifier'
      and offered(to, text(to, source), source) == name
    then
      return { export = true }
    end
    if ntype == 'shorthand_property_identifier' then
      return { key = owner(parent, source), sets = tree_info(node).typed[parent:id()] } -- `const api = { get }` also defines the member `get` of `api`
    end
  end,
}
