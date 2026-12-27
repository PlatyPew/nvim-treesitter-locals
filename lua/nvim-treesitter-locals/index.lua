-- Workspace index: for every source file under a project root, the symbols other files can see
-- (exports, members) or that point outside the file (externs), with all their positions.
-- Built in the background, refreshed by mtime, overlaid with the contents of loaded buffers,
-- and persisted so a new session starts warm.

local api = vim.api
local uv = vim.uv
local ts = vim.treesitter
local locals = require('nvim-treesitter-locals.locals')

local M = {}

---@class tsl.FileEntry
---@field lang string
---@field syms tsl.Symbol[] occurrences carry no `sym` back-reference
---@field sec? integer mtime the entry was built from (absent: built from a modified buffer)
---@field nsec? integer
---@field size? integer
---@field tick? integer changedtick, when built from a loaded buffer

---@class tsl.Index
---@field root string
---@field files table<string, tsl.FileEntry> by absolute path
---@field names table<string, table<string, tsl.Symbol[]>> name -> path -> symbols

local VERSION = 1 -- bump when the stored shape or the analysis changes
local MAX_SIZE = 1024 * 1024 -- larger files are skipped (minified bundles, generated tables)
local MAX_FILES = 20000
local RECHECK_MS = 2000 -- how long a finished scan of the disk is trusted
local BUDGET_NS = 10e6 -- parsing time per event-loop turn

local indexes = {} ---@type table<string, tsl.Index>

local function config()
  local cfg = require('nvim-treesitter-locals').get_config().cross_file
  return cfg and (type(cfg) == 'table' and cfg or {}) or nil
end

--- Project root of a buffer, or nil when workspace features do not apply to it.
---@param bufnr integer
---@return string?
function M.root(bufnr)
  local cfg = config()
  local name = api.nvim_buf_get_name(bufnr)
  if not cfg or name == '' or vim.bo[bufnr].buftype ~= '' then
    return nil
  end
  local root
  for _, marker in ipairs(cfg.root_markers or { '.git', 'Makefile', 'compile_commands.json' }) do
    root = vim.fs.root(name, marker)
    if root then
      break
    end
  end
  root = uv.fs_realpath(root or vim.fs.dirname(name))
  -- never index a whole home directory or filesystem because a stray file was opened there
  if not root or root == '/' or root == uv.fs_realpath(uv.os_homedir()) then
    return nil
  end
  return root
end

--- Absolute, symlink-free path of a buffer's file ('' for unnamed buffers).
---@param bufnr integer
---@return string
function M.path(bufnr)
  local name = api.nvim_buf_get_name(bufnr)
  return name == '' and '' or uv.fs_realpath(name) or vim.fs.normalize(name)
end

local ext_lang = {} ---@type table<string, string|false>

--- Treesitter language of a file, when it has a parser and a locals query.
---@param path string
---@return string?
local function lang_of(path)
  local ext = path:match('%.([%w_+-]+)$')
  if not ext then
    return nil
  end
  local lang = ext_lang[ext]
  if lang == nil then
    local ft = vim.filetype.match({ filename = path })
    lang = ft and ts.language.get_lang(ft) or false
    if lang then
      local ok, usable = pcall(function()
        return ts.language.add(lang) and ts.query.get(lang, 'locals') ~= nil
      end)
      lang = ok and usable and lang or false
    end
    ext_lang[ext] = lang
  end
  return lang or nil
end

