-- Symbol table for one syntax tree, built from the `locals` query plus the language pack.
--
-- Every identifier the query knows becomes an occurrence of exactly one symbol. A symbol is
--   local   bound inside a function/block
--   file    top-level, invisible to other files
--   export  top-level, visible to other files
--   extern  not defined in this file (free name or import)
--   member  field/method/property, matched by name
-- The result holds plain positions, never nodes, so it stays valid and can be cached and stored.

local ts = vim.treesitter
local langs = require('nvim-treesitter-locals.lang')

local M = {}

---@class tsl.Occ
---@field row integer 0-based
---@field col integer 0-based byte column
---@field end_col integer
---@field sym tsl.Symbol
---@field def? true
---@field decl? true declaration only (prototype, extern)
---@field kind? string definitions: its kind, when it differs from the symbol's
---@field recv? string members: the name it is reached through (`mod` in `mod.name`) or, for a
---  definition in a class-like scope, the name of that scope
---@field range? integer[] {start_row, end_row} of the whole declaration, leading comments included

---@class tsl.Symbol
---@field name string
---@field kind string
---@field vis 'local'|'file'|'export'|'extern'|'member'
---@field scope? integer[] local symbols: {start_row, start_col, end_row, end_col} they are visible in
---@field defs tsl.Occ[]
---@field refs tsl.Occ[]

---@class tsl.Import
---@field path string module as written, without quotes (`a.b`, `./a/b.js`)
---@field name? string name the module, or something from it, is bound to in this file
---@field item? string what `name` is called in the module, when it was renamed on import

---@class tsl.Analysis
---@field lang string
---@field imports tsl.Import[]
---@field symbols tsl.Symbol[]
---@field occs tsl.Occ[] sorted by position
local Analysis = {}
Analysis.__index = Analysis

--- The occurrence covering a position.
---@param row integer
---@param col integer
---@return tsl.Occ?
function Analysis:at(row, col)
  local occs, lo, hi = self.occs, 1, #self.occs
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local o = occs[mid]
    if o.row < row or (o.row == row and o.col <= col) then
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  local o = occs[hi]
  if o and o.row == row and col < o.end_col then
    return o
  end
end

-- When several patterns capture one node, the more specific kind wins.
local RANK = { var = 1, parameter = 2, method = 4, field = 4 }
-- Kinds whose name sits inside the scope it names (`function f() ... end`) and must be lifted out.
local STAYS = { var = true, parameter = true, field = true, import = true }
local MEMBER_NODES = { field_identifier = true, property_identifier = true }
-- First word of scope node types that own their members (`struct_specifier`, `class_declaration`).
local OWNERS = { class = true, struct = true, union = true, enum = true, interface = true, trait = true, impl = true }
-- Node types a declaration never grows beyond when looking for its full extent.
local CONTAINER = '^[%a_]*block$|^[%a_]*body$|^[%a_]*_list$|^chunk$|^program$|^module$|^source_file$|^translation_unit$|^compound_statement$'
local containers = vim.split(CONTAINER, '|', { plain = true })

local function is_container(node_type)
  for _, pat in ipairs(containers) do
    if node_type:find(pat) then
      return true
    end
  end
  return false
end

--- Rows of the whole declaration around a definition, pulling in comments directly above.
---@param node TSNode
---@param exact? boolean `node` is the declaration already
---@return integer[]
local function decl_range(node, exact)
  local parent = node:parent()
  while not exact and parent and parent:parent() and not is_container(parent:type()) do
    node, parent = parent, parent:parent()
  end
  local sr, _, er = node:range()
  local prev = node:prev_sibling()
  while prev and prev:type():find('comment') and select(3, prev:range()) >= sr - 1 do
    sr = prev:range()
    prev = prev:prev_sibling()
  end
  return { sr, er }
end

--- Whether `node` is (inside) the `name`/`declarator` child of the scope node it sits in.
---@param scope_node TSNode
---@param node TSNode
local function names_scope(scope_node, node)
  local child = scope_node:child_with_descendant(node)
  if not child then
    return false
  end
  for c, field in scope_node:iter_children() do
    if c:equal(child) then
      return field == 'name' or field == 'declarator'
    end
  end
  return false
end

--- Name a member is reached through: `b` in `a.b.name`, `self` in `self.name`.
--- nil when the receiver is not a plain name (a call, an index).
---@param node TSNode
---@param source integer|string
---@return string?
local function receiver(node, source)
  local sep = node:prev_sibling()
  local recv = sep and not sep:named() and sep:prev_sibling()
  if not recv then
    return nil
  end
  if recv:named_child_count() > 0 and recv:type() == node:parent():type() then
    recv = recv:named_child(recv:named_child_count() - 1) -- last name of a chain
  end
  if recv:child_count() > 0 then
    return nil
  end
  local text = ts.get_node_text(recv, source)
  return text:find('^[%w_]+$') and text or nil
