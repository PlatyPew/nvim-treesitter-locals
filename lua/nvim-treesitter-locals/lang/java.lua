local langs = require('nvim-treesitter-locals.lang')
local is_field = langs.is_field

--- What the core cannot tell about a declared name: the type whose body it sits in (bodies are
--- the scopes, the name is on the declaration around them), and the declaration itself where the
--- core would take too much for it: after the constants of an enum (`enum_body_declarations` is
--- no container) and for a record component.
---@param node TSNode
---@param source integer|string
---@return tsl.DefRule
local function context(node, source)
  local rule = {}
  local parent = node:parent()
  while parent and parent:type() ~= 'block' do
    local ptype, up = parent:type(), parent:parent()
    local component = ptype == 'formal_parameters' and up:type() == 'record_declaration'
    if component or ptype:find('body$') then
      local owner = up:field('name')[1]
      rule.recv = owner and vim.treesitter.get_node_text(owner, source) or nil
      if up:type() == 'object_creation_expression' then -- a class without a name
        rule.recv = ('@%d:%d'):format(parent:start())
      end
      rule.range = component and node or rule.range
      rule.virtual = component or nil
      break
    elseif ptype == 'enum_body_declarations' then
      rule.range = rule.range or node
    end
    node, parent = parent, up
  end
  return rule
end

-- The variables and fields of the tree under analysis: scope id -> name -> the first one, { from, type, first, last }.
-- The core judges every scope first, then every definition, then the references.
local declared, tree = {}, nil ---@type table<string, table<string, table>>, TSTree?
local params, vars = {}, {} ---@type table<string, true>, table<string, table[]> names of type parameters; what is in `declared`, by name

--- Remember what a variable or field was declared as: the type is written right before its name,
--- or before the first declarator. No type is known for `x -> ...`, and that of `var x = new A()` is A.
---@param node TSNode its name
---@param kind string
---@param name string
---@param outer boolean bound around the innermost scope
---@param source integer|string
local function declare(node, kind, name, outer, source)
  local scope = node:parent()
  local holder = scope:type() == 'variable_declarator' and scope:parent()
  local dtype = holder and holder:field('type')[1] or node:prev_named_sibling()
  local text = dtype
      and dtype:type() ~= 'identifier'
      and vim.treesitter.get_node_text(dtype, source)
    or 'var'
  local value = text == 'var' and scope:field('value')[1]
  if value and value:type() == 'object_creation_expression' then
    text = vim.treesitter.get_node_text(value:field('type')[1], source)
  end
  if holder and holder:type() == 'spread_parameter' or scope:field('dimensions')[1] then
    text = '[]' -- `A... x`, `A x[]`
  end
  while scope and (outer or not declared[scope:id()]) do
    outer = outer and not declared[scope:id()]
    scope = scope:parent()
  end
  local names = scope and declared[scope:id()]
  if names then
    local _, _, first, _, _, last = scope:range(true)
    local var = {
      from = kind == 'field' and 0 or select(3, node:start()), -- a local is declared before its use
      type = text,
      first = first,
      last = last,
    }
    names[name], vars[name] = names[name] or var, vars[name] or {}
    table.insert(vars[name], var)
  end
end

--- Type of the variable or field `name` seen from `node`: 'var' when it is not written down, nil
--- when there is no such variable.
---@param node TSNode
---@param name string
---@return string?
local function declared_type(node, name)
  -- ponytail: looks through all of that name in the file, instead of up the tree: asking nodes for parents is slow
  local pos, best = select(3, node:start()), nil
  for _, var in ipairs(vars[name] or {}) do
    if
      var.from <= pos
      and var.first <= pos
      and pos < var.last
      and (not best or var.first > best.first or var.first == best.first and var.last <= best.last)
    then
      best = var -- in the innermost scope, the last one
    end
  end
  return best and best.type
end

