-- What an editor asks about the symbol under the cursor: its definition, references, a rename,
-- its documentation, and symbol outlines. Answers combine the buffer's symbol table with the
-- workspace index. Functions taking `cb` may answer later (the index builds in the background).

local api = vim.api
local locals = require('nvim-treesitter-locals.locals')
local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')

local M = {}

---@class tsl.Location
---@field file string absolute path ('' for an unnamed buffer)
---@field bufnr? integer set when the location is known to be in this buffer
---@field row integer 0-based
---@field col integer 0-based byte column
---@field end_col integer
---@field name string
---@field kind string
---@field vis string visibility of the symbol it belongs to
---@field def? true
---@field decl? true
---@field range? integer[] {start_row, end_row} of the declaration (definitions only)
---@field recv? string see tsl.Occ
---@field weak? true linked by name only, while several definitions could be meant

--- Every occurrence of the given symbols of one file, as locations.
---@param out tsl.Location[]
---@param file string
---@param bufnr integer?
---@param syms tsl.Symbol[]
---@param want? fun(occ: tsl.Occ): boolean
local function collect(out, file, bufnr, syms, want)
  for _, sym in ipairs(syms) do
    for _, list in ipairs({ sym.defs, sym.refs }) do
      for _, occ in ipairs(list) do
        if not want or want(occ) then
          out[#out + 1] = {
            file = file,
            bufnr = bufnr,
            row = occ.row,
            col = occ.col,
            end_col = occ.end_col,
            name = sym.name,
            kind = occ.kind or sym.kind,
            vis = sym.vis,
            def = occ.def,
            decl = occ.decl,
            range = occ.range,
            recv = occ.recv,
          }
        end
      end
    end
  end
  return out
end

