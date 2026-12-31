local langs = require('nvim-treesitter-locals.lang')
local is_field = langs.is_field

-- Literal types whose `key: value` keys are expressions, not field names.
local EXPR_KEYS =
  { map_type = true, slice_type = true, array_type = true, implicit_length_array_type = true }

local WRAPPERS = {
  pointer_type = true,
  generic_type = true,
  parenthesized_type = true,
  type_constraint = true, -- a literal of a type parameter: `S ~[]int`
  negated_type = true,
  interface_type = true, -- a constraint: `interface{ ~[]int }`
  type_elem = true,
}

--- The `n`th ancestor. Unfinished code is one big ERROR node: any ancestor may be missing there.
local function up(node, n)
  for _ = 1, n do
    node = node and node:parent()
  end
  return node
end

--- Whether a type_spec or type_alias is declared inside a function, not at the top of the file.
local function is_local(spec)
  return up(spec, 3) ~= nil -- type_declaration, source_file (or ERROR), nothing
end

local types = {} -- what declared() and embedded() found in the tree analyzed last

--- The type_spec, type_alias or type_parameter_declaration of this file that `name` means at `node`.
local function declared(node, name, source)
  local tree = node:tree()
  if types.tree ~= tree then
    types = { tree = tree, by_name = {}, embeds = {} }
    local query = vim.treesitter.query.parse(
      'go',
      '[(type_spec) (type_alias) (type_parameter_declaration)] @type'
    )
    for _, decl in query:iter_captures(tree:root(), source) do
      -- visible everywhere, or from its name to the end of the block, function or type around it;
      -- a type parameter in its whole list: `[S ~[]E, E any]`
      local nested = is_local(decl)
      local from = decl:type() == 'type_parameter_declaration' and up(decl, 1) or decl
      local entry = {
        node = decl,
        s = nested and select(3, from:start()) or 0,
        e = nested and select(3, up(decl, 2):end_()) or math.huge,
      }
      for _, name_node in ipairs(decl:field('name')) do
        local text = vim.treesitter.get_node_text(name_node, source)
        types.by_name[text] = types.by_name[text] or {}
        table.insert(types.by_name[text], entry)
      end
    end
    for _, list in pairs(types.by_name) do
      table.sort(list, function(a, b)
        return a.s < b.s -- top-level ones first, wherever they stand
      end)
    end
  end
  local pos, list = select(3, node:start()), types.by_name[name] or {}
  -- the last one that starts before `node` and still holds there: thousands of functions may have a `T`
  local lo, hi = 1, #list
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if list[mid].s <= pos then
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  for i = hi, 1, -1 do
    if pos < list[i].e then
      return list[i].node
    end
  end
end

local BLOCKS = langs.set('block statement_list')

--- The type_spec or type_alias that `name` means at `node` when it is declared in the function around it. Looks at
--- little of the tree, unlike declared().
-- ponytail: `type List []Conf` at the top of the file stays a name, and `List{{` is not known to hold a Conf
local function declared_here(node, name, source)
  local pos, block = select(3, node:start()), node:parent()
  while block do
    for _, decl in ipairs(BLOCKS[block:type()] and block:named_children() or {}) do
      for _, spec in ipairs(decl:type() == 'type_declaration' and decl:named_children() or {}) do
        local named = spec:field('name')[1]
        if
          named
          and select(3, spec:start()) < pos
          and vim.treesitter.get_node_text(named, source) == name
        then
          return spec
        end
      end
    end
    block = block:parent()
  end
end

--- The type a type node stands for, without pointer and type arguments and through the names
--- declared in this file. A name from another file stays a type_identifier.
---@param find? function in place of declared()
local function resolve(node, source, find)
  for _ = 1, 10 do -- `type A B; type B A` never ends
    local ntype = node and node:type()
    if WRAPPERS[ntype] then
      node = node:named_child(0)
    elseif ntype == 'type_identifier' then
      local decl = (find or declared)(node, vim.treesitter.get_node_text(node, source), source)
      if not decl then
        return node
      end
      node = decl:field('type')[1]
    else
      return node
    end
  end
end

--- Type node of a `{...}` literal; for an elided one (`[]T{{...}}`) the element type of the outer
--- literal. nil when unknown.
local function literal_type(value, source, find)
  local parent = up(value, 1)
  local ptype = parent and parent:type()
  if ptype == 'composite_literal' then
    return resolve(parent:field('type')[1], source, find)
  elseif ptype ~= 'literal_element' then
    return
  end
  local holder = up(parent, 1) -- a keyed_element or literal_value
  local keyed = holder and holder:type() == 'keyed_element'
  local outer = literal_type(keyed and up(holder, 1) or holder, source, find)
  if not outer then
    return
  end
  local field = outer:type() ~= 'map_type' and 'element'
    or keyed and is_field(parent, 'key') and 'key'
    or 'value'
  return resolve(outer:field(field)[1], source, find)
end