--- The workspace-relevant part of an analysis, detached from it.
---@param analysis tsl.Analysis
---@return tsl.Symbol[]
local function summarize(analysis)
  local function strip(list)
    local out = {}
    for i, o in ipairs(list) do
      out[i] = { row = o.row, col = o.col, end_col = o.end_col, def = o.def, decl = o.decl, range = o.range, recv = o.recv }
    end
    return out
  end
  local syms = {}
  for _, s in ipairs(analysis.symbols) do
    if s.vis ~= 'local' and s.vis ~= 'file' then
      syms[#syms + 1] = { name = s.name, kind = s.kind, vis = s.vis, defs = strip(s.defs), refs = strip(s.refs) }
    end
  end
  return syms
end

---@param index tsl.Index
---@param path string
---@param entry tsl.FileEntry?
local function set_file(index, path, entry)
  local old = index.files[path]
  if old then
    for _, s in ipairs(old.syms) do
      local by_path = index.names[s.name]
      if by_path then
        by_path[path] = nil
        if next(by_path) == nil then
          index.names[s.name] = nil
        end
      end
    end
  end
  index.files[path] = entry
  for _, s in ipairs(entry and entry.syms or {}) do
    local by_path = index.names[s.name]
    if not by_path then
      by_path = {}
      index.names[s.name] = by_path
    end
    by_path[path] = by_path[path] or {}
    table.insert(by_path[path], s)
  end
end

local function cache_file(root)
  return vim.fn.stdpath('cache') .. '/nvim-treesitter-locals/' .. vim.fn.sha256(root) .. '.idx'
end

-- ponytail: the disk cache needs LuaJIT's string.buffer; without it every session re-indexes.
local has_buffer, strbuf = pcall(require, 'string.buffer')

---@param index tsl.Index
local function save(index)
  if not has_buffer then
    return
  end
  local files = {}
  for path, entry in pairs(index.files) do
    if entry.sec then
      files[path] = { lang = entry.lang, syms = entry.syms, sec = entry.sec, nsec = entry.nsec, size = entry.size }
    end
  end
  local file = cache_file(index.root)
  vim.fn.mkdir(vim.fs.dirname(file), 'p')
  local f = io.open(file, 'wb')
  if f then
    f:write(strbuf.encode({ version = VERSION, root = index.root, files = files }))
    f:close()
  end
end

---@param root string
---@return tsl.Index
local function get(root)
  local index = indexes[root]
  if index then
    return index
  end
  index = { root = root, files = {}, names = {}, waiters = {} }
  indexes[root] = index
  local f = has_buffer and io.open(cache_file(root), 'rb')
  if f then
    local ok, data = pcall(strbuf.decode, f:read('*a'))
    f:close()
    if ok and type(data) == 'table' and data.version == VERSION and data.root == root then
      for path, entry in pairs(data.files) do
        set_file(index, path, entry)
      end
    end
  end
  return index
end

--- Source files of a project as paths relative to `root`: what git tracks or would track, else
--- what ripgrep would search, else a plain walk that skips hidden and dependency directories.
---@param root string
---@param cb fun(paths: string[])
local function list_files(root, cb)
  local cmds = {
    { 'git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard' },
    { 'rg', '--files', '--null', '--no-config' },
  }
  local function try(i)
    local cmd = cmds[i]
    if not cmd then
      local paths = {}
      local skip = function(name)
        return name:sub(1, 1) ~= '.' and name ~= 'node_modules'
      end
      for name, kind in vim.fs.dir(root, { depth = math.huge, skip = skip }) do
        if kind == 'file' then
          paths[#paths + 1] = name
        end
      end
      return cb(paths)
    end
    if vim.fn.executable(cmd[1]) ~= 1 then
      return try(i + 1)
    end
    vim.system(cmd, { cwd = root }, vim.schedule_wrap(function(res)
      if res.code ~= 0 or res.stdout == '' then
        return try(i + 1)
      end
      cb(vim.split(res.stdout, '\0', { plain = true, trimempty = true }))
    end))
  end
  try(1)
end

--- Loaded file buffers by absolute path.
---@return table<string, integer>
local function loaded_buffers()
  local bufs = {}
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' then
      local path = M.path(buf)
      if path ~= '' then
        bufs[path] = buf
      end
    end
  end
  return bufs
end

--- Loaded buffers win over the disk: they may hold unsaved changes.
---@param index tsl.Index
local function overlay_buffers(index)
  for path, buf in pairs(loaded_buffers()) do
    if vim.startswith(path, index.root .. '/') then
      local tick = api.nvim_buf_get_changedtick(buf)
      local entry = index.files[path]
      if not entry or entry.tick ~= tick then
        local analysis = locals.get(buf)
        if analysis then
          entry = { lang = analysis.lang, syms = summarize(analysis), tick = tick }
          local st = not vim.bo[buf].modified and uv.fs_stat(path)
          if st then
            entry.sec, entry.nsec, entry.size = st.mtime.sec, st.mtime.nsec, st.size
            index.dirty = true
          end
          set_file(index, path, entry)
        end
      end
    end
  end
end

---@param path string
---@param lang string
---@return tsl.Symbol[]
local function summarize_file(path, lang)
  local f = assert(io.open(path, 'rb'))
  local text = f:read('*a')
  f:close()
  local parser = ts.get_string_parser(text, lang)
  local analysis = locals.analyze(parser:parse()[1]:root(), text, lang)
  return analysis and summarize(analysis) or {}
end

--- Bring the index of `root` up to date, then call `cb` with it.
---@param root string
---@param cb fun(index: tsl.Index)
function M.update(root, cb)
  local index = get(root)
  index.waiters[#index.waiters + 1] = cb
  if index.updating then
    return
  end
  index.updating = true

  local function finish()
    overlay_buffers(index)
    index.updating = false
    if index.dirty then
      index.dirty = false
      save(index)
    end
    local waiters = index.waiters
    index.waiters = {}
    for _, waiter in ipairs(waiters) do
      waiter(index)
    end
  end

  if index.checked and uv.now() - index.checked < RECHECK_MS then
    return finish()
  end

  list_files(root, function(paths)
    local cfg = config() or {}
    local globs = {}
    for i, pattern in ipairs(cfg.file_patterns or {}) do
      globs[i] = vim.glob.to_lpeg(pattern)
    end
    local function wanted(rel)
      if #globs == 0 then
        return true
      end
      for _, glob in ipairs(globs) do
        if glob:match(rel) or glob:match(vim.fs.basename(rel)) then
          return true
        end
      end
      return false
    end

    local buffers = loaded_buffers()
    local seen, count, queue = {}, 0, {}
    for _, rel in ipairs(paths) do
      local lang = wanted(rel) and lang_of(rel)
      local path = root .. '/' .. rel
      local st = lang and uv.fs_stat(path)
      if st and st.type == 'file' and st.size <= MAX_SIZE then
        if count == MAX_FILES then
          vim.notify_once(('nvim-treesitter-locals: only the first %d files of %s are indexed'):format(MAX_FILES, root), vim.log.levels.WARN)
          break
        end
        count = count + 1
        seen[path] = true
        local e = index.files[path]
        local fresh = e and e.lang == lang and e.sec == st.mtime.sec and e.nsec == st.mtime.nsec and e.size == st.size
        if not fresh and not buffers[path] then
          queue[#queue + 1] = { path, lang, st }
        end
      end
    end
    for path in pairs(index.files) do
      if not seen[path] and not buffers[path] then
        set_file(index, path, nil)
        index.dirty = true
      end
    end

    -- ponytail: parsing runs on the main loop in short slices; move cold builds to child nvim
    -- processes if first-use latency on very large trees matters.
    local i = 1
    local function step()
      local started = uv.hrtime()
      while i <= #queue and uv.hrtime() - started < BUDGET_NS do
        local path, lang, st = unpack(queue[i])
        i = i + 1
        local ok, syms = pcall(summarize_file, path, lang)
        set_file(index, path, { lang = lang, syms = ok and syms or {}, sec = st.mtime.sec, nsec = st.mtime.nsec, size = st.size })
        index.dirty = true
      end
      if i <= #queue then
        vim.schedule(step)
      else
        index.checked = uv.now()
        finish()
      end
    end
    step()
  end)
end

--- Forget the index of `root`, or every index, in memory and on disk.
---@param root? string
function M.clear(root)
  if root then
    indexes[root] = nil
    vim.fn.delete(cache_file(root))
  else
    indexes = {}
    vim.fn.delete(vim.fn.stdpath('cache') .. '/nvim-treesitter-locals', 'rf')
  end
end

--- Rebuild the index of `root` from scratch.
---@param root string
---@param cb? fun(index: tsl.Index)
function M.rebuild(root, cb)
  M.clear(root)
  M.update(root, cb or function() end)
end

return M