end

--- Build the symbol table of a tree.
---@param root TSNode
---@param source integer|string buffer or text the tree was parsed from
---@param lang string
---@return tsl.Analysis? nil when the language has no locals query
function M.analyze(root, source, lang)
  local stock = ts.query.get(lang, 'locals')
  if not stock then
    return nil
  end
  local pack = langs.get(lang)

  -- 1. Collect captures. Keyed by node id: one node is often captured by several patterns.
  local scope_nodes, defs, refs = {}, {}, {}
  local function collect(query, boost)
    for _, match, metadata in query:iter_matches(root, source) do
      local where
      for k, v in pairs(metadata) do
        if type(k) == 'string' and k:find('^definition%..*%.scope$') then
          where = v
        end
      end
      for id, nodes in pairs(match) do
        local cap = query.captures[id]
        for _, node in ipairs(nodes) do
          local nid = node:id()
          if cap == 'local.scope' then
            scope_nodes[nid] = node
          elseif cap == 'local.reference' then
            refs[nid] = node
          elseif vim.startswith(cap, 'local.definition') and cap ~= 'local.definition.associated' then
            local kind = cap:match('^local%.definition%.([^.]+)') or 'var'
            local rank = (RANK[kind] or 3) + boost
            local d = defs[nid]
            if not d then
              defs[nid] = { node = node, kind = kind, rank = rank, where = where }
            else
              d.where = d.where or where
              if rank > d.rank then
                d.kind, d.rank = kind, rank
              end
            end
          end
        end
      end
    end
  end
  collect(stock, 0)
  local extra = langs.query(lang)
  if extra then
    collect(extra, 10)
  end

  -- 2. Scope tree. The root scope always exists and spans everything.
  local root_scope = { node = root, s = -1, e = math.huge, syms = {} }
  local scopes, scope_by_id = {}, { [root:id()] = root_scope }
  for nid, node in pairs(scope_nodes) do
    local member = (pack.member_scopes or {})[node:type()]
    local verdict = pack.scope and pack.scope(node, source)
    if verdict then
      member = verdict
    end
    if nid ~= root:id() and verdict ~= false then
      local _, _, s, _, _, e = node:range(true)
      local scope = { node = node, s = s, e = e, syms = {}, member = member }
      scopes[#scopes + 1], scope_by_id[nid] = scope, scope
    end
  end
  table.sort(scopes, function(a, b)
    if a.s ~= b.s then
      return a.s < b.s
    end
    return a.e > b.e
  end)

  -- 3. Give every definition/reference its innermost scope with one sweep in source order.
  local items = {}
  local function add_item(node, d)
    local row, col, s, erow, ecol, e = node:range(true)
    if row == erow and e > s then
      items[#items + 1] = { node = node, d = d, row = row, col = col, end_col = ecol, s = s, e = e, name = ts.get_node_text(node, source) }
    end
  end
  for nid, d in pairs(defs) do
    d.also_ref = refs[nid] ~= nil
    add_item(d.node, d)
  end
  for nid, node in pairs(refs) do
    if not defs[nid] then
      add_item(node)
    end
  end
  table.sort(items, function(a, b)
    return a.s < b.s
  end)
  do
    local top, next_scope = root_scope, 1
    for _, item in ipairs(items) do
      while scopes[next_scope] and scopes[next_scope].s <= item.s do
        local sc = scopes[next_scope]
        while top.e < sc.e do
          top = top.parent
        end
        sc.parent, top, next_scope = top, sc, next_scope + 1
      end
      while top.e < item.e do
        top = top.parent
      end
      item.scope = top
    end
  end

  local symbols, occs, members, externs = {}, {}, {}, {}

  local function new_symbol(name, kind, vis)
    local sym = { name = name, kind = kind, vis = vis, defs = {}, refs = {} }
    symbols[#symbols + 1] = sym
    return sym
  end

  local function add_occ(sym, item, def, recv)
    local occ = { row = item.row, col = item.col, end_col = item.end_col, sym = sym, recv = recv }
    if def then
      occ.def, occ.decl, occ.range = true, def.decl or nil, def.range
      -- same-named members can be different things (`M.get` a function, `{ get = 1 }` a field)
      occ.kind = def.kind ~= sym.kind and def.kind or nil
      sym.defs[#sym.defs + 1] = occ
    else
      sym.refs[#sym.refs + 1] = occ
    end
    occs[#occs + 1] = occ
  end

  local function member_symbol(name, kind)
    local sym = members[name]
    if not sym then
      sym = new_symbol(name, kind or 'field', 'member')
      members[name] = sym
    end
    return sym
  end

  --- The symbol of `list` (same name, same scope) visible at byte `pos`.
  local function visible(list, pos)
    local best
    for _, sym in ipairs(list or {}) do
      if not sym.from then
        best = best or sym
      elseif sym.from <= pos and (not best or not best.from or sym.from > best.from) then
        best = sym
      end
    end
    return best
  end

  --- Innermost visible symbol for a name used at byte `pos` inside `scope`.
  local function lookup(scope, key, pos)
    local s = scope
    while s do
      -- names of a 'member' scope (a Python class body) are not visible in nested scopes
      local sym = not (s.member == 'member' and s ~= scope) and visible(s.syms[key], pos)
      if sym then
        return sym
      end
      s = s.parent
    end
  end

  --- Byte from which an ordered variable is visible: the end of its declaration.
  local function visible_from(item)
    local node = item.node:parent()
    for _ = 1, 6 do
      if not node or node:equal(item.scope.node) then
        break
      end
      if pack.ordered[node:type()] then
        return select(6, node:range(true))
      end
      node = node:parent()
    end
    return item.e
  end

  local function key_of(item, rule)
    return rule.ns and (rule.ns .. ':' .. item.name) or item.name
  end

  --- Scope a definition is bound in, and whether it was lifted out of the scope it names.
  local function binding(item, rule)
    local where = rule.scope or item.d.where
    if not where and not STAYS[rule.kind or item.d.kind] and item.scope ~= root_scope and names_scope(item.scope.node, item.node) then
      where = 'parent'
    end
    if type(where) == 'userdata' then -- a node: its scope, or the nearest one around it
      local node = where
      while node and not scope_by_id[node:id()] do
        node = node:parent()
      end
      return node and scope_by_id[node:id()] or root_scope, false
    elseif rule.weak and not rule.scope then
      return rule.weak == 'scope' and item.scope or root_scope, false
    elseif where == 'global' then
      return root_scope, false
    elseif where == 'parent' then
      return item.scope.parent or item.scope, item.scope ~= root_scope
    end
    return item.scope, false
  end

  local function define(item, rule)
    local name, kind = item.name, rule.kind or item.d.kind
    local key = key_of(item, rule)
    local bind, lifted = binding(item, rule)

    -- a lifted name (`function f`) is declared by the whole scope node it names
    local def = { decl = rule.decl, kind = kind }
    if rule.range then
      def.range = decl_range(rule.range, true)
    else
      def.range = decl_range(lifted and item.scope.node or item.node)
    end

    local is_member = rule.member
    if is_member == nil then
      is_member = MEMBER_NODES[item.node:type()] or false
    end
    if is_member or (bind.member and rule.member ~= false) then
      local sym = member_symbol(name, kind)
      if (not is_member or rule.lexical) and not bind.syms[key] then
        bind.syms[key] = { sym }
      end
      local recv = rule.recv or receiver(item.node, source)
      if not recv and bind ~= root_scope and (bind.member or OWNERS[bind.node:type():match('^%a+')]) then
        -- a member declared in a class-like body belongs to the name of that body
        if bind.owner == nil then
          local owner = bind.node:field('name')[1] or bind.node:field('type')[1] -- `impl Type`
          bind.owner = owner and ts.get_node_text(owner, source):match('^[%w_]+') or false
        end
        recv = bind.owner or nil
      end
      return add_occ(sym, item, def, recv)
    end

    local list = bind.syms[key]
    if not list then
      list = {}
      bind.syms[key] = list
    end
    local ordered = rule.ordered
    if ordered == nil then
      ordered = pack.ordered ~= nil and kind == 'var' and (bind ~= root_scope or pack.ordered_root == true)
    end
    local from = ordered and (rule.from or visible_from(item)) or nil
    local sym
    for _, s in ipairs(list) do
      -- unordered definitions of a name are one symbol; so are alternatives of one pattern
      if s.from == from then
        sym = s
        break
      end
    end
    if not sym then
      local vis = kind == 'import' and 'extern' or bind ~= root_scope and 'local' or rule.private and 'file' or 'export'
      sym = new_symbol(name, kind, vis)
      if bind ~= root_scope then
        sym.scope = { bind.node:range() }
      end
      sym.from = from
      list[#list + 1] = sym
    end
    add_occ(sym, item, def)
  end

  local function refer(item, rule)
    local name = item.name
    local is_member = rule.member
    if is_member == nil then
      is_member = MEMBER_NODES[item.node:type()] or false
    end
    if is_member then
      return add_occ(member_symbol(name), item, nil, rule.recv or receiver(item.node, source))
    end
    local start = item.scope
    if rule.scope == 'parent' then
      start = start.parent or start
    elseif rule.scope == 'global' then
      start = root_scope
    end
    local key = key_of(item, rule)
    local sym = lookup(start, key, item.s)
    if not sym and rule.ns and rule.fallback then
      key = name
      sym = lookup(start, key, item.s)
    end
    if not sym then
      sym = externs[key]
      if not sym then
        sym = new_symbol(name, 'var', 'extern')
        externs[key] = sym
      end
    elseif rule.export and sym.vis == 'file' then
      sym.vis = 'export' -- `export { name }` after the declaration
    end
    add_occ(sym, item)
  end

  -- 4. Definitions first (names may be used before they are defined), then weak definitions and
  --    references in source order.
  local later = {}
  for _, item in ipairs(items) do
    if item.d then
      local rule = pack.def and pack.def(item.node, item.d.kind, item.name, source)
      if rule == false then
        -- not a definition after all: a reference if the query also said so, else nothing
        item.skip = not item.d.also_ref
        item.d = nil
      else
        item.rule = rule or {}
      end
    end
    if item.d and not item.rule.weak then
      define(item, item.rule)
    elseif not item.skip then
      later[#later + 1] = item
    end
  end
  for _, item in ipairs(later) do
    local rule = item.rule
    if rule then -- weak definition: a use of the name when it is already visible
      local key = key_of(item, rule)
      local sym
      if rule.weak == 'scope' then
        sym = visible(binding(item, rule).syms[key], item.s)
      else
        sym = lookup(item.scope, key, item.s)
      end
      if sym then
        add_occ(sym, item)
      else
        define(item, rule)
      end
    else
      local r = pack.ref and pack.ref(item.node, item.name, source)
      if r ~= false then
        refer(item, r or {})
      end
    end
  end

  table.sort(occs, function(a, b)
    if a.row ~= b.row then
      return a.row < b.row
    end
    return a.col < b.col
  end)
  for _, sym in ipairs(symbols) do
    sym.from = nil
  end

  local imports = {}
  local import_query = langs.query(lang, 'imports')
  if import_query then
    for _, match in import_query:iter_matches(root, source) do
      local path, item, names = nil, nil, {}
      for id, nodes in pairs(match) do
        for _, node in ipairs(nodes) do
          local cap = import_query.captures[id]
          if cap == 'import.path' then
            path = ts.get_node_text(node, source):gsub('^["\'<`]', ''):gsub('["\'>`]$', '')
          elseif cap == 'import.name' then
            names[#names + 1] = ts.get_node_text(node, source)
          elseif cap == 'import.item' then
            item = ts.get_node_text(node, source)
          end
        end
      end
      if path then
        for i = 1, math.max(#names, 1) do
          imports[#imports + 1] = { path = path, name = names[i], item = item }
        end
      end
    end
  end
  return setmetatable({ lang = lang, symbols = symbols, occs = occs, imports = imports }, Analysis)
end

--- Whether the buffer's language has a parser and a locals query.
---@param bufnr integer
---@return boolean
function M.supported(bufnr)
  local ok, parser = pcall(ts.get_parser, bufnr, nil, { error = false })
  return ok and parser ~= nil and ts.query.get(parser:lang(), 'locals') ~= nil
end

local cache = {} ---@type table<integer, {tick: integer, [string]: tsl.Analysis|false}>

--- Symbol table of a buffer, cached until the buffer changes.
--- With `pos` ({row, col}, 0-based) the tree under that position is used, so injected languages
--- (a `<script>` block, a fenced code block) work; without it the buffer's main tree.
---@param bufnr integer
---@param pos? integer[]
---@return tsl.Analysis?
function M.get(bufnr, pos)
  if bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local ok, parser = pcall(ts.get_parser, bufnr, nil, { error = false })
  if not ok or not parser then
    return nil
  end
  local ltree, tree = parser, nil
  if pos then
    parser:parse({ pos[1], 0, pos[1] + 1, 0 })
    local range = { pos[1], pos[2], pos[1], pos[2] }
    ltree = parser:language_for_range(range)
    if ltree ~= parser and ltree:lang() == parser:lang() then
      ltree = parser -- the language injected into itself (Rust macro arguments): one file, one table
    end
    tree = ltree:tree_for_range(range)
  else
    parser:parse()
  end
  tree = tree or ltree:trees()[1]
  if not tree then
    return nil
  end
  local root = tree:root()

  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local entry = cache[bufnr]
  if not entry or entry.tick ~= tick then
    for b in pairs(cache) do
      if not vim.api.nvim_buf_is_valid(b) then
        cache[b] = nil
      end
    end
    entry = { tick = tick }
    cache[bufnr] = entry
  end
  local key = ltree:lang() .. select(3, root:range(true))
  if entry[key] == nil then
    entry[key] = M.analyze(root, bufnr, ltree:lang()) or false
  end
  return entry[key] or nil
end

return M
