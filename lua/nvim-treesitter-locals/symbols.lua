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
---@field def? true
---@field decl? true
---@field range? integer[] {start_row, end_row} of the declaration (definitions only)

---@class tsl.Record a symbol and the file it lives in
---@field file string
---@field sym tsl.Symbol
---@field bufnr? integer

---@param rec tsl.Record
---@param occ tsl.Occ
---@return tsl.Location
local function location(rec, occ)
  return {
    file = rec.file,
    bufnr = rec.bufnr,
    row = occ.row,
    col = occ.col,
    end_col = occ.end_col,
    name = rec.sym.name,
    kind = rec.sym.kind,
    def = occ.def,
    decl = occ.decl,
    range = occ.range,
  }
end

--- Locations of `recs`, ordered by file (the origin's file first) and position, without duplicates.
---@param recs tsl.Record[]
---@param first string file listed first
---@param want fun(occ: tsl.Occ): boolean
---@return tsl.Location[]
local function locations(recs, first, want)
  local out, seen = {}, {}
  for _, rec in ipairs(recs) do
    for _, list in ipairs({ rec.sym.defs, rec.sym.refs }) do
      for _, occ in ipairs(list) do
        local key = rec.file .. ':' .. occ.row .. ':' .. occ.col
        if not seen[key] and want(occ) then
          seen[key] = true
          out[#out + 1] = location(rec, occ)
        end
      end
    end
  end
  table.sort(out, function(a, b)
    if a.file ~= b.file then
      return a.file == first or (b.file ~= first and a.file < b.file)
    elseif a.row ~= b.row then
      return a.row < b.row
    end
    return a.col < b.col
  end)
  return out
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

--- Every symbol in the workspace that is the same symbol as the one under `pos`.
--- `cb(occ, analysis, records, loose)`: `loose` holds further records that may define the symbol
--- but are too uncertain to rename or list as references.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(occ?: tsl.Occ, analysis?: tsl.Analysis, records?: tsl.Record[], loose?: tsl.Record[], idx?: tsl.Index)
local function linked(bufnr, pos, cb)
  local occ, analysis = origin(bufnr, pos)
  if not occ or not analysis then
    return cb(nil)
  end
  local sym = occ.sym
  local file = index.path(bufnr)
  local here = { { file = file, bufnr = bufnr, sym = sym } }
  local root = sym.vis ~= 'local' and sym.vis ~= 'file' and index.root(bufnr)
  -- an injected tree (script block, fenced code) is not part of the index
  if not root or analysis ~= locals.get(bufnr) then
    return cb(occ, analysis, here, {})
  end

  index.update(root, function(idx)
    local pack = langs.get(analysis.lang)
    local group = group_of(analysis.lang)
    local by_vis = { export = {}, extern = {}, member = {} }
    for path, syms in pairs(idx.names[sym.name] or {}) do
      if group_of(idx.files[path].lang) == group then
        for _, s in ipairs(syms) do
          table.insert(by_vis[s.vis], { file = path, sym = s, bufnr = path == file and bufnr or nil })
        end
      end
    end

    local recs, loose = {}, {}
    local function add(list, keep)
      for _, rec in ipairs(list) do
        if not keep or keep(rec) then
          recs[#recs + 1] = rec
        end
      end
    end
    local function undefined(rec)
      return #rec.sym.defs == 0
    end

    if sym.vis == 'member' then
      add(by_vis.member)
      if pack.qualified then
        -- `mod.name`: a member access that really names a top-level symbol of another file
        local defined = vim.iter(by_vis.member):any(function(rec)
          return not undefined(rec)
        end)
        if defined then
          loose = by_vis.export
        else
          add(by_vis.export)
          add(by_vis.extern)
        end
      end
    else
      add(by_vis.extern)
      add(by_vis.export, sym.vis == 'export' and not pack.merge_exports and function(rec)
        return rec.file == file
      end or nil)
      if pack.qualified then
        add(by_vis.member, undefined)
      end
    end
    if #recs == 0 then -- the buffer is not indexed (unsupported extension, outside the root)
      recs = here
    end
    cb(occ, analysis, recs, loose, idx)
  end)
end

--- Where the symbol under `pos` is defined. Real definitions win over declarations, and those
--- over imports.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.definition(bufnr, pos, cb)
  linked(bufnr, pos, function(occ, _, recs, loose)
    if not occ then
      return cb({})
    end
    local file = index.path(bufnr)
    local all = vim.list_extend(vim.list_extend({}, recs), loose)
    local tiers = { {}, {}, {} }
    for _, loc in ipairs(locations(all, file, function(o)
      return o.def == true
    end)) do
      table.insert(tiers[loc.kind == 'import' and 3 or loc.decl and 2 or 1], loc)
    end
    for _, tier in ipairs(tiers) do
      if #tier > 0 then
        return cb(tier)
      end
    end
    cb({})
  end)
end

--- Every occurrence of the symbol under `pos`, definitions included (`loc.def`).
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.references(bufnr, pos, cb)
  linked(bufnr, pos, function(occ, _, recs)
    cb(occ and locations(recs, index.path(bufnr), function()
      return true
    end) or {})
  end)
end

--- Occurrences of the symbol under `pos` in its own buffer.
---@param bufnr integer
---@param pos integer[]
---@return tsl.Location[]
function M.highlights(bufnr, pos)
  local occ = origin(bufnr, pos)
  if not occ then
    return {}
  end
  return locations({ { file = index.path(bufnr), bufnr = bufnr, sym = occ.sym } }, '', function()
    return true
  end)
end

--- The name under `pos`, if it is something rename can handle.
---@param bufnr integer
---@param pos integer[]
---@return tsl.Location?
function M.prepare_rename(bufnr, pos)
  local occ = origin(bufnr, pos)
  return occ and location({ file = index.path(bufnr), bufnr = bufnr, sym = occ.sym }, occ) or nil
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
---@param bufnr integer
---@param pos integer[]
---@param new_name string
---@param cb fun(err: string?, locs: tsl.Location[]?)
function M.rename(bufnr, pos, new_name, cb)
  linked(bufnr, pos, function(occ, analysis, recs, _, idx)
    if not occ or not analysis or not recs then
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
    local defined = vim.iter(recs):any(function(rec)
      return #rec.sym.defs > 0
    end)
    if not defined then
      return cb(('No definition of "%s" found; not renaming'):format(sym.name))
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

    cb(nil, locations(recs, index.path(bufnr), function()
      return true
    end))
  end)
end

--- Lines `first..last` (0-based, inclusive) of a file, from its buffer when loaded.
local function read_lines(file, bufnr, first, last)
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
    local lines = read_lines(loc.file, loc.bufnr, first, math.min(last, first + HOVER_LINES - 1))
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
  local recs = {}
  for _, sym in ipairs(analysis.symbols) do
    local named = sym.kind ~= 'var' and sym.kind ~= 'parameter' and sym.kind ~= 'import' and sym.kind ~= 'label'
    if sym.vis ~= 'extern' and (named or sym.vis ~= 'local') and sym.kind ~= 'parameter' then
      recs[#recs + 1] = { file = index.path(bufnr), bufnr = bufnr, sym = sym }
    end
  end
  return locations(recs, '', function(occ)
    return occ.def == true
  end)
end

local MAX_WORKSPACE_SYMBOLS = 1000

--- Exported and member definitions of the workspace whose name contains `query`.
---@param bufnr integer buffer that selects the workspace
---@param query string
---@param cb fun(locs: tsl.Location[])
function M.workspace(bufnr, query, cb)
  local root = index.root(bufnr)
  if not root then
    return cb(vim.tbl_filter(function(loc)
      return loc.name:lower():find(query:lower(), 1, true) ~= nil
    end, M.document(bufnr)))
  end
  index.update(root, function(idx)
    local recs = {}
    query = query:lower()
    for name, by_path in pairs(idx.names) do
      if name:lower():find(query, 1, true) then
        for path, syms in pairs(by_path) do
          for _, s in ipairs(syms) do
            if s.vis ~= 'extern' then
              recs[#recs + 1] = { file = path, sym = s }
            end
          end
        end
      end
    end
    local locs = locations(recs, '', function(occ)
      return occ.def == true
    end)
    cb(vim.list_slice(locs, 1, MAX_WORKSPACE_SYMBOLS))
  end)
end

return M