--- Owner of the members of a struct or interface type: its name, or something unique when it has
--- none or the name is local to a function. nil when `node` is no such type (unfinished code).
local function owner(node, source)
  local ntype = node and node:type()
  if ntype ~= 'struct_type' and ntype ~= 'interface_type' then
    return
  end
  local parent = up(node, 1)
  local ptype = parent and parent:type()
  if (ptype == 'type_spec' or ptype == 'type_alias') and not is_local(parent) then
    local name = parent:field('name')[1]
    return name and vim.treesitter.get_node_text(name, source)
  end
  return ntype .. ':' .. select(3, node:start())
end

--- Rule for the key `name` of a struct literal when the struct embeds a type of that name.
local function embedded(struct, name, source)
  local decl = declared(struct, name, source) -- first: it makes `types` belong to this tree
  local embeds = types.embeds[struct:id()]
  if not embeds then
    embeds = {}
    types.embeds[struct:id()] = embeds
    local list = struct:named_child(0)
    for _, field in ipairs(list and list:named_children() or {}) do
      local base = field:type() == 'field_declaration'
        and not field:field('name')[1]
        and field:field('type')[1]
      if base and base:type() == 'generic_type' then
        base = base:field('type')[1]
      end
      if base then
        local pkg = base:field('package')[1]
        local last = base:field('name')[1] or base
        embeds[vim.treesitter.get_node_text(last, source)] =
          { pkg = pkg and vim.treesitter.get_node_text(pkg, source) }
      end
    end
  end
  local embed = embeds[name]
  if embed and embed.pkg then
    return { member = true, recv = embed.pkg } -- the same as `pkg.Type`
  elseif embed then
    -- the type, never a variable of that name: `T{inner: inner}`
    return { scope = not (decl and is_local(decl)) and 'global' or nil }
  end
end

--- Owner of the struct or interface that embeds the type named by `node`: `T` for the `P` in
--- `type T struct{ P }`. `decl`: it is an interface.
---@return string? owner, boolean? decl
local function embedder(node, source)
  local field = node:parent()
  while field and (field:type() == 'qualified_type' or field:type() == 'generic_type') do
    field = field:parent()
  end
  if field and field:type() == 'field_declaration' and not field:field('name')[1] then
    return owner(up(field, 2), source)
  elseif field and field:type() == 'type_elem' and field:named_child_count() == 1 then
    return owner(field:parent(), source), true
  end
end

local FUNCS = { function_declaration = true, method_declaration = true, func_literal = true }