--- The class of the value of `node`, when the code names it: the type of a variable, of `this.field`, of a cast
--- of a new object or of `A.class`.
-- ponytail: not what a method returns, nor the bound of a type parameter
---@param node TSNode?
---@param source integer|string
---@return string?
local function class_of(node, source)
  while node and node:type() == 'parenthesized_expression' do
    node = node:named_child(0)
  end
  local ntype, class = node and node:type(), nil
  if ntype == 'identifier' then
    class = declared_type(node, vim.treesitter.get_node_text(node, source))
  elseif ntype == 'field_access' and node:field('object')[1]:type() == 'this' then
    local body = node:parent()
    while body and not body:type():find('^%l+_body$') do
      body = body:parent()
    end
    local fields = body
      and (declared[body:id()] or {})[vim.treesitter.get_node_text(node:field('field')[1], source)]
    class = fields and fields.type
  elseif ntype == 'cast_expression' or ntype == 'object_creation_expression' then
    class = vim.treesitter.get_node_text(node:field('type')[1], source)
  elseif ntype == 'class_literal' then
    class = 'Class'
  end
  class = class and class:gsub('%s*%b<>', '')
  if class and class:find('%]$') then
    return '[]' -- nothing of the project
  end
  return class and class ~= 'var' and not params[class] and class:match('^[%a_$][%w_$.]*$') or nil
end

local open = {} ---@type table<string, table<string, true>> names of the members that are not private, by body

---@param decl TSNode
---@param word string a modifier
---@return boolean
local function says(decl, word)
  local modifiers = decl:child(0)
  return modifiers ~= nil and modifiers:type() == 'modifiers' and langs.has(modifiers, word)
end