--- Order by file (`first` leading) and position, dropping duplicates.
---@param locs tsl.Location[]
---@param first string
---@return tsl.Location[]
local function sorted(locs, first)
  table.sort(locs, function(a, b)
    if a.file ~= b.file then
      return a.file == first or (b.file ~= first and a.file < b.file)
    elseif a.row ~= b.row then
      return a.row < b.row
    end
    return a.col < b.col
  end)
  local out = {}
  for _, loc in ipairs(locs) do
    local prev = out[#out]
    if not (prev and prev.file == loc.file and prev.row == loc.row and prev.col == loc.col) then
      out[#out + 1] = loc
    end
  end
  return out
end

local function is_def(occ)
  return occ.def == true
end

--- The occurrence under a position. A position just past a name counts as on it.
---@param bufnr integer
---@param pos integer[] {row, col}, 0-based
---@return tsl.Occ?, tsl.Analysis?
local function origin(bufnr, pos)
  local analysis = locals.get(bufnr, pos)
  if not analysis then
    return nil
  end
  local occ = analysis:at(pos[1], pos[2]) or (pos[2] > 0 and analysis:at(pos[1], pos[2] - 1)) or nil
  return occ, analysis
end

---@param bufnr integer
---@return integer[]
function M.cursor(bufnr)
  local win = vim.fn.bufwinid(bufnr)
  local cur = api.nvim_win_get_cursor(win ~= -1 and win or 0)
  return { cur[1] - 1, cur[2] }
end

local function group_of(lang)
  return langs.get(lang).group or lang
end

-- Receivers that mean "the object this code belongs to".
local SELF = { self = true, this = true, Self = true, cls = true }
local module_name = index.module_name

--- Narrow same-named candidates down to the ones that are the origin's symbol.
---
--- Definitions form groups: all top-level definitions of a file (or of the workspace, for
--- languages that merge exports), and members per file and owner (`M` in `function M.get`).
--- A reference is bound to a group when the code says so: it is used in the defining file, it or
--- the name it is reached through was imported from the defining file, it is reached through the
--- owner's or the file's name (`x.get` -> x.lua), or its file names the defining module. Other
--- references are weak: they match by name alone.
---@param all tsl.Location[] every occurrence of the name in linked symbols
---@param start tsl.Location the origin, an element of `all`
---@param idx tsl.Index
---@param merge boolean? top-level definitions of all files are one symbol
---@return tsl.Location[]
local function narrow(all, start, idx, merge)
  local function real_def(loc)
    return loc.def and loc.vis ~= 'extern' -- an import defines nothing
  end

  local groups, count = {}, { member = 0, bare = 0 }
  for _, loc in ipairs(all) do
    if real_def(loc) then
      local member = loc.vis == 'member'
      loc.group = member and (loc.file .. '\0' .. (loc.recv or '')) or merge and '\0' or (loc.file .. '\0')
      if not groups[loc.group] then
        local flavour = member and 'member' or 'bare'
        groups[loc.group] = { member = member, file = not (merge and not member) and loc.file or nil, recv = loc.recv }
        count[flavour] = count[flavour] + 1
      end
    end
  end

  --- Whether `file` defines members on something called `recv` (then `recv` is its own table).
  local owns = {}
  local function owns_receiver(file, recv)
    local key = file .. '\0' .. recv
    if owns[key] == nil then
      owns[key] = false
      for _, sym in ipairs(idx.files[file] and idx.files[file].syms or {}) do
        for _, def in ipairs(sym.vis == 'member' and sym.defs or {}) do
          if def.recv == recv then
            owns[key] = true
          end
        end
      end
    end
    return owns[key]
  end

  --- Files that `file` imports under `name`; with no name, every file it imports.
  local function imported(file, name)
    local files = {}
    for _, import in ipairs(idx.files[file] and idx.files[file].imports or {}) do
      if not name or import.name == name then
        for path in pairs(index.resolve(idx, file, import.path)) do
          files[path] = true
        end
      end
    end
    return files
  end

  --- Groups a reference is bound to, or nil when it is weak.
  local function bind(loc)
    local keys = {}
    local function pick(test)
      for key, g in pairs(groups) do
        if test(g) then
          keys[key] = true
        end
      end
      return next(keys) ~= nil
    end
    local function pick_files(files)
      return next(files) ~= nil and pick(function(g)
        return g.file and files[g.file]
      end)
    end
    if loc.vis == 'export' then -- a top-level name used in its own file
      return { [merge and '\0' or (loc.file .. '\0')] = true }
    elseif loc.vis == 'extern' then
      -- imported by this name, else from any imported file, else a file whose module is named
      if pick_files(imported(loc.file, loc.name)) or pick_files(imported(loc.file)) then
        return keys
      end
      local names = idx.names
      return pick(function(g)
        local by_path = not g.member and g.file and g.file ~= loc.file and names[module_name(g.file)]
        return by_path and by_path[loc.file] ~= nil
      end) and keys or nil
    end
    local recv = loc.recv
    if not recv then
      return nil
    end
    if pick(function(g)
      return g.member and g.file == loc.file and g.recv == recv
    end) then
      return keys
    end
    if pick_files(imported(loc.file, recv)) then -- `alias.name`
      return keys
    end
    if SELF[recv] then
      return pick(function(g)
        return g.member and g.file == loc.file
      end) and keys or nil
    end
    local own = owns_receiver(loc.file, recv)
    return pick(function(g)
      return g.file and g.file ~= loc.file and (module_name(g.file) == recv or (g.member and g.recv == recv and not own))
    end) and keys or nil
  end

  local targets ---@type table<string, true>? nil: the origin is weak, every group may be meant
  if real_def(start) then
    targets = { [start.group] = true }
  else
    targets = bind(start)
  end
  local target_flavour = {}
  for key in pairs(targets or {}) do
    target_flavour[groups[key] and groups[key].member and 'member' or 'bare'] = true
  end

  local out = {}
  for _, loc in ipairs(all) do
    local keep
    if not targets then
      keep = true
    elseif real_def(loc) then
      keep = targets[loc.group]
    else
      local bound = bind(loc)
      if bound then
        keep = vim.iter(bound):any(function(key)
          return targets[key]
        end)
      else
        -- a weak reference fits definitions of its own flavour (`a.name` a member, a bare `name`
        -- a top-level symbol), or anything when there are none of its flavour
        local flavour = loc.vis == 'member' and 'member' or 'bare'
        keep = target_flavour[flavour] or count[flavour] == 0
        loc.weak = keep and (count[flavour] > 1 or (count[flavour] == 0 and count.member + count.bare > 1)) or nil
      end
    end
    if keep then
      out[#out + 1] = loc
    end
  end
  return out
end

--- Every occurrence in the workspace of the symbol under `pos`.
--- `cb(occ, analysis, locs, idx)`; `locs` is sorted, the origin's file first.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(occ?: tsl.Occ, analysis?: tsl.Analysis, locs?: tsl.Location[], idx?: tsl.Index)
local function linked(bufnr, pos, cb)
  local occ, analysis = origin(bufnr, pos)
  if not occ or not analysis then
    return cb(nil)
  end
  local sym = occ.sym
  local file = index.path(bufnr)
  local function here()
    return sorted(collect({}, file, bufnr, { sym }), file)
  end
  local root = sym.vis ~= 'local' and sym.vis ~= 'file' and index.root(bufnr)
  -- an injected tree (script block, fenced code) is not part of the index
  if not root or analysis ~= locals.get(bufnr) then
    return cb(occ, analysis, here())
  end

  index.update(root, function(idx)
    local pack = langs.get(analysis.lang)
    local group = group_of(analysis.lang)
    local member = sym.vis == 'member'
    local all = {}
    for path, syms in pairs(idx.names[sym.name] or {}) do
      if group_of(idx.files[path].lang) == group then
        -- members and top-level names only mix where `mod.name` reaches a top-level name
        collect(all, path, path == file and bufnr or nil, vim.tbl_filter(function(s)
          return pack.qualified or (s.vis == 'member') == member
        end, syms))
      end
    end
    local start
    for _, loc in ipairs(all) do
      if loc.file == file and loc.row == occ.row and loc.col == occ.col then
        start = loc
      end
    end
    if not start then -- the buffer is not indexed (outside the root, no parser for its extension)
      return cb(occ, analysis, here())
    end
    cb(occ, analysis, sorted(narrow(all, start, idx, pack.merge_exports), file), idx)
  end)
end

--- Definitions among `locs`, split into real definitions, declarations and imports.
---@param locs tsl.Location[]?
local function split_defs(locs)
  local defs, decls, imports = {}, {}, {}
  for _, loc in ipairs(locs or {}) do
    if loc.def then
      table.insert(loc.vis == 'extern' and imports or loc.decl and decls or defs, loc)
    end
  end
  return defs, decls, imports
end

--- Where the symbol under `pos` is defined. Real definitions win over declarations, and those
--- over imports.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.definition(bufnr, pos, cb)
  linked(bufnr, pos, function(occ, analysis, locs, idx)
    local defs, decls, imports = split_defs(locs)
    if #defs == 0 and #decls == 0 and idx and occ and analysis then
      -- only an import was found: follow it to the file it names, where the symbol may go by
      -- another name (`import { orig as alias }`) or be the module itself (a default import)
      local file = index.path(bufnr)
      for _, import in ipairs(analysis.imports) do
        for path in pairs(import.name == occ.sym.name and index.resolve(idx, file, import.path) or {}) do
          local before = #defs
          local by_path = idx.names[import.item or import.name]
          collect(defs, path, nil, vim.tbl_filter(function(s)
            return s.vis ~= 'extern'
          end, by_path and by_path[path] or {}), is_def)
          if #defs == before then
            defs[#defs + 1] = { file = path, row = 0, col = 0, end_col = 0, name = index.module_name(path), kind = 'file', vis = 'export', def = true }
          end
        end
      end
    end
    cb(#defs > 0 and defs or #decls > 0 and decls or imports)
  end)
end

--- Where the symbol under `pos` is declared: its prototype or forward declaration, else the
--- import that brings it into the file, else its definition.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.declaration(bufnr, pos, cb)
  linked(bufnr, pos, function(_, _, locs)
    local defs, decls, imports = split_defs(locs)
    cb(#decls > 0 and decls or #imports > 0 and imports or defs)
  end)
end

--- Every occurrence of the symbol under `pos`, definitions included (`loc.def`).
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.references(bufnr, pos, cb)
  linked(bufnr, pos, function(_, _, locs)
    cb(locs or {})
  end)
end

--- Occurrences of the symbol under `pos` in its own buffer.
---@param bufnr integer
---@param pos integer[]
---@return tsl.Location[]
function M.highlights(bufnr, pos)
  local occ = origin(bufnr, pos)
  return occ and sorted(collect({}, index.path(bufnr), bufnr, { occ.sym }), '') or {}
end

--- The name under `pos`, if it is something rename can handle.
---@param bufnr integer
---@param pos integer[]
---@return tsl.Location?
function M.prepare_rename(bufnr, pos)
  local occ = origin(bufnr, pos)
  return occ and collect({}, index.path(bufnr), bufnr, { occ.sym }, function(o)
    return o == occ
  end)[1] or nil
end

--- First and last row a symbol occurs on.
local function extent(sym)
  local first, last = math.huge, -1
  for _, list in ipairs({ sym.defs, sym.refs }) do
    for _, occ in ipairs(list) do
      first, last = math.min(first, occ.row), math.max(last, occ.row)
    end
  end
  return first, last
end

--- The places to edit to rename the symbol under `pos`, or the reason it cannot be renamed.
--- `skipped` counts occurrences left alone because they might belong to another definition.
---@param bufnr integer
---@param pos integer[]
---@param new_name string
---@param cb fun(err: string?, locs: tsl.Location[]?, skipped: integer?)
function M.rename(bufnr, pos, new_name, cb)
  linked(bufnr, pos, function(occ, analysis, locs, idx)
    if not occ or not analysis or not locs then
      return cb('No symbol under the cursor')
    end
    local sym, pack = occ.sym, langs.get(analysis.lang)
    if new_name == sym.name then
      return cb('That is already its name')
    end
    if not new_name:find(pack.ident or '^[%a_\128-\255][%w_\128-\255]*$') then
      return cb(('"%s" is not a valid name'):format(new_name))
    end
    if (' ' .. (pack.keywords or '') .. ' '):find(' ' .. new_name .. ' ', 1, true) then
      return cb(('"%s" is a reserved word'):format(new_name))
    end

    local owners, edits, skipped = {}, {}, 0
    for _, loc in ipairs(locs) do
      if loc.def and loc.vis ~= 'extern' then
        owners[loc.vis == 'member' and (loc.file .. '\0' .. (loc.recv or '')) or loc.file] = true
      end
      if loc.weak then
        skipped = skipped + 1
      else
        edits[#edits + 1] = loc
      end
    end
    if next(owners) == nil then
      return cb(('No definition of "%s" found; not renaming'):format(sym.name))
    end
    local start_is_def = occ.def and sym.vis ~= 'extern'
    if not start_is_def and vim.tbl_count(owners) > 1 and not pack.merge_exports then
      return cb(('"%s" has %d possible definitions; rename it from its definition'):format(sym.name, vim.tbl_count(owners)))
    end

    if sym.vis ~= 'member' then
      -- ponytail: clash check by row overlap in this buffer; a per-reference scope lookup of the
      -- new name would be exact.
      local first, last = extent(sym)
      for _, other in ipairs(analysis.symbols) do
        if other.name == new_name and other.vis ~= 'member' then
          local ofirst, olast = extent(other)
          if ofirst <= last and first <= olast then
            return cb(('"%s" is already used in the same scope'):format(new_name))
          end
        end
      end
      if idx and sym.vis ~= 'local' and sym.vis ~= 'file' then
        local group = group_of(analysis.lang)
        for path, syms in pairs(idx.names[new_name] or {}) do
          for _, s in ipairs(syms) do
            if s.vis == 'export' and group_of(idx.files[path].lang) == group then
              return cb(('"%s" already exists in %s'):format(new_name, vim.fn.fnamemodify(path, ':~:.')))
            end
          end
        end
      end
    end

    cb(nil, edits, skipped)
  end)
end

---@class tsl.Call
---@field item tsl.Location the calling function (incoming) or the called one (outgoing)
---@field ranges tsl.Location[] where the calls are

--- Innermost function whose declaration covers `loc`, or a stand-in for the file itself.
---@param funcs tsl.Location[]
---@param loc tsl.Location
---@return tsl.Location
local function enclosing(funcs, loc)
  local best
  for _, f in ipairs(funcs) do
    local inside = f.range and f.range[1] <= loc.row and loc.row <= f.range[2] and not (f.row == loc.row and f.col == loc.col)
    if inside and (not best or f.range[1] >= best.range[1]) then
      best = f
    end
  end
  best = best or { name = vim.fs.basename(loc.file), kind = 'file', row = 0, col = 0, end_col = 0, range = { 0, 0 } }
  return vim.tbl_extend('force', best, { file = loc.file, bufnr = loc.bufnr })
end

local function is_function(kind)
  return kind == 'function' or kind == 'method'
end

--- Functions that use the symbol under `pos`, each with the places it does.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(calls: tsl.Call[])
function M.incoming_calls(bufnr, pos, cb)
  linked(bufnr, pos, function(_, analysis, locs, idx)
    local calls, by_key = {}, {}
    for _, loc in ipairs(locs or {}) do
      if not loc.def then
        local entry = idx and idx.files[loc.file]
        local from = enclosing(entry and entry.funcs or index.funcs(analysis), loc)
        local key = from.file .. ':' .. from.row .. ':' .. from.col
        if not by_key[key] then
          by_key[key] = { item = from, ranges = {} }
          calls[#calls + 1] = by_key[key]
        end
        table.insert(by_key[key].ranges, loc)
      end
    end
    cb(calls)
  end)
end

--- Functions used inside the function under `pos`, each with the places it is used.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(calls: tsl.Call[])
function M.outgoing_calls(bufnr, pos, cb)
  M.definition(bufnr, pos, function(defs)
    local fn = vim.iter(defs):find(function(loc)
      return is_function(loc.kind) and loc.range ~= nil
    end)
    if not fn then
      return cb({})
    end
    -- the body has to be analysed in full, so the defining file is loaded
    local buf = fn.bufnr or vim.fn.bufadd(fn.file)
    vim.fn.bufload(buf)
    local analysis = locals.get(buf)
    if not analysis then
      return cb({})
    end

    local by_sym, order = {}, {}
    for _, occ in ipairs(analysis.occs) do
      local inside = occ.row >= fn.range[1] and occ.row <= fn.range[2]
      if inside and not occ.def and (is_function(occ.sym.kind) or occ.sym.vis == 'extern' or occ.sym.vis == 'member') then
        if not by_sym[occ.sym] then
          by_sym[occ.sym] = {}
          order[#order + 1] = occ.sym
        end
        table.insert(by_sym[occ.sym], collect({}, fn.file, buf, { occ.sym }, function(o)
          return o == occ
        end)[1])
      end
    end

    local calls, pending = {}, #order
    if pending == 0 then
      return cb(calls)
    end
    for _, sym in ipairs(order) do
      local first = by_sym[sym][1]
      M.definition(buf, { first.row, first.col }, function(targets)
        local target = vim.iter(targets):find(function(loc)
          return is_function(loc.kind)
        end)
        if target then
          calls[#calls + 1] = { item = target, ranges = by_sym[sym] }
        end
        pending = pending - 1
        if pending == 0 then
          cb(calls)
        end
      end)
    end
  end)
end

--- Lines `first..last` (0-based, inclusive) of a file, from its buffer when loaded.
---@param file string
---@param bufnr integer?
---@param first integer
---@param last integer
---@return string[]
function M.read_lines(file, bufnr, first, last)
  if not bufnr then
    for _, buf in ipairs(api.nvim_list_bufs()) do
      if api.nvim_buf_is_loaded(buf) and index.path(buf) == file then
        bufnr = buf
        break
      end
    end
  end
  if bufnr then
    return api.nvim_buf_get_lines(bufnr, first, last + 1, false)
  end
  local ok, lines = pcall(vim.fn.readfile, file, '', last + 1)
  return ok and vim.list_slice(lines, first + 1, last + 1) or {}
end

local HOVER_LINES = 16

--- Source of the declaration of the symbol under `pos`, with the comment above it.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(hover: { lines: string[], filetype: string, loc: tsl.Location }?)
function M.hover(bufnr, pos, cb)
  M.definition(bufnr, pos, function(locs)
    local loc = locs[1]
    if not loc or not loc.range then
      return cb(nil)
    end
    local first, last = loc.range[1], loc.range[2]
    local lines = M.read_lines(loc.file, loc.bufnr, first, math.min(last, first + HOVER_LINES - 1))
    if #lines == 0 then
      return cb(nil)
    end
    if last - first >= HOVER_LINES then
      lines[#lines + 1] = '…'
    end
    local ft = loc.bufnr and vim.bo[loc.bufnr].filetype or vim.filetype.match({ filename = loc.file })
    cb({ lines = lines, filetype = ft or vim.bo[bufnr].filetype, loc = loc })
  end)
end

--- Definitions worth listing in an outline of the buffer, in source order.
---@param bufnr integer
---@return tsl.Location[]
function M.document(bufnr)
  local analysis = locals.get(bufnr)
  if not analysis then
    return {}
  end
  local syms = vim.tbl_filter(function(sym)
    local named = sym.kind ~= 'var' and sym.kind ~= 'import' and sym.kind ~= 'label'
    return sym.vis ~= 'extern' and sym.kind ~= 'parameter' and (named or sym.vis ~= 'local')
  end, analysis.symbols)
  return sorted(collect({}, index.path(bufnr), bufnr, syms, is_def), '')
end

local MAX_WORKSPACE_SYMBOLS = 1000

--- Exported and member definitions of the workspace whose name contains `query`.
---@param bufnr integer buffer that selects the workspace
---@param query string
---@param cb fun(locs: tsl.Location[])
function M.workspace(bufnr, query, cb)
  query = query:lower()
  local root = index.root(bufnr)
  if not root then
    return cb(vim.tbl_filter(function(loc)
      return loc.name:lower():find(query, 1, true) ~= nil
    end, M.document(bufnr)))
  end
  index.update(root, function(idx)
    local locs = {}
    for name, by_path in pairs(idx.names) do
      if name:lower():find(query, 1, true) then
        for path, syms in pairs(by_path) do
          collect(locs, path, nil, vim.tbl_filter(function(s)
            return s.vis ~= 'extern'
          end, syms), is_def)
        end
      end
    end
    cb(vim.list_slice(sorted(locs, ''), 1, MAX_WORKSPACE_SYMBOLS))
  end)
end

return M