---@type tsl.Pack
return {
  query = [[
    [(type_spec) (type_alias) (function_type) (method_elem) (type_switch_statement) (select_statement)
     (expression_case) (default_case) (type_case) (communication_case)] @local.scope

    (field_declaration name: (field_identifier) @local.definition.field)
    (method_elem name: (field_identifier) @local.definition.method)
    (type_alias name: (type_identifier) @local.definition.type)
    (type_parameter_declaration name: (identifier) @local.definition.parameter)
    (method_declaration receiver: (parameter_list (parameter_declaration type: [
      (generic_type type_arguments: (type_arguments (type_elem (type_identifier) @local.definition.parameter)))
      (pointer_type (generic_type type_arguments: (type_arguments (type_elem (type_identifier) @local.definition.parameter))))
    ])))
    (type_switch_statement alias: (expression_list (identifier) @local.definition.var))
    (receive_statement left: (expression_list (identifier) @local.definition.var))
    (import_spec name: (package_identifier) @local.definition.import)
    (labeled_statement label: (label_name) @local.definition.label)
    (label_name) @local.reference
  ]],
  -- A package is a directory. An unaliased import is bound to the last part of its path
  -- that is not a major version (`lib/v2`, `gopkg.in/yaml.v3`).
  -- Blank imports bind nothing (`_` is no name); a dot import has no name: the whole package is imported.
  imports = [[
    (import_spec name: [(package_identifier) (blank_identifier)] @import.alias
      path: (interpreted_string_literal (interpreted_string_literal_content) @import.path))
    (import_spec name: (dot) path: (interpreted_string_literal (interpreted_string_literal_content) @import.path))
    ((import_spec !name path: (interpreted_string_literal (interpreted_string_literal_content) @import.path @import.name))
      (#gsub! @import.name "[/.]v%d+$" "") (#gsub! @import.name "^.*/" ""))
  ]],
  -- parameter_list: a parameter is visible after its own list, so the package in `func f(url string,
  -- v url.Values)` is not the parameter, and `g := func(x int) { x }` does not wait for the `:=`.
  ordered = langs.set(
    'short_var_declaration var_spec const_spec range_clause receive_statement parameter_list'
  ),
  qualified = true,
  dir_package = true,
  globals = false, -- other packages are reached through imports only
  keywords = 'break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var',
  -- `_` alone is no name (this also refuses `__` and `_1`, which nobody misses)
  ident = '^_*[%a\128-\255][%w_\128-\255]*$',

  interface = function(root, name, source)
    local decl = declared(root, name, source)
    local node = decl and decl:field('type')[1]
    if not node or node:type() ~= 'interface_type' then
      return
    end
    local methods, embeds = {}, {}
    for _, child in ipairs(node:named_children()) do
      local ctype = child:type()
      if ctype == 'method_elem' then
        local mname = vim.treesitter.get_node_text(child:field('name')[1], source)
        methods[mname] = vim.treesitter.get_node_text(child, source):sub(#mname + 1)
      elseif ctype ~= 'comment' then
        local base = child:named_child_count() == 1 and child:named_child(0)
        base = base and base:type() == 'generic_type' and base:field('type')[1] or base
        local named = base and (base:type() == 'type_identifier' or base:type() == 'qualified_type')
        embeds[#embeds + 1] = named and vim.treesitter.get_node_text(base, source) or '' -- (`~int`)
      end
    end
    return methods, embeds
  end,

  -- Parameters and the function body are one scope: `ctx, cancel := f(ctx)` reuses the parameter.
  scope = function(node)
    if node:type() == 'block' and up(node, 1) and FUNCS[node:parent():type()] then
      return false
    end
  end,

  def = function(node, _, name, source)
    if name == '_' then
      return false
    end
    local parent = node:parent()
    local ptype = parent and parent:type()
    if node:type() == 'label_name' then
      return { ns = 'label' }
    elseif ptype == 'method_declaration' then
      local receiver = parent:field('receiver')[1]
      receiver = receiver and receiver:named_child(0)
      local base = receiver
        and receiver:type() == 'parameter_declaration'
        and receiver:field('type')[1]
      while base and WRAPPERS[base:type()] do
        base = base:named_child(0)
      end
      return { recv = base and vim.treesitter.get_node_text(base, source) or nil }
    elseif ptype == 'field_declaration' then
      return { recv = owner(up(parent, 2), source) }
    elseif ptype == 'method_elem' then
      return { recv = owner(up(parent, 1), source), decl = true }
    elseif ptype == 'package_clause' then
      return false -- see ref
    elseif ptype == 'parameter_declaration' or ptype == 'variadic_parameter_declaration' then
      -- `func(net string) (net.Conn, error)`: the result type is the package
      local func = up(parent, 2)
      local result = func and func:field('result')[1]
      return result and { from = select(6, result:range(true)) } or nil
    elseif ptype == 'type_spec' or ptype == 'type_alias' then
      -- a type declared inside a function is visible from its name on
      return { ordered = is_local(parent) }
    elseif ptype == 'expression_list' then
      local stmt = up(parent, 1)
      local stype = stmt and stmt:type()
      if stype == 'short_var_declaration' then
        return { weak = 'scope' } -- `a, err := f()` reuses an `err` of the same scope
      elseif stype == 'type_switch_statement' then
        -- `switch x := x.(type)`: the operand is the outer x
        local value = stmt:field('value')[1]
        return value and { from = select(6, value:range(true)) } or nil
      elseif
        (stype == 'range_clause' or stype == 'receive_statement')
        and stmt:child(1)
        and stmt:child(1):type() ~= ':='
      then
        return false -- `for k = range xs`, `case k = <-ch`: assignment
      end
    end
  end,

  literal = function(body, source)
    local t = body:type() == 'literal_value' and literal_type(body, source, declared_here)
    local ttype = t and t:type()
    if ttype == 'type_identifier' or ttype == 'qualified_type' then
      return vim.treesitter.get_node_text(t, source)
    end
    return ttype == 'struct_type' and owner(t, source) or nil
  end,

  ref = function(node, name, source)
    local ntype = node:type()
    if name == '_' then
      return false
    elseif ntype == 'label_name' then
      return { ns = 'label' }
    elseif ntype == 'package_identifier' then
      local parent = node:parent()
      if parent and parent:type() == 'package_clause' then
        return false -- names no symbol: `package main` is not `func main`
      end
      return
    elseif ntype ~= 'identifier' and ntype ~= 'type_identifier' then
      return -- node:parent() is slow in big files; selector fields and packages need no rule
    end
    local parent = node:parent()
    local ptype = parent and parent:type()
    if ptype == 'qualified_type' then
      if is_field(node, 'name') then -- `pkg.Type`
        local embed, decl = embedder(node, source)
        return { member = true, embed = embed, decl = decl }
      end
      return
    elseif
      ntype == 'type_identifier'
      and (ptype == 'field_declaration' or ptype == 'generic_type' or ptype == 'type_elem')
    then
      local embed, decl = embedder(node, source)
      return { embed = embed, decl = decl }
    elseif ptype == 'literal_element' and is_field(parent, 'key') then
      -- ponytail: `Named{k: v}` with a type from another file is taken as a struct literal; when it is
      -- a map or slice there, the key is bound to nothing instead of to the variable or constant.
      local t = literal_type(up(parent, 2), source)
      local ttype = t and t:type()
      if EXPR_KEYS[ttype] or (ttype == 'qualified_type' and name:find('^[%l_]')) then
        return -- (a field of another package's struct is never lower-case)
      elseif ttype == 'struct_type' then
        return embedded(t, name, source) or { member = true, recv = owner(t, source) }
      end
      local named = ttype == 'type_identifier' or ttype == 'qualified_type'
      return { member = true, recv = named and vim.treesitter.get_node_text(t, source) or nil }
    end
  end,
}
