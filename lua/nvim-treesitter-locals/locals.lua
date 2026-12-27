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
---@return integer[]
local function decl_range(node)
  local parent = node:parent()
  while parent and parent:parent() and not is_container(parent:type()) do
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
  local scopes = {}
  for nid, node in pairs(scope_nodes) do
    if nid ~= root:id() then
      local _, _, s, _, _, e = node:range(true)
      scopes[#scopes + 1] = { node = node, s = s, e = e, syms = {}, member = (pack.member_scopes or {})[node:type()] }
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
      items[#items + 1] = { node = node, d = d, row = row, col = col, end_col = ecol, s = s, e = e }
    end
  end
  for _, d in pairs(defs) do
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

  --- Innermost visible symbol for a name used at byte `pos` inside `scope`.
  local function lookup(scope, key, pos)
    local s = scope
    while s do
      local list = s.syms[key]
      -- names of a 'member' scope (a Python class body) are not visible in nested scopes
      if list and not (s.member == 'member' and s ~= scope) then
        local best
        for _, sym in ipairs(list) do
          if not sym.from then
            best = best or sym
          elseif sym.from <= pos and (not best or not best.from or sym.from > best.from) then
            best = sym
          end
        end
        if best then
          return best
        end
      end
      s = s.parent
    end
  end

  --- Byte from which an ordered variable is visible: the end of its declaration.
  local function visible_from(item)
    local node = item.node:parent()
    for _ = 1, 6 do
      if not node then
        break
      end
      if pack.ordered[node:type()] then
        return select(6, node:range(true))
      end
      node = node:parent()
    end
    return item.e
  end

  local function text(item)
    return ts.get_node_text(item.node, source)
  end

  local function define(item, rule)
    local d = item.d
    local name, kind = text(item), rule.kind or d.kind
    local key = rule.ns and (rule.ns .. ':' .. name) or name

    local where = rule.scope or d.where
    if not where and not STAYS[kind] and item.scope ~= root_scope and names_scope(item.scope.node, item.node) then
      where = 'parent'
    end
    local bind = item.scope
    if rule.weak or where == 'global' then
      bind = root_scope
    elseif where == 'parent' then
      bind = bind.parent or bind
    end

    -- a lifted name (`function f`) is declared by the whole scope node it names
    local lifted = where == 'parent' and not rule.weak and item.scope ~= root_scope and item.scope.node
    local def = { decl = rule.decl, kind = kind, range = decl_range(rule.range or lifted or item.node) }

    local is_member = rule.member
    if is_member == nil then
      is_member = MEMBER_NODES[item.node:type()] or false
    end
    if is_member or bind.member then
      local sym = member_symbol(name, kind)
      if not is_member and not bind.syms[key] then
        bind.syms[key] = { sym }
      end
      local recv = rule.recv or receiver(item.node, source)
      -- a member declared in a class-like body belongs to the name of that body
      local owned = not recv and bind ~= root_scope and (bind.member or OWNERS[bind.node:type():match('^%a+')])
      local owner = owned and bind.node:field('name')[1]
      return add_occ(sym, item, def, recv or (owner and ts.get_node_text(owner, source)) or nil)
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
    local sym
    if not ordered then
      for _, s in ipairs(list) do
        if not s.from then
          sym = s
          break
        end
      end
    end
    if not sym then
      local vis = kind == 'import' and 'extern' or bind ~= root_scope and 'local' or rule.private and 'file' or 'export'
      sym = new_symbol(name, kind, vis)
      if bind ~= root_scope then
        sym.scope = { bind.node:range() }
      end
      sym.from = ordered and visible_from(item) or nil
      list[#list + 1] = sym
    end
    add_occ(sym, item, def)
  end

  local function refer(item, rule, key)
    local name = text(item)
    key = key or (rule.ns and (rule.ns .. ':' .. name) or name)
    local is_member = rule.member
    if is_member == nil then
      is_member = MEMBER_NODES[item.node:type()] or false
    end
    if is_member then
      return add_occ(member_symbol(name), item, nil, rule.recv or receiver(item.node, source))
    end
    local sym = lookup(item.scope, key, item.s)
    if not sym then
      sym = externs[key]
      if not sym then
        sym = new_symbol(name, 'var', 'extern')
        externs[key] = sym
      end
    end
    add_occ(sym, item)
  end

  -- 4. Definitions first (names may be used before they are defined), then weak definitions and
  --    references in source order.
  local later = {}
  for _, item in ipairs(items) do
    if item.d then
      local rule = pack.def and pack.def(item.node, item.d.kind)
      if rule == nil then
        rule = {}
      end
      item.rule = rule
      if rule and not rule.weak then
        define(item, rule)
      else
        later[#later + 1] = item
      end
    else
      later[#later + 1] = item
    end
  end
  for _, item in ipairs(later) do
    local rule = item.rule
    if rule then -- weak definition
      local name = text(item)
      local key = rule.ns and (rule.ns .. ':' .. name) or name
      if lookup(item.scope, key, item.s) then
        refer(item, {}, key)
      else
        define(item, rule)
      end
    else
      local r = item.d == nil and pack.ref and pack.ref(item.node)
      if r == nil or item.d then
        r = {}
      end
      if r then
        refer(item, r)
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
      local path, names = nil, {}
      for id, nodes in pairs(match) do
        for _, node in ipairs(nodes) do
          local cap = import_query.captures[id]
          if cap == 'import.path' then
            path = ts.get_node_text(node, source):gsub('^["\'<`]', ''):gsub('["\'>`]$', '')
          elseif cap == 'import.name' then
            names[#names + 1] = ts.get_node_text(node, source)
          end
        end
      end
      if path then
        for i = 1, math.max(#names, 1) do
          imports[#imports + 1] = { path = path, name = names[i] }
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