--- Whether a member is private, and so is everything else of its name in the type, as the core links all overloads.
--- Fields are apart from methods, see METHOD.
---@param node TSNode its name
---@param name string
---@param source integer|string
---@return boolean
local function is_private(node, name, source)
  local decl = node:parent()
  decl = decl:type() == 'variable_declarator' and decl:parent() or decl
  if not says(decl, 'private') then
    return false
  end
  local body = decl:parent()
  local names = open[body:id()]
  if not names then
    names = {}
    for member in body:iter_children() do
      if not says(member, 'private') then
        local fields = member:field('declarator')
        for _, declarator in ipairs(#fields > 0 and fields or { member }) do
          local id = declarator:field('name')[1]
          if id then
            names[(#fields > 0 and '.' or '') .. vim.treesitter.get_node_text(id, source)] = true
          end
        end
      end
    end
    open[body:id()] = names
  end
  return not names[(decl:type() == 'field_declaration' and '.' or '') .. name]
end

local METHOD = 'method' -- the namespace of methods: `size` is never `size()`, but for a record (see `link` in symbols.lua)

-- types whose `case` labels are constants looked up like any other name
local CONSTANT_TYPES =
  langs.set('byte char short int long Byte Character Short Integer Long String')

--- A bare `case NAME:` label: a constant of the enum that is switched over, or an ordinary name.
--- With a selector of unknown type it is taken for an enum constant, unless a variable or field
--- of a constant type has that name.
---@param node TSNode
---@param name string
---@param source integer|string
---@return tsl.RefRule?
local function label_rule(node, name, source)
  local switch = node:parent()
  while switch and switch:type() ~= 'switch_expression' do
    switch = switch:parent()
  end
  local condition = switch and switch:field('condition')[1]
  local selector = condition and condition:named_child(0)
  local stype = selector and declared_type(selector, vim.treesitter.get_node_text(selector, source))
    or 'var'
  if CONSTANT_TYPES[stype ~= 'var' and stype or declared_type(node, name)] then
    return nil
  end
  -- `a.b.E` is listed under its full name, see `imports`; of `Outer.E` the last name counts
  return {
    member = true,
    recv = stype ~= 'var'
        and (stype:match('^[%l_][%w_$.]*%.%u[%w_$]*$') or stype:match('[%w_$]+$'))
      or nil,
  }
end

--- Text of a type written with its package (`a.b.C`), nil for any other node. Only the naming
--- convention tells it from a nested type or a field: in an expression, where `x.MAX` is usual,
--- the last name needs a lowercase letter too.
---@param node TSNode?
---@param source integer|string
---@return string?
local function type_path(node, source)
  local ntype = node and node:type()
  if
    ntype ~= 'field_access'
    and ntype ~= 'scoped_type_identifier'
    and ntype ~= 'scoped_identifier'
  then
    return nil
  end
  local path = vim.treesitter.get_node_text(node, source)
  if
    not path:find('^[%l_][%w_$.]*%.%u[%w_$]*$')
    or path:find('^this%.')
    or path:find('^super%.')
  then
    return nil
  elseif
    ntype == 'field_access'
    and (not path:find('%l[%w_$]*$') or declared_type(node, path:match('^[^.]+')))
  then
    return nil -- `config.Limits` of a variable `config`
  end
  return path
end

--- What the member name `node` behind `super` belongs to: the base class of the type around it, for
--- `X.super` that of the type X around it or else the interface X.
---@param node TSNode
---@param source integer|string
---@return string? nil when there is no `super` in front of it
local function super_type(node, source)
  local dot = node:prev_sibling()
  local object, outer = dot and dot:prev_sibling(), nil
  if not object then
    return nil
  elseif object:type() == 'super' then
    dot = object:prev_sibling()
    outer = dot and dot:type() == '.' and dot:prev_sibling() or nil
  elseif
    object:type() == 'scoped_type_identifier'
    and vim.treesitter.get_node_text(object, source):find('%.super$')
  then
    outer = object:child(0) -- `X.super::name`
  else
    return nil
  end
  outer = outer and vim.treesitter.get_node_text(outer, source)
  local body = node:parent()
  while body do
    local btype, decl = body:type(), body:parent()
    if btype == 'enum_body' or btype == 'class_body' then
      local name = decl:field('name')[1]
      if not outer or name and vim.treesitter.get_node_text(name, source) == outer then
        if decl:type() == 'enum_constant' then -- a constant with a body extends its enum
          name = decl:parent():parent():field('name')[1]
          return name and vim.treesitter.get_node_text(name, source)
        end
        local base = decl:type() == 'object_creation_expression' and decl:field('type')[1] -- `new A() { ... }`
          or decl:field('superclass')[1] and decl:field('superclass')[1]:named_child(0)
        return base and vim.treesitter.get_node_text(base, source):gsub('%s*<.*', '') or 'Object'
      end
    end
    body = decl
  end
  return outer
end

--- What the member name `node` behind `object` belongs to.
---@param node TSNode
---@param object TSNode?
---@param source integer|string
---@return string?
local function owner_of(node, object, source)
  return super_type(node, source) or type_path(object, source) or class_of(object, source)
end

local CLASSES = langs.set('class_declaration enum_declaration record_declaration') -- what has constructors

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
    ; `case Shape.Circle(double r)`: the parser takes it for a call and stumbles over the types
    ((argument_list (ERROR) . (identifier) @local.definition.var)
      (#has-ancestor? @local.definition.var switch_label))
    (labeled_statement . (identifier) @local.definition.label)
  ]],
  -- `import a.b.C;` and `import static a.b.C.m;` bind the last name; `import a.b.*;` and the
  -- file's own package make every name of those files visible. A type inside a path (`a.b.C` of
  -- `import a.b.C.D;`) and a type written with its package anywhere else are listed under their
  -- full name, the receiver `ref` gives to that segment; see `type_path`.
  imports = [[
    (import_declaration (scoped_identifier name: (identifier) @import.name) @import.path . ";")
    (import_declaration [(identifier) (scoped_identifier)] @import.path (asterisk))
    ((import_declaration [(identifier) (scoped_identifier)] @import.path @import.name (asterisk))
      (#lua-match? @import.path "%f[%w_$]%u[^.]*$"))
    ((scoped_identifier scope: (_) @import.path @import.name)
      (#has-ancestor? @import.path import_declaration)
      (#lua-match? @import.path "%f[%w_$]%u[^.]*$"))
    ([(scoped_type_identifier) @import.path @import.name
      (_ name: (scoped_identifier) @import.path @import.name)]
      (#lua-match? @import.path "^[%l_][%w_$.]*%.%u[%w_$]*$"))
    ((field_access) @import.path @import.name
      (#lua-match? @import.path "^[%l_][%w_$.]*%.%u[%w_$]*$")
      (#lua-match? @import.path "%l[%w_$]*$"))
    (package_declaration [(identifier) (scoped_identifier)] @import.path)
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
  -- `pkg.Type`, an imported nested type or static member (an extern here, a member where it is
  -- defined), and inherited members used bare (externs) all meet the definition by name
  qualified = true,
  empty_bases = langs.set('Object Serializable Cloneable RandomAccess'),
  known_bases = {
    AutoCloseable = langs.set('close'),
    Callable = langs.set('call'),
    Closeable = langs.set('close'),
    Comparable = langs.set('compareTo'),
    Flushable = langs.set('flush'),
    Iterable = langs.set('forEach iterator spliterator'),
    Iterator = langs.set('forEachRemaining hasNext next remove'),
    Runnable = langs.set('run'),
  },
  -- of strings, classes, collections, streams and the like
  builtin_methods = langs.set(
    'accept add addAll addFirst addLast allMatch andThen anyMatch append apply applyAsInt ascendingIterator'
      .. ' asList asSubclass call cast ceilingEntry ceilingKey charAt chars clear clone close codePointAt collect compare compareTo'
      .. ' compareToIgnoreCase computeIfAbsent computeIfPresent concat contains containsAll containsKey containsValue count'
      .. ' delete deleteCharAt descendingIterator descendingMap distinct element endsWith entrySet equals equalsIgnoreCase'
      .. ' filter findAny findFirst firstEntry firstKey flatMap floorEntry floorKey flush forEach format get'
      .. ' getAnnotation getBytes getCause getClass getComponentType getDeclaredField getDeclaredFields getDeclaredMethod getDeclaredMethods'
      .. ' getFirst getInterfaces getKey getLast getMessage getMethod getMethods getModifiers getName getOrDefault getPackage'
      .. ' getSimpleName getStackTrace getSuperclass getValue hasMoreElements hasNext hashCode headMap headSet ifPresent'
      .. ' indexOf insert intValue isArray isAssignableFrom isBlank isEmpty isEnum isInstance isInterface isPresent isPrimitive'
      .. ' iterator join keySet lastEntry lastIndexOf lastKey length limit lines listIterator longValue doubleValue map mapToInt mapToObj'
      .. ' matches max merge min newInstance next nextElement noneMatch notify notifyAll offer orElse orElseGet orElseThrow'
      .. ' parallelStream peek poll pollFirst pollLast pop previous printStackTrace push put putAll putIfAbsent read readLine reduce'
      .. ' remove removeAll removeFirst removeIf removeLast repeat replace replaceAll replaceFirst retainAll reverse run set'
      .. ' setAccessible setLength setValue size skip sort sorted split startsWith stream strip subList subMap subSequence'
      .. ' substring tailMap tailSet test toArray toCharArray toList toLowerCase toString toUpperCase trim values wait write'
  ),
  object_members = langs.set(
    'clone equals finalize getClass hashCode notify notifyAll toString wait'
  ),
  ident = '^[%a_$\128-\255][%w_$\128-\255]*$',
  keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum'
    .. ' extends false final finally float for goto if implements import instanceof int interface long native new'
    .. ' null package private protected public return short static strictfp super switch synchronized this throw'
    .. ' throws transient true try void volatile while',

  construct = function(node)
    local call = node:parent()
    local name, class = node, nil
    if
      call
      and call:type() == 'explicit_constructor_invocation'
      and is_field(node, 'constructor')
    then
      class = call:parent()
      while class and not CLASSES[class:type()] do
        class = class:parent()
      end
      name = class and class:field(node:type() == 'super' and 'superclass' or 'name')[1]
      name = name and name:type() == 'superclass' and name:named_child(0) or name
      while name and name:named_child_count() > 0 do -- `a.B<T>`
        name = name:named_child(name:type() == 'generic_type' and 0 or name:named_child_count() - 1)
      end
    else
      while
        call
        and (
          call:type() == 'generic_type'
          or call:type() == 'scoped_type_identifier' and not node:next_sibling()
        )
      do
        node, call = call, call:parent()
      end
      if
        name:type() ~= 'type_identifier'
        or not call
        or call:type() ~= 'object_creation_expression'
        or not is_field(node, 'type')
      then
        return nil
      end
    end
    return name, call:field('arguments')[1]
  end,

  scope = function(node)
    if node:tree() ~= tree then
      declared, params, vars, open, tree = {}, {}, {}, {}, node:tree()
    end
    declared[node:id()] = {}
  end,

  def = function(node, kind, name, source)
    local parent = node:parent()
    local ptype = parent:type()
    local rule = context(node, source)
    rule.private = kind ~= 'var' and kind ~= 'parameter' and is_private(node, name, source)
    if kind == 'namespace' then
      return false -- `package foo;` defines nothing in this file
    elseif kind == 'import' then
      -- only the last segment of `import a.b.C;` names something, and nothing does in `import a.b.*;`
      if
        parent:parent():type() ~= 'import_declaration'
        or not is_field(node, 'name')
        or parent:next_named_sibling()
      then
        return false
      end
    elseif ptype == 'inferred_parameters' and parent:parent():type() ~= 'lambda_expression' then
      return false -- arguments of a `super(...)` after other statements, which the parser rejects
    elseif ptype == 'method_declaration' then
      rule.decl = parent:field('body')[1] == nil
      rule.ns = METHOD
      if says(parent, 'static') then
        rule.virtual = false
      end
    elseif ptype == 'annotation_type_element_declaration' then
      rule.ns = METHOD
    elseif ptype == 'enum_constant' then
      rule.scope = 'local' -- spares the core a look through all constants for the name of the enum
    elseif ptype == 'type_parameter' then
      rule.member = false -- `record Box<V>(V value)`: the record's scope holds members
      params[name] = true
    elseif ptype == 'labeled_statement' then
      rule.ns = 'label'
    elseif ptype == 'instanceof_expression' then
      -- `if (!(o instanceof T t)) return;` binds `t` after the `if`
      local negated = false
      parent = parent:parent()
      while parent:type():find('_expression$') do
        negated = negated or parent:type() == 'unary_expression'
        parent = parent:parent()
      end
      if negated and parent:type() == 'if_statement' then
        rule.scope = 'parent'
      end
    end
    if kind == 'var' or kind == 'parameter' or kind == 'field' then
      declare(node, kind, name, rule.scope == 'parent', source)
    end
    return rule
  end,

  ref = function(node, name, source)
    local parent = node:parent()
    local ptype = parent:type()
    if ptype == 'package_declaration' or (name == 'var' and node:type() == 'type_identifier') then
      return false -- `var x = 1;` names no type
    elseif ptype == 'field_access' then
      if is_field(node, 'field') then
        return {
          member = true,
          recv = type_path(parent, source) or owner_of(node, parent:field('object')[1], source),
        }
      end
    elseif ptype == 'constructor_declaration' or ptype == 'compact_constructor_declaration' then
      return { range = parent }
    elseif ptype == 'method_invocation' then
      -- methods have their own namespace: `int size = size();`
      if is_field(node, 'name') then
        return {
          member = true,
          ns = METHOD,
          recv = owner_of(node, parent:field('object')[1], source),
        }
      end
    elseif ptype == 'method_reference' then
      return node:prev_sibling()
          and { member = true, ns = METHOD, recv = owner_of(node, parent:child(0), source) }
        or nil -- `this::name`
    elseif ptype == 'element_value_pair' then
      return is_field(node, 'key') and { member = true, ns = METHOD } or nil -- `@A(key = 1)`
    elseif ptype == 'switch_label' then
      return label_rule(node, name, source)
    elseif ptype == 'break_statement' or ptype == 'continue_statement' then
      return { ns = 'label' }
    elseif
      ptype == 'scoped_identifier'
      or ptype == 'scoped_type_identifier'
      or ptype == 'import_declaration'
    then
      local top = parent
      while top:parent():type() == ptype do
        top = top:parent()
      end
      local owner = ptype == 'import_declaration' and parent or top:parent()
      if owner:type() == 'import_declaration' and name:find('^%u') then
        -- `C` in `import a.b.C.D;` and `import static a.b.C.*;`: see `imports`
        local path = is_field(node, 'name') and parent or node
        return { member = true, recv = vim.treesitter.get_node_text(path, source) }
      elseif ptype ~= 'scoped_type_identifier' and not owner:type():find('annotation$') then
        return false -- `package a.b;`
      elseif name:find('^[%l_]') and vim.treesitter.get_node_text(top, source):find('%.%u') then
        return false -- a package segment of `a.b.C`
      end
      return node:prev_sibling() and { member = true, recv = type_path(parent, source) } or nil -- `Outer.Inner`
    end
  end,
}
