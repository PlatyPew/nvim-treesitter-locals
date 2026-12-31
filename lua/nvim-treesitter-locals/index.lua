-- Workspace index: for every source file under a project root, the symbols other files can see
-- (exports, members) or that point outside the file (externs), with all their positions.
-- Built in the background, refreshed by mtime, overlaid with the contents of loaded buffers,
-- and persisted so a new session starts warm.

local api = vim.api
local uv = vim.uv
local ts = vim.treesitter
local locals = require('nvim-treesitter-locals.locals')
local langs = require('nvim-treesitter-locals.lang')

local M = {}

---@class tsl.FileEntry
---@field lang string
---@field names (string|integer|tsl.Symbol[])[] each name, followed by its symbols or where they are in `pack`
---@field owners string[] owners of the members it defines
---@field funcs tsl.Location[]|integer every function definition (see M.funcs), or where they are in `pack`
---@field pack? string encoded lists of symbols and functions, decoded when they are asked for
---@field imports tsl.Import[]
---@field exports? table<string, true> see tsl.Analysis
---@field bases table<string, tsl.Bases>
---@field spaces? tsl.Space[] see tsl.Analysis
---@field sec? integer mtime the entry was built from (absent: built from a buffer)
---@field nsec? integer
---@field size? integer
---@field tick? integer changedtick, when built from a loaded buffer
---@field buf? integer that buffer: another one of the same file may be at the same tick

---@class tsl.Index
---@field root string
---@field files table<string, tsl.FileEntry> by absolute path
---@field names table<string, table<string, tsl.Symbol[]|integer>> name -> path -> symbols (see M.at)
---@field owners table<string, table<string, true>> owner of members -> paths that define some
---@field cpp? boolean its `.h` files are taken for C++; nil: not known yet
---@field manifests? string[] every package.json, but for those of installed packages
---@field unread table<string, integer> language without a usable parser -> number of its files
---@field cache? { text: string, at: integer } the stored index, while entries are left in it, and where the next one starts
---@field unpacking? vim.SystemObj has the stored index soon
---@field unpacked? fun() called when that is done
---@field stored? boolean what is on disk is all of it that can be stored
---@field used? integer when it was last asked for
---@field freed? boolean its files are to be loaded again (see M.release)
---@field under? tsl.Index the one that this one stands in for, see M.with
---@field spaces? tsl.Spaces the last one, see spaces.lua
---@field links table what symbols.lua and spaces.lua found out about names, until a file changes
---@field at? fun(path: string): string where a path of the project is on disk, when files are thought moved

M.STD = langs.set('std core alloc') -- the crates that come with Rust
local VERSION = 30 -- bump when the stored shape or the analysis changes
local MAX_SIZE = 1024 * 1024 -- larger files are skipped (minified bundles, generated tables)
-- What runs unasked leaves larger buffers alone: to analyze this much takes 0.3 to 1.4 s, after every change.
local MAX_UNASKED = 512 * 1024
local MAX_FILES = 20000
local RECHECK_MS = 2000 -- how long a finished scan of the disk is trusted
local MAX_AGE = 90 * 24 * 60 * 60 -- seconds a stored index is kept without being used
local BUDGET_NS = 10e6 -- working time per event-loop turn
local MAX_WORKERS = 4
local WORKER_SIZE = 256 * 1024 -- text that is worth a process of its own
local WORKER_MS = 5 * 60 * 1000 -- by then it hangs
local PACK_MS = 10 * 1000 -- as much, for a program that packs or unpacks the stored index
local IDLE_MS = 10 * 60 * 1000 -- an index is kept for this long when nobody needs it
local PACKERS = { { 'zstd', '\40\181\47\253' }, { 'gzip', '\31\139' } } -- best first, with what their files start with

-- What JSON does not know and tsconfig.json may have: a BOM, comments, commas before a closing
-- bracket. Strings are matched whole, `"@/*"` opens no comment.
local JSONC
do
  local P, S = vim.lpeg.P, vim.lpeg.S
  local text = P('"') * (P('\\') * 1 + (1 - S('"\\'))) ^ 0 * '"'
  local comment = P('//') * (1 - S('\r\n')) ^ 0 + P('/*') * (1 - P('*/')) ^ 0 * '*/'
  local comma = P(',') * #((comment + S(' \t\r\n')) ^ 0 * S(']}'))
  JSONC = vim.lpeg.Cs((P('\239\187\191') / '') ^ -1 * (text + (comment + comma) / '' + 1) ^ 0)
end

local DAMAGED = 'the stored index was damaged, try again'
local indexes = {} ---@type table<string, tsl.Index>
local set_file ---@type fun(index: tsl.Index, path: string, entry: tsl.FileEntry?)
local modules_of ---@type fun(index: tsl.Index): table

--- Call `work` until it returns false, in slices that let Neovim do other things in between, then `done`.
---@param work fun(): boolean? moves on before it can fail: an error skips what it was at
---@param done fun()
function M.sliced(work, done)
  local started = uv.hrtime()
  repeat
    local ok, more = pcall(work)
    if not ok then
      vim.notify_once('nvim-treesitter-locals: ' .. tostring(more), vim.log.levels.ERROR)
    elseif not more then
      return done()
    end
  until uv.hrtime() - started >= BUDGET_NS
  vim.defer_fn(
    function() -- not vim.schedule(): vim.wait() would run every slice before it looks at the time
      M.sliced(work, done)
    end,
    0
  )
end

local function config()
  local cfg = require('nvim-treesitter-locals').get_config().cross_file
  return cfg and (type(cfg) == 'table' and cfg or {}) or nil
end

--- Project root of a buffer or path, or nil when workspace features do not apply to it.
---@param source integer|string buffer, or the absolute path of a file or folder that need not exist
---@return string?
function M.root(source)
  local cfg = config()
  local name = type(source) == 'string' and source or api.nvim_buf_get_name(source)
  if not cfg or name == '' or name ~= source and vim.bo[source].buftype ~= '' then
    return nil
  end
  local root
  for _, marker in ipairs(cfg.root_markers or { '.git', 'Makefile', 'compile_commands.json' }) do
    root = vim.fs.root(vim.fs.dirname(name), marker) -- (a folder is not its own project)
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

--- Absolute, symlink-free path of a buffer's file ('' for unnamed buffers and those that are gone).
---@param bufnr integer
---@return string
function M.path(bufnr)
  local name = api.nvim_buf_is_valid(bufnr) and api.nvim_buf_get_name(bufnr) or ''
  return name == '' and '' or uv.fs_realpath(name) or vim.fs.normalize(name)
end

local ext_lang = {} ---@type table<string, string|false>
local unusable = {} ---@type table<string, boolean> languages

--- Whether a language has a parser and a locals query.
local function usable(lang)
  local ok, res = pcall(function()
    return ts.language.add(lang) and langs.locals(lang) ~= nil
  end)
  return ok and res
end

--- Treesitter language of a file, when it has a parser and a locals query.
---@param path string
---@param cpp? boolean the project has C++ files, so its `.h` files are taken for C++ too
---@param known? string when it is this one it need not be usable, and nothing is loaded to find out
---@return string? lang
---@return string? unusable the language, when it lacks one of them
local function lang_of(path, cpp, known)
  local ext = path:match('%.([%w_+-]+)$')
  if not ext then
    return nil
  elseif cpp and ext == 'h' then
    return lang_of('x.hpp', nil, known) or lang_of('x.h', nil, known)
  end
  local lang = ext_lang[ext]
  if lang == nil then
    local ft = vim.filetype.match({ filename = path })
    lang = ft and ts.language.get_lang(ft) or false
    ext_lang[ext] = lang
  end
  if lang and lang ~= known and unusable[lang] == nil then
    unusable[lang] = not usable(lang)
  end
  if lang ~= known and ext == 'h' and (not lang or unusable[lang]) and usable('c') then
    lang = 'c' -- Neovim before 0.13 takes every `.h` file for C++ by its name, and brings a parser for C only
    ext_lang[ext] = lang
  end
  if lang ~= known and unusable[lang] then
    return nil, lang
  end
  return lang or nil
end

--- The language of a buffer with a `.h` file: C++ in a C++ project, although Neovim, which reads the
--- first lines only, may take it for C. nil for every other buffer.
---@param bufnr integer
---@return string?
function M.header_lang(bufnr)
  local ft = vim.bo[bufnr].filetype
  if (ft ~= 'c' and ft ~= 'cpp') or not api.nvim_buf_get_name(bufnr):find('%.h$') then
    return nil
  end
  local root = ft == 'c' and M.root(bufnr)
  local cpp = ft == 'cpp' or root and indexes[root] and indexes[root].cpp
  return cpp and usable('cpp') and 'cpp' or usable('c') and 'c' or nil
end

--- Whether the project has to be looked at before `header_lang` can tell.
---@param bufnr integer
function M.undecided(bufnr)
  local root = M.header_lang(bufnr) == 'c' and vim.bo[bufnr].filetype == 'c' and M.root(bufnr)
  return root and not (indexes[root] and indexes[root].cpp ~= nil) and usable('cpp') or false
end

--- A parser was loaded: look again at the files that had none.
function M.recheck()
  ext_lang, unusable = {}, {}
  for _, index in pairs(indexes) do
    index.checked = nil
  end
end

local TYPES = langs.set('class type interface enum')

--- Every function definition of an analysis, constructors (see tsl.RefRule.range) and file-private
--- ones included: what encloses a call. Types that are private to the file are there as well, without a
--- `range`, for a search by name (see M.private).
---@param analysis tsl.Analysis
---@return tsl.Location[] without `file`
function M.funcs(analysis)
  local funcs = {}
  for _, s in ipairs(analysis.symbols) do
    for _, o in ipairs(s.defs) do
      local kind = o.kind or s.kind
      local fn, private = kind == 'function' or kind == 'method', s.vis == 'file' or nil
      if fn or private and TYPES[kind] then
        funcs[#funcs + 1] = {
          name = s.name,
          kind = kind,
          row = o.row,
          col = o.col,
          end_col = o.end_col,
          range = fn and o.range or nil,
          private = private,
        }
      end
    end
    for _, o in ipairs(s.refs) do
      if o.range then
        funcs[#funcs + 1] = {
          name = s.name,
          kind = 'method',
          row = o.row,
          col = o.col,
          end_col = o.end_col,
          range = o.range,
        }
      end
    end
  end
  return funcs
end

--- Whether other files may see a symbol, or it something in them.
---@param sym tsl.Symbol
---@param path string
---@param lang string
function M.shared(sym, path, lang)
  if sym.vis == 'file' then -- `static` in a C header: the files that include it do
    return langs.get(lang).merge_exports == true and path:find('%.[hH][%w+]*$') ~= nil
  end
  return sym.vis ~= 'local' and not (sym.ns and sym.ns:find('@')) -- see tsl.DefRule.ns
end

local KEPT = {
  'row',
  'col',
  'end_col',
  'def',
  'decl',
  'range',
  'kind',
  'recv',
  'own',
  'at',
  'via',
  'deep',
  'imp',
  'self',
  'lex',
  'short',
  'private',
  'embed',
  'ns',
  'dot',
  'loose',
  'virtual',
  'sets',
  'top',
}

--- The index entry for an analysis: its workspace-relevant part, detached from it.
---@param analysis tsl.Analysis
---@param path string
---@param attached? boolean for one request only: nothing is copied
---@return tsl.FileEntry
function M.entry(analysis, path, attached)
  local function strip(list)
    local out = {}
    if attached then
      return list
    end
    for i, o in ipairs(list) do
      local occ = {}
      for _, field in ipairs(KEPT) do
        occ[field] = o[field]
      end
      out[i] = occ
    end
    return out
  end
  local names, lists, owners, owns = {}, {}, {}, {}
  for _, s in ipairs(analysis.symbols) do
    local aliased = s.imports
      and vim.iter(s.imports):any(function(i)
        return analysis.imports[i].item ~= nil -- `local f = require('m').g`: a use of `f` is one of `g`
      end)
    if aliased or M.shared(s, path, analysis.lang) then
      if not lists[s.name] then
        lists[s.name] = {}
        vim.list_extend(names, { s.name, lists[s.name] })
      end
      table.insert(lists[s.name], {
        name = s.name,
        kind = s.kind,
        vis = s.vis,
        ns = s.ns,
        module = s.module,
        scope = s.scope,
        imports = s.imports,
        defs = strip(s.defs),
        refs = strip(vim.list_extend(vim.list_slice(s.refs), s.keys or {})),
      })
      for _, def in ipairs(s.vis == 'member' and s.defs or {}) do
        if def.recv and not owns[def.recv] then
          owns[def.recv] = true
          owners[#owners + 1] = def.recv
        end
      end
    end
  end
  return {
    lang = analysis.lang,
    names = names,
    owners = owners,
    funcs = attached and {} or M.funcs(analysis),
    imports = analysis.imports,
    exports = analysis.exports,
    bases = analysis.bases,
    spaces = analysis.spaces,
  }
end

--- An index of nothing but one file, for buffers outside of a workspace.
---@param analysis tsl.Analysis
---@param path string
---@return tsl.Index
function M.single(analysis, path)
  local index = analysis.single
  if index and index.files[path] then
    return index
  end
  index = { root = vim.fs.dirname(path), files = {}, names = {}, owners = {}, links = {} }
  set_file(index, path, M.entry(analysis, path))
  analysis.single = index
  return index
end

--- `index` with `analysis` in place of what it says about `path`, for one request; `index` stays as it is.
---@param index tsl.Index
---@param path string
---@param analysis tsl.Analysis
---@return tsl.Index
function M.with(index, path, analysis)
  modules_of(index) -- (they depend on nothing but the paths)
  local entry = M.entry(analysis, path, true)
  local syms, owns = {}, {}
  for i = 1, #entry.names, 2 do
    syms[entry.names[i]] = entry.names[i + 1]
  end
  for _, owner in ipairs(entry.owners) do
    owns[owner] = true
  end
  local files = {}
  for other, old in pairs(index.files) do
    files[other] = old
  end
  files[path] = entry
  local function by_path(all, own)
    return setmetatable({}, {
      __index = function(names, name)
        local old, new = all[name], own[name]
        if not new and not (old and old[path]) then
          return old
        end
        local out = {}
        for other, at in pairs(old or {}) do
          out[other] = other ~= path and at or nil
        end
        out[path] = new
        names[name] = out
        return out
      end,
    })
  end
  return setmetatable({
    files = files,
    names = by_path(index.names, syms),
    owners = by_path(index.owners, owns),
    under = index,
    resolved = {},
    links = {},
  }, { __index = index })
end

---@param index tsl.Index
---@param path string
---@param entry tsl.FileEntry?
function set_file(index, path, entry)
  local old = index.files[path]
  if old then
    for i = 1, #old.names, 2 do
      local by_path = index.names[old.names[i]]
      by_path[path] = nil
      if next(by_path) == nil then
        index.names[old.names[i]] = nil
      end
    end
    for _, owner in ipairs(old.owners) do
      index.owners[owner][path] = nil
    end
  end
  index.files[path] = entry
  if not (old and entry) then
    index.modules = nil
  end
  index.resolved, index.links = nil, {}
  local names = entry and entry.names or {}
  for i = 1, #names, 2 do
    local by_path = index.names[names[i]]
    if by_path then
      by_path[path] = names[i + 1]
    else
      index.names[names[i]] = { [path] = names[i + 1] }
    end
  end
  for _, owner in ipairs(entry and entry.owners or {}) do
    index.owners[owner] = index.owners[owner] or {}
    index.owners[owner][path] = true
  end
end

--- What tells one version of a file from the next; '' when there is no such file.
---@param path string
---@return string
local function stamp(path)
  local st = uv.fs_stat(path)
  return st and st.type == 'file' and ('%d.%d.%d'):format(st.mtime.sec, st.mtime.nsec, st.size)
    or ''
end
M.stamp = stamp

--- Whether the text of a file is still the one that its entry was made from.
---@param index tsl.Index
---@param path string
---@return boolean
function M.current(index, path)
  local entry = index.files[path]
  if entry and entry.buf then
    return api.nvim_buf_is_loaded(entry.buf)
      and api.nvim_buf_get_changedtick(entry.buf) == entry.tick
  end
  return entry ~= nil
    and entry.sec ~= nil
    and stamp(path) == ('%d.%d.%d'):format(entry.sec, entry.nsec, entry.size)
end

local function cache_file(root)
  return vim.fn.stdpath('cache') .. '/nvim-treesitter-locals/' .. vim.fn.sha256(root) .. '.idx'
end

local swept = false -- once per session

--- Delete the stored indexes nobody has used for long, and what is left of writes that were cut short.
---@param dir string
local function sweep(dir)
  uv.fs_scandir(dir, function(_, entries)
    local name = entries and uv.fs_scandir_next(entries)
    while name do
      local path, hash, rest = dir .. '/' .. name, name:match('^([%da-f]+)%.idx(.*)$')
      if hash and #hash == 64 and (rest == '' or rest:find('^%.%d+%.part$')) then
        uv.fs_lstat(path, function(_, st) -- (a link is not ours)
          if st and st.type == 'file' and os.time() - st.mtime.sec > MAX_AGE then
            -- (when another Neovim takes it up right now, that one has read it, or reads the project again)
            uv.fs_unlink(path, function() end)
          end
        end)
      end
      name = uv.fs_scandir_next(entries)
    end
  end)
end

--- Note that a stored index is in use: it may never change, and so not be written again.
---@param file string
local function touch(file)
  local dir, now = vim.fs.dirname(file), os.time()
  uv.fs_utime(file, now, now, function() -- (or there is none yet)
    if not swept then
      swept = true
      sweep(dir)
    end
  end)
end

-- ponytail: the disk cache needs LuaJIT's string.buffer; without it every session re-indexes.
local has_buffer, strbuf = pcall(require, 'string.buffer')

-- Field names, stored as numbers. A change here needs a new VERSION, too.
local CODEC = {
  dict = vim.list_extend({
    'names',
    'owners',
    'pack',
    'lang',
    'funcs',
    'imports',
    'exports',
    'bases',
    'sec',
    'nsec',
    'size',
    'name',
    'vis',
    'module',
    'scope',
    'defs',
    'refs',
    'path',
    'item',
    'alias',
    'star',
    'tail',
    'as',
    'pos',
    'path_pos',
    'angled',
    'spaces',
  }, KEPT),
}

---@return string
function M.encode(value)
  return strbuf.new(CODEC):encode(value):tostring()
end

local coder = has_buffer and strbuf.new(CODEC)

--- Whether a file defines an export or member with these symbols of one name, or embeds a type (see
--- tsl.RefRule.embed).
---@param syms tsl.Symbol[]|integer where they are in `pack`: negative when not
local function defines(syms)
  if type(syms) == 'number' then
    return syms > 0
  end
  for _, s in ipairs(syms) do
    if #s.defs > 0 and (s.vis == 'export' or s.vis == 'member') then
      return true
    end
    for _, occ in ipairs(s.refs) do
      if occ.embed then
        return true
      end
    end
  end
  return false
end

--- Turn the symbols and functions of an entry into a string. They take ten times the memory as tables, and
--- most are never looked at. The place of a name is negative when `defines` is false for it.
---@param entry tsl.FileEntry
---@return tsl.FileEntry entry
function M.pack(entry)
  if not has_buffer or entry.pack then
    return entry
  end
  coder:reset()
  for i = 1, #entry.names, 2 do
    local syms, at = entry.names[i + 1], #coder + 1
    local sign = defines(syms) and 1 or -1
    for _, s in ipairs(syms) do
      s.name = nil
    end
    coder:encode(syms)
    entry.names[i + 1] = sign * at
  end
  local at = #coder + 1
  coder:encode(entry.funcs)
  entry.funcs, entry.pack = at, coder:get()
  return entry
end

local function decode_at(entry, at)
  return coder:set(entry.pack):skip(math.abs(at) - 1):decode()
end

local function unpack_at(entry, at)
  local ok, list = pcall(decode_at, entry, at)
  if not ok or type(list) ~= 'table' then
    entry.sec = nil -- the stored index was damaged: the next scan reads the file again
    error(DAMAGED, 0)
  end
  return list
end

--- The symbols called `name` in a file: the same tables each time, as long as the file does not change.
---@param index tsl.Index
---@param path string
---@param name string
---@return tsl.Symbol[]?
function M.at(index, path, name)
  local by_path = index.names[name]
  local syms = by_path and by_path[path]
  if type(syms) == 'number' and index.under then
    syms = M.at(index.under, path, name)
    by_path[path] = syms
  elseif type(syms) == 'number' then
    syms = unpack_at(index.files[path], syms)
    for _, s in ipairs(syms) do
      s.name = name
    end
    by_path[path] = syms
  end
  return syms
end

--- The symbols called `name` by path, for a loop.
---@param defined? true|string leave out files that define no such export or member, but for this one
---@return fun(): string?, tsl.Symbol[]?
function M.each(index, name, defined)
  local by_path, path, at = index.names[name] or {}, nil, nil
  return function()
    repeat
      path, at = next(by_path, path)
    until not path or not defined or path == defined or defines(at)
    return path, path and M.at(index, path, name)
  end
end

--- Whether more than `max` files define an export or member called `name`.
---@param index tsl.Index
---@param name string
---@param max integer
function M.common(index, name, max)
  for _, at in pairs(index.names[name] or {}) do
    if defines(at) then
      max = max - 1
    end
    if max < 0 then
      return true
    end
  end
  return false
end

--- All symbols of a file.
---@return tsl.Symbol[]
function M.syms(index, path)
  local out, names = {}, index.files[path].names
  for i = 1, #names, 2 do
    vim.list_extend(out, M.at(index, path, names[i]))
  end
  return out
end

--- The functions of a file (see M.funcs).
---@param entry tsl.FileEntry
---@return tsl.Location[]
function M.funcs_of(entry)
  local funcs = entry.funcs
  return type(funcs) == 'number' and unpack_at(entry, funcs) or funcs
end

--- The functions and types private to a file, when the name of one may contain `query`, which is in lower case.
---@param entry tsl.FileEntry
---@param query string
---@return tsl.Location[]
function M.private(entry, query)
  if entry.pack and not entry.pack:sub(entry.funcs):lower():find(query, 1, true) then
    return {} -- (most files; the names stand in there as they are)
  end
  return vim.tbl_filter(function(loc)
    return loc.private
  end, M.funcs_of(entry))
end

--- Store the entries that were read from the disk: a header, then a record of path and entry for each,
--- all with their length in front.
---@param index tsl.Index
local function save(index)
  if not has_buffer or index.saving or not index.dirty then
    return
  end
  index.saving, index.dirty, index.stored = true, false, false
  local paths, i = vim.tbl_keys(index.files), 0
  local out, record = strbuf.new(), strbuf.new(CODEC)
  local function put()
    out:put(#record, '\n', record)
  end
  record:encode({ version = VERSION, root = index.root, cpp = index.cpp })
  put()
  M.sliced(function()
    i = i + 1
    local entry = index.files[paths[i]] -- as it is now: a record is right on its own
    if entry and entry.sec then
      record:reset():encode(paths[i]):encode(entry)
      put()
    end
    return i < #paths
  end, function()
    local plain = out:tostring()
    out:free()
    local function packed(res)
      if indexes[index.root] ~= index then -- cleared since: another one may be writing by now
        return
      end
      local text = res.code == 0 and res.signal == 0 and res.stdout or plain -- (killed, it has code 0, too)
      local file = cache_file(index.root)
      -- (quitting during this write leaves the file behind, until `sweep` finds it)
      local part = ('%s.%d.part'):format(file, uv.os_getpid())
      pcall(vim.fn.mkdir, vim.fs.dirname(file), 'p') -- (without it, opening fails below)
      local fd = uv.fs_open(part, 'w', 420) -- 0644
      if not fd then
        index.saving = false
        return
      end
      uv.fs_write(
        fd,
        text,
        -1,
        vim.schedule_wrap(function(_, size)
          uv.fs_close(fd)
          local current = indexes[index.root] == index -- else it was cleared
          index.stored = current and size == #text and uv.fs_rename(part, file) or false
          if not index.stored then
            uv.fs_unlink(part)
          end
          index.saving = false
          if current and not index.updating then -- (else it is saved when that is done)
            save(index)
          end
        end)
      )
    end
    for _, packer in ipairs(PACKERS) do
      if vim.fn.executable(packer[1]) == 1 then
        if
          not pcall(
            vim.system,
            { packer[1], '-1', '-c' },
            { stdin = plain, timeout = PACK_MS },
            vim.schedule_wrap(packed)
          )
        then
          packed({})
        end
        return
      end
    end
    packed({})
  end)
end

---@param cache { text: string, at: integer }
---@return string.buffer
local function read_record(cache)
  local size, start = cache.text:match('^(%d+)\n()', cache.at)
  cache.at = start + size
  return strbuf.new(CODEC):set(cache.text:sub(start, cache.at - 1))
end

--- Load the next entry of the stored index.
---@param index tsl.Index
---@return boolean? more
local function load_next(index)
  local ok, path, entry = pcall(function()
    local record = read_record(index.cache)
    return record:decode(), record:decode()
  end)
  if ok then
    set_file(index, path, entry)
  else -- at its end
    index.cache = nil
  end
  return ok
end

--- Take the stored index when it is one of this version.
---@param index tsl.Index
---@param text string
local function open(index, text)
  local cache = { text = text, at = 1 }
  local ok, header = pcall(function()
    return read_record(cache):decode()
  end)
  if ok and type(header) == 'table' and header.version == VERSION and header.root == index.root then
    index.cpp, index.cache, index.stored = header.cpp, cache, true
  end
end

--- Take what the program made of the stored index: nothing when it failed.
---@param index tsl.Index
---@param res vim.SystemCompleted
local function unpacked(index, res)
  if index.unpacking then -- else M.files() was here first
    index.unpacking = nil
    open(index, res.code == 0 and res.stdout or '')
  end
end

local watching = false

--- Look now and then whether an index can be freed, as long as there is one.
local function watch()
  if not watching then
    watching = true
    vim.defer_fn(function()
      watching = false
      if M.release() then
        watch()
      end
    end, IDLE_MS)
  end
end

--- The index of a project, whose stored entries may still have to be loaded.
---@param root string
---@return tsl.Index
local function get(root)
  local index = indexes[root]
  if index and not index.freed then
    index.used = uv.now()
    return index
  end
  index = index
    or { root = root, files = {}, names = {}, owners = {}, links = {}, unread = {}, waiters = {} }
  indexes[root], index.used, index.freed = index, uv.now(), nil
  watch()
  local file = cache_file(root)
  local f = has_buffer and io.open(file, 'rb')
  local text = f and f:read('*a')
  touch(file)
  if f then
    f:close()
  end
  -- ponytail: before Neovim 0.13 a hanging program whose child holds the pipes is waited for until that ends.
  for _, packer in ipairs(text and PACKERS or {}) do
    if vim.startswith(text, packer[2]) then
      local ok, job = pcall(
        vim.system,
        { packer[1], '-dc' },
        { stdin = text, timeout = PACK_MS },
        vim.schedule_wrap(function(res)
          unpacked(index, res)
          if index.unpacked then
            index.unpacked()
            index.unpacked = nil
          end
        end)
      )
      index.unpacking = ok and job or nil
      return index
    end
  end
  if text then
    open(index, text)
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
      local entries = vim.fs.dir(root, { depth = math.huge, skip = skip })
      return M.sliced(function()
        local name, kind = entries()
        if kind == 'file' then
          paths[#paths + 1] = name
        end
        return name ~= nil
      end, function()
        cb(paths)
      end)
    end
    if vim.fn.executable(cmd[1]) ~= 1 then
      return try(i + 1)
    end
    local ok = pcall(
      vim.system,
      cmd,
      { cwd = root },
      vim.schedule_wrap(function(res)
        if res.code ~= 0 or res.stdout == '' then
          return try(i + 1)
        end
        cb(vim.split(res.stdout, '\0', { plain = true, trimempty = true }))
      end)
    )
    if not ok then -- the folder is gone
      try(i + 1)
    end
  end
  try(1)
end

--- Whether a buffer is too large to be analyzed when the user did not ask for anything.
---@param bufnr integer
---@return boolean
function M.large(bufnr)
  return api.nvim_buf_is_loaded(bufnr)
    and api.nvim_buf_get_offset(bufnr, api.nvim_buf_line_count(bufnr)) > MAX_UNASKED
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

--- Whether a buffer of the project has only us to answer for it.
---@param index tsl.Index
local function needed(index)
  local lsp = require('nvim-treesitter-locals.lsp')
  for path, buf in pairs(loaded_buffers()) do
    if index.files[path] and not lsp.has_server(buf, 'textDocument/definition') then
      return true
    end
  end
  return false
end

--- Free the memory of the indexes that were not used for a while and that nobody needs.
---@return boolean left there are others
function M.release()
  local left, freed = false, false
  for root, index in pairs(indexes) do
    if index.freed then
      -- nothing to free
    elseif
      index.updating
      or index.dirty
      or not index.stored
      or uv.now() - index.used < IDLE_MS
      or needed(index)
    then
      left = true
    else
      -- Remember which files there are, for when their folder is renamed: those read from a buffer are not
      -- stored, and another Neovim may have replaced or deleted the stored index.
      local files, empty = {}, {}
      for path, entry in pairs(index.files) do
        local lang = entry.lang
        empty[lang] = empty[lang]
          or { lang = lang, names = {}, owners = {}, funcs = {}, imports = {}, bases = {} }
        files[path] = empty[lang]
      end
      -- (a new table: a request may still read the old one)
      indexes[root] = {
        root = root,
        files = files,
        names = {},
        owners = {},
        links = {},
        unread = {},
        waiters = {},
        cpp = index.cpp,
        freed = true,
      }
      freed = true
    end
  end
  if freed then
    if jit then
      jit.flush() -- compiled code keeps the tables it was made for; what is needed is compiled again
    end
    -- Lua may not look for garbage for long when little happens. The first cycle may be past the index.
    local cycles = 0
    M.sliced(function()
      cycles = cycles + (collectgarbage('step') and 1 or 0)
      return cycles < 2
    end, function() end)
  end
  return left
end

--- Give a file the entry of its buffer.
---@return boolean done false for a buffer that cannot be analyzed
local function overlay(index, path, buf)
  local ok, analysis = pcall(locals.get, buf)
  if ok and analysis then
    local entry = M.entry(analysis, path)
    entry.buf, entry.tick = buf, api.nvim_buf_get_changedtick(buf)
    set_file(index, path, entry)
  end
  return ok and analysis ~= nil
end

--- The index a buffer is in when that was up to date once, with this buffer as it is now but the rest as it
--- was then. nil when there is none: nothing is read or started.
---@param buf integer
---@param path string file of the buffer
---@return tsl.Index?
function M.loaded(buf, path)
  local index
  for _, other in pairs(indexes) do
    if other.checked and other.files[path] and not (index and #index.root > #other.root) then
      index = other
    end
  end
  local entry = index and index.files[path]
  if entry and (entry.buf ~= buf or entry.tick ~= api.nvim_buf_get_changedtick(buf)) then
    overlay(index, path, buf)
  end
  return index
end

--- Loaded buffers win over the disk: they may hold unsaved changes. Their entries get no mtime, even
--- when unmodified: the file may be newer than the buffer. So they are not stored, and the file is
--- read once the buffer is gone.
---@param index tsl.Index
---@param buffers table<string, integer> gets those whose entries are new
---@param typing? integer a buffer whose entry may stay as it is, when there is one
---@param asked? boolean the user waits for this: read large buffers, too
---@return boolean? more there are buffers left that would take too long now
local function overlay_buffers(index, buffers, typing, asked)
  local started, some = uv.hrtime(), false
  for path, buf in pairs(loaded_buffers()) do
    if vim.startswith(path, index.root .. '/') and (asked or not M.large(buf)) then
      local tick = api.nvim_buf_get_changedtick(buf)
      local entry = index.files[path]
      if
        not entry
        or entry.buf ~= buf
        or entry.tick ~= tick and buf ~= typing
        or entry.lang ~= (M.header_lang(buf) or entry.lang)
      then
        if some and uv.hrtime() - started >= BUDGET_NS then
          return true
        end
        if overlay(index, path, buf) then -- else it is left out
          buffers[path], some = buf, true
        end
      end
    end
  end
end

-- (over-long forms pass, as they do in Neovim)
local UTF8
do
  local R = vim.lpeg.R
  local rest = R('\128\191')
  UTF8 = (R('\0\127') + R('\194\223') * rest + R('\224\239') * rest * rest + R('\240\244') * rest * rest * rest)
      ^ 0
    * -1
end

--- The text of a file as a buffer would hold it, without BOM and in UTF-8: positions in it become edits.
---@param path string
---@param text string what is on disk
---@return string
function M.decode(path, text)
  if not text:find('[\128-\255]') then
    return text
  elseif UTF8:match(text) then
    return (text:gsub('^\239\187\191', ''))
  end
  -- which encoding it is depends on 'fileencodings': let Neovim read it
  local buf = api.nvim_create_buf(false, true)
  local ok, lines = pcall(api.nvim_buf_call, buf, function()
    vim.cmd('silent noautocmd keepalt keepjumps read ' .. vim.fn.fnameescape(path))
    return api.nvim_buf_get_lines(buf, 1, -1, false)
  end)
  api.nvim_buf_delete(buf, { force = true })
  return ok and table.concat(lines, '\n') .. '\n' or error(lines, 0)
end

--- The files known of a project, without a look at the disk.
---@param root string
---@return table<string, tsl.FileEntry>
function M.files(root)
  local index = get(root)
  if index.unpacking then
    unpacked(index, index.unpacking:wait() or {}) -- (nil before Neovim 0.13, when a child of it holds the pipes)
  end
  while load_next(index) do
  end
  return index.files
end

---@param path string
---@param lang string
---@return tsl.Analysis?
function M.analyze_file(path, lang)
  local f = assert(io.open(path, 'rb'))
  local text = f:read('*a')
  f:close()
  return M.analyze_text(M.decode(path, text), lang)
end

---@param text string
---@param lang string
---@return tsl.Analysis?
function M.analyze_text(text, lang)
  return locals.analyze(locals.parse(text, lang), text, lang)
end

--- Start a process that does a `job` of worker.lua.
---@param job table
---@param cb fun(output: string)
---@return vim.SystemObj? nil when that is not possible: `cb` is not called
function M.work(job, cb)
  if not has_buffer then
    return nil
  end
  local config = require('nvim-treesitter-locals').get_config()
  job = vim.tbl_extend('error', job, {
    parent = uv.os_getpid(),
    runtimepath = vim.o.runtimepath,
    packpath = vim.o.packpath, -- queries are looked for there, too
    fileencodings = vim.o.fileencodings,
    parsers = config.parsers and true or #config.ensure_installed > 0,
  })
  local script = api.nvim_get_runtime_file('lua/nvim-treesitter-locals/worker.lua', false)[1]
  local ok, process = pcall(
    vim.system,
    { vim.v.progpath, '-l', script },
    { stdin = strbuf.encode(job), timeout = WORKER_MS },
    vim.schedule_wrap(function(res)
      cb(res.stdout or '')
    end)
  )
  return ok and process or nil
end

--- Have other processes analyze files, when there is enough to do. What they leave out, or all of it when
--- they fail, is up to the caller.
-- ponytail: they know the queries in files, not one given to `vim.treesitter.query.set()`.
---@param queue { [1]: string, [2]: string, [3]: uv.fs_stat.result }[] path, language; gets sorted
---@param cb fun(outputs: string.buffer[]) of `{ number in the queue, entry }`
local function delegate(queue, cb)
  local size = 0
  for _, file in ipairs(queue) do
    size = size + file[3].size
  end
  local count = has_buffer
      and math.min(
        MAX_WORKERS,
        #queue,
        uv.available_parallelism() - 1,
        math.floor(size / WORKER_SIZE)
      )
    or 0
  if count < 1 then
    return cb({})
  end
  table.sort(queue, function(a, b) -- dealt out like this, everybody gets about as much
    return a[3].size > b[3].size
  end)
  local outputs, pending = {}, count
  local function done(output)
    outputs[#outputs + 1] = strbuf.new(CODEC):set(output)
    pending = pending - 1
    if pending == 0 then
      cb(outputs)
    end
  end
  for worker = 1, count do
    local files = {}
    for n = worker, #queue, count do
      files[n] = { queue[n][1], queue[n][2] }
    end
    if not M.work({ files = files }, done) then
      done('')
    end
  end
end

--- Bring the index of `root` up to date, then call `cb` with it.
---@param root string
---@param cb fun(index: tsl.Index, stale?: boolean) stale: the disk may have changed since
---@param fresh? boolean look at the disk even when that was done a moment ago: positions become edits
---@param typing? integer a buffer whose entry `cb` does not need up to date
---@param unasked? boolean the user did not ask for it: `cb` can do without what is new in large buffers, and gets an
---  index that was up to date once at once
function M.update(root, cb, fresh, typing, unasked)
  local index = get(root)
  if
    unasked
    and not fresh
    and index.checked
    and (index.updating or uv.now() - index.checked >= RECHECK_MS)
  then
    overlay_buffers(index, {}, typing)
    if not index.updating then
      vim.schedule(function()
        if not index.updating then
          M.update(root, function() end, true, typing, true)
        end
      end)
    end
    local ok, err = pcall(cb, index, true)
    if ok then
      return
    elseif err ~= DAMAGED then
      error(err, 0)
    end
  end
  if fresh and index.updating then -- that scan may be past a file that changed since, or `cb` of another edit it
    index.waiters[#index.waiters + 1] = function()
      M.update(root, cb, true)
    end
    return
  end
  -- a malformed pattern raises an error here, while nobody waits
  local globs = vim.tbl_map(vim.glob.to_lpeg, (config() or {}).file_patterns or {})
  index.waiters[#index.waiters + 1] = cb
  index.asked = index.asked or not unasked
  if index.updating then
    return
  end
  index.updating = true

  local buffers = {} -- those that stand in for their files
  local scan ---@type fun()
  local function finish()
    if overlay_buffers(index, buffers, #index.waiters == 1 and typing or nil, index.asked) then -- (others need it)
      vim.defer_fn(finish, 0)
      return
    end
    local open = loaded_buffers()
    for path in pairs(buffers) do
      if scan and not open[path] then -- closed since: now the file counts (without a scan, at the next one)
        return scan()
      end
    end
    index.updating, index.asked = false, nil
    if index.dirty then
      vim.defer_fn(function()
        save(index)
      end, 0)
    end
    local waiters = index.waiters
    index.waiters = {}
    local failed
    for _, waiter in ipairs(waiters) do
      local ok, err = pcall(waiter, index)
      if err == DAMAGED then -- ask again: the file is read now
        vim.schedule(function()
          M.update(root, waiter, true)
        end)
      else
        failed = failed or not ok and err
      end
    end
    if failed then -- after everybody has been served
      error(failed, 0)
    end
  end

  if not fresh and index.checked and uv.now() - index.checked < RECHECK_MS then
    return finish()
  end

  local function listed(paths)
    for lang, missing in pairs(unusable) do
      if missing and usable(lang) then -- its parser is there by now, whatever installed it
        ext_lang, unusable = {}, {}
        break
      end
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

    for path, seen in pairs(index.modules and index.modules.read or {}) do
      if stamp(path) ~= seen.stamp then
        index.modules, index.resolved, index.links = nil, nil, {}
        break
      end
    end

    local cpp, c, manifests = false, false, {}
    for _, rel in ipairs(paths) do
      if rel:sub(-12) == 'package.json' and not rel:find('node_modules/', 1, true) then
        manifests[#manifests + 1] = root .. '/' .. rel
      end
      cpp = cpp or rel:find('%.[ch][cpxh+][px+]?$') ~= nil
      c = c or rel:find('%.c$') ~= nil
    end
    if not cpp and not c then -- a library of headers only: C++ once Neovim took one of them for it
      cpp = index.cpp or false
      for path, buf in pairs(loaded_buffers()) do
        cpp = cpp
          or vim.bo[buf].filetype == 'cpp'
            and path:find('%.h$') ~= nil
            and vim.startswith(path, root .. '/')
      end
    end
    if not vim.deep_equal(manifests, index.manifests) then
      index.manifests, index.modules, index.resolved, index.links = manifests, nil, nil, {}
    end
    index.dirty = index.dirty or index.cpp ~= cpp
    index.cpp = cpp
    paths = vim.tbl_filter(wanted, paths)

    function scan()
      buffers = loaded_buffers()
      local seen, unread, queue, count, i = {}, {}, {}, 0, 0

      --- Look whether the next file has changed.
      local function check()
        i = i + 1
        local rel = paths[i]
        if not rel then
          return false
        end
        local path = root .. '/' .. rel
        local e = index.files[path]
        -- loading a parser and its query takes a while: only for files that have to be read
        local lang, without = lang_of(rel, cpp, e and e.lang)
        local st = lang and uv.fs_stat(path)
        local fresh = st
          and e
          and e.lang == lang
          and e.sec == st.mtime.sec
          and e.nsec == st.mtime.nsec
          and e.size == st.size
        if e and not fresh then
          lang, without = lang_of(rel, cpp)
        end
        if without then
          unread[without] = (unread[without] or 0) + 1
        end
        if lang and st and st.type == 'file' and st.size <= MAX_SIZE then
          if count == MAX_FILES then
            vim.notify_once(
              ('nvim-treesitter-locals: only the first %d files of %s are indexed'):format(
                MAX_FILES,
                root
              ),
              vim.log.levels.WARN
            )
            return false
          end
          count = count + 1
          seen[path] = true
          if not fresh and not buffers[path] then
            queue[#queue + 1] = { path, lang, st }
          end
        end
        return true
      end

      local outputs, n = {}, 0
      local function store(file, entry)
        local st = file[3]
        entry.sec, entry.nsec, entry.size = st.mtime.sec, st.mtime.nsec, st.size
        set_file(index, file[1], M.pack(entry))
        index.dirty, file.done = true, true
      end
      --- Take the next entry from the other processes, or analyze the next file they left out.
      local function analyze()
        if outputs[1] then
          local ok, res = pcall(outputs[1].decode, outputs[1])
          if ok and type(res) == 'table' and queue[res[1]] then
            store(queue[res[1]], res[2])
          else -- at its end, or something else wrote there
            table.remove(outputs, 1)
          end
          return true
        end
        n = n + 1
        local file = queue[n]
        if file and not file.done then
          local path, lang = file[1], file[2]
          local ok, analysis = pcall(M.analyze_file, path, lang)
          store(
            file,
            ok and analysis and M.entry(analysis, path)
              or { lang = lang, names = {}, owners = {}, funcs = {}, imports = {}, bases = {} }
          )
        end
        return file ~= nil
      end

      M.sliced(check, function()
        index.unread = unread
        for path in pairs(index.files) do
          if not seen[path] and not buffers[path] then
            set_file(index, path, nil)
            index.dirty = true
          end
        end
        delegate(queue, function(found)
          outputs = found
          M.sliced(analyze, function()
            index.checked = uv.now()
            finish()
          end)
        end)
      end)
    end

    local config = require('nvim-treesitter-locals').get_config()
    if not config.parsers and #config.ensure_installed == 0 then
      return scan()
    end
    local without, i = {}, 0
    M.sliced(function()
      i = i + 1
      local _, lang = lang_of(paths[i] or '', cpp)
      if lang then
        without[lang] = true
      end
      return i < #paths
    end, function()
      local parsers = require('nvim-treesitter-locals.parsers')
      for lang in pairs(without) do
        without[lang] = parsers.wanted(lang) and true or nil
      end
      parsers.load_stored(without)
      scan()
    end)
  end

  -- what is stored is loaded while git lists the files
  local paths, loaded
  list_files(root, function(found)
    paths = found
    if loaded then
      listed(paths)
    end
  end)
  -- reading a stored index and starting the scan have turns of their own: with a slice of this they block too long
  local function load()
    vim.defer_fn(function()
      M.sliced(function()
        return load_next(index)
      end, function()
        loaded = true
        if paths then
          vim.defer_fn(function()
            listed(paths)
          end, 0)
        end
      end)
    end, 0)
  end
  if index.unpacking then
    index.unpacked = load
  else
    load()
  end
end

-- File names that stand for their directory, and path parts that carry no name.
local DIR_MODULES = { init = true, index = true, mod = true, __init__ = true }
-- (`@/lib/x`, `~/lib/x`: by convention the source directory of a JavaScript project)
local NO_NAME = { ['@'] = true, ['~'] = true, crate = true, self = true, super = true }

--- Whether the file `path`, called `name`, stands for its directory. In Python only `__init__.py` does.
local function is_dir_module(name, path)
  return DIR_MODULES[name] and (name == '__init__' or not path:find('%.pyi?$')) or false
end

--- The name a file is usually imported under: `util` for util.lua and for util/init.lua.
---@param path string
---@return string
function M.module_name(path)
  local name = vim.fs.basename(path):match('^[^.]*')
  return is_dir_module(name, path) and vim.fs.basename(vim.fs.dirname(path)) or name
end

--- Paths of the project by the ways imports write them.
---@param index tsl.Index
function modules_of(index)
  if index.modules then
    return index.modules
  end
  -- stem: path without extension; dirs: absolute directory; file, dir: last name of the module path
  -- and of the directory, to the parts of the path before it; read, configs: see the functions below
  local m = { stem = {}, dirs = {}, file = {}, dir = {}, base = {}, read = {}, configs = {} }
  local function add(map, key, value)
    map[key] = map[key] or {}
    table.insert(map[key], value)
  end
  local dir_parts = {}
  for path in pairs(index.files) do
    local stem, dir, base = path:gsub('%.[^./]*$', ''), vim.fs.dirname(path), vim.fs.basename(path)
    if not dir_parts[dir] then
      dir_parts[dir] = vim.split(dir:sub(#index.root + 2), '/', { plain = true, trimempty = true })
      local parts = dir_parts[dir]
      add(m.dir, parts[#parts] or '', { dir = dir, parts = parts })
    end
    add(m.dirs, dir, path)
    add(m.stem, stem, path)
    add(m.base, base, path)
    local parts = vim.list_extend({}, dir_parts[dir])
    local name = vim.fs.basename(stem)
    if not (is_dir_module(name, base) and #parts > 0) then
      parts[#parts + 1] = name
    end
    add(m.file, parts[#parts], { path = path, parts = parts })
  end
  index.modules = m
  return m
end

--- Text of a manifest or config, if there is one. Files looked for in vain are remembered too:
--- `M.update` starts over when one of them changes, appears or goes.
---@param index tsl.Index
---@param path string
---@return string?
local function read(index, path)
  local seen = modules_of(index).read
  if not seen[path] then
    local at = index.at and index.at(path) or path
    seen[path] = { stamp = stamp(at) }
    local f = seen[path].stamp ~= '' and io.open(at, 'rb')
    if f then
      seen[path].text = f:read('*a')
      f:close()
    end
  end
  return seen[path].text
end

--- The first of the files `names` at or above `dir`, inside of the project.
---@return string? path, string? text
local function nearest(index, dir, names)
  for up in vim.fs.parents(dir .. '/x') do
    for _, name in ipairs(names) do
      local text = read(index, up .. '/' .. name)
      if text then
        return up .. '/' .. name, text
      end
    end
    if #up <= #index.root then
      return nil
    end
  end
end

--- The package.json with the `name` that a script in `dir` imports, and the folder it is in. nil when an
--- installed package is meant, or one of several.
---@return table? json, string? dir
local function package_of(index, dir, name)
  local m = modules_of(index)
  if not m.packages then
    m.packages = {}
    for _, path in ipairs(index.manifests or {}) do -- ponytail: `workspaces` is not looked at
      local ok, json = pcall(vim.json.decode, read(index, path) or '')
      local key = ok and type(json) == 'table' and type(json.name) == 'string' and json.name
      if key then
        m.packages[key] = m.packages[key] or {}
        m.packages[key][vim.fs.dirname(path)] = json
      end
    end
  end
  local found, at = m.packages[name], nil
  if not found then
    return nil
  end
  for up in vim.fs.parents(dir .. '/x') do
    at = at or uv.fs_realpath(up .. '/node_modules/' .. name) -- (a link, for one of the project)
  end
  at = at or next(found, next(found)) == nil and next(found) or ''
  return found[at], at
end
M.package_of = package_of

--- First match of `pattern` in the manifest `name` nearest above `dir`, and the directory it is in.
---@return string? match, string? dir
local function manifest(index, dir, name, pattern)
  local file, text = nearest(index, dir, { name })
  return (text or ''):match(pattern), file and vim.fs.dirname(file)
end

---@param dir string
---@param path string relative to `dir`, or absolute
---@return string
local function absolute(dir, path)
  return vim.fs.normalize(
    path:sub(1, 1) == '/' and path or dir .. '/' .. path,
    { expand_env = false }
  )
end
M.absolute = absolute

--- The config that `extends` or `references` means with a path.
local function config_at(index, path)
  return vim.iter({ path, path .. '.json', path .. '/tsconfig.json' }):find(function(file)
    return read(index, file) ~= nil
  end)
end

---@class tsl.PathRule
---@field pattern string as in `paths`, with at most one `*`
---@field targets string[] absolute, may hold one `*` too
---@field config string the config it holds for
---@field source string the config it is written in

---@class tsl.PathConfig
---@field rules tsl.PathRule[] the ones to try first in front; `baseUrl` is the pattern `*`
---@field paths? table<string, string[]>
---@field paths_file? string the config that wrote `paths`
---@field base? string absolute `baseUrl`
---@field base_file? string the config that wrote `baseUrl`
---@field references? string[] absolute

--- What a tsconfig.json says about paths, with what it extends. A malformed one says nothing.
---@param index tsl.Index
---@param file string
---@return tsl.PathConfig
local function read_config(index, file)
  local configs = modules_of(index).configs
  if configs[file] then
    return configs[file]
  end
  configs[file] = { rules = {} } -- for a config that extends itself
  -- fields of a wrong type raise an error, here or in the functions they are handed to
  local ok, config = pcall(function()
    local cfg = vim.json.decode(JSONC:match(read(index, file)))
    local dir = vim.fs.dirname(file)
    local config = { rules = {}, references = {} }

    for _, name in ipairs(type(cfg.extends) == 'table' and cfg.extends or { cfg.extends }) do
      local found
      if name:find('^[./]') then
        found = config_at(index, absolute(dir, name))
      else
        for up in vim.fs.parents(file) do
          found = found or config_at(index, up .. '/node_modules/' .. name)
        end
      end
      if found then
        -- (a package of the workspace is a link in node_modules)
        local base = read_config(index, uv.fs_realpath(found) or found)
        if base.base then
          config.base, config.base_file = base.base, base.base_file
        end
        if base.paths then
          config.paths, config.paths_file = base.paths, base.paths_file
        end
      end
    end

    local options = cfg.compilerOptions or {}
    if options.baseUrl ~= nil then
      config.base, config.base_file = absolute(dir, options.baseUrl), file
    end
    if options.paths ~= nil then
      config.paths, config.paths_file = options.paths, file
    end
    for _, reference in ipairs(cfg.references or {}) do
      table.insert(config.references, absolute(dir, reference.path))
    end

    for pattern, targets in pairs(config.paths or {}) do
      local rule = { pattern = pattern, targets = {}, config = file, source = config.paths_file }
      assert(not pattern:find('%*.*%*'))
      for i, target in ipairs(targets) do
        assert(not target:find('%*.*%*'))
        rule.targets[i] = absolute(config.base or vim.fs.dirname(config.paths_file), target)
      end
      table.insert(config.rules, rule)
    end
    if config.base and not (config.paths and config.paths['*']) then
      table.insert(config.rules, {
        pattern = '*',
        targets = { config.base .. '/*' },
        config = file,
        source = config.base_file,
      })
    end
    local function rank(rule)
      return rule.pattern:find('*', 1, true) or math.huge
    end
    table.sort(config.rules, function(a, b)
      if rank(a) ~= rank(b) then
        return rank(a) > rank(b)
      end
      return #a.pattern > #b.pattern
    end)
    return config
  end)
  if ok then
    configs[file] = config
  end
  return configs[file]
end

--- How the tsconfig.json or jsconfig.json nearest to `dir` maps import paths to files.
--- Of the rules of one `config`, the first that matches an import counts.
---@param index tsl.Index
---@param dir string
---@return tsl.PathRule[]
function M.config_paths(index, dir)
  local file = nearest(index, dir, { 'tsconfig.json', 'jsconfig.json' })
  if not file then
    return {}
  end
  local config = read_config(index, file)
  if config.paths or config.base then
    return config.rules
  end
  local rules = {}
  for _, path in ipairs(config.references or {}) do
    local found = config_at(index, path)
    vim.list_extend(rules, found and read_config(index, found).rules or {})
  end
  return rules
end

--- What the `*` of a pattern stands for when it matches `text` ('' for a pattern without one).
---@param pattern string
---@param text string
---@return string?
function M.star(pattern, text)
  local before, after = pattern:match('^(.*)%*(.*)$')
  if text == pattern then
    return ''
  elseif
    before
    and #text >= #before + #after
    and vim.startswith(text, before)
    and vim.endswith(text, after)
  then
    return text:sub(#before + 1, #text - #after)
  end
end

--- `pattern` with `star` in the place of its `*`.
---@param pattern string
---@param star string
---@return string
function M.fill(pattern, star)
  return (pattern:gsub('%*', function()
    return star
  end))
end

--- The rules that count for an import path written in `dir`, one of each config, with the absolute
--- paths they map it to.
---@param index tsl.Index
---@param dir string
---@param import_path string
---@return { rule: tsl.PathRule, paths: string[] }[]
function M.aliases(index, dir, import_path)
  local out, matched = {}, {}
  for _, rule in ipairs(M.config_paths(index, dir)) do
    local star = not matched[rule.config] and M.star(rule.pattern, import_path)
    if star then
      matched[rule.config] = true
      out[#out + 1] = {
        rule = rule,
        paths = vim.tbl_map(function(target)
          return absolute('/', M.fill(target, star))
        end, rule.targets),
      }
    end
  end
  return out
end

--- What `exports` in a package.json gives for `path`, './a' or '.' for the package itself: the targets of the key that
--- fits best, under any condition (which one holds depends on who asks), those for types in front.
---@param exports any
---@param path string
---@return string[]
local function exported(exports, path)
  local entries = type(exports) == 'table' and exports or { ['.'] = exports }
  if not tostring(next(entries) or ''):find('^%.') then -- conditions, or a list
    entries = { ['.'] = exports }
  end
  local best, target, star = 0, nil, nil
  for key, value in pairs(entries) do
    local fits = M.star(tostring(key), path)
    local rank = (tostring(key):find('*', 1, true) or 1e4) * 1e4 + #tostring(key)
    if fits and rank > best then
      best, target, star = rank, value, fits
    end
  end
  local out = {}
  local function add(value)
    if type(value) == 'string' then
      out[#out + 1] = M.fill(value, star)
    elseif type(value) == 'table' then
      local conditions = vim.tbl_keys(value)
      table.sort(conditions, function(a, b)
        if (a == 'types') ~= (b == 'types') then
          return a == 'types'
        end
        return tostring(a) < tostring(b)
      end)
      for _, condition in ipairs(conditions) do
        add(value[condition])
      end
    end
  end
  add(target)
  return out
end

--- Number of leading directories two directories share.
---@param a string
---@param b string
---@return integer
local function shared_dirs(a, b)
  local n = 0
  local other = vim.split(b, '/', { plain = true })
  for i, part in ipairs(vim.split(a, '/', { plain = true })) do
    if other[i] ~= part then
      break
    end
    n = i
  end
  return n
end

---@param meant? boolean the path stands for another one that `from` imports
---@return table<string, true> files, string[]? rest
local function resolve(index, from, import_path, meant)
  local m = modules_of(index)
  local lang = index.files[from] and index.files[from].lang or lang_of(from) or ''
  local pack = langs.get(lang)
  local group = langs.group(lang)
  local here = vim.fs.dirname(from)

  local function same_group(path)
    return langs.group(index.files[path].lang) == group
  end
  local function set(paths)
    local out = {}
    for _, path in ipairs(paths or {}) do
      if same_group(path) then
        out[path] = true
      end
    end
    return next(out) and out or nil
  end
  local function at(stem) -- (`types.d.ts` declares what is in `types`)
    return set(m.stem[stem]) or group == 'ecma' and set(m.stem[stem .. '.d']) or nil
  end
  --- The file at an absolute path, written with or without extension, or that of the directory.
  local function exact(path)
    if index.files[path] then
      return { [path] = true }
    end
    local found = at(path)
    for name in pairs(found and {} or DIR_MODULES) do
      found = found or is_dir_module(name, from) and at(path .. '/' .. name) or nil
    end
    return found
  end
  --- The same for a script: `./a.js` may be the output of a.ts.
  local function script(path)
    return exact(path) or exact((path:gsub('%.[cm]?jsx?$', '')))
  end
  local function inside(dir, path)
    return path == dir or vim.startswith(path, dir .. '/')
  end

  -- ./a, ../a and Python's .a, ..a
  if import_path:find('^%.%.?/') then
    return script(vim.fs.normalize(here .. '/' .. import_path)) or {}
  elseif import_path:find('^%.') then
    local dots, rest = import_path:match('^(%.+)/?(.*)$')
    local dir = here
    for _ = 2, #dots do
      dir = vim.fs.dirname(dir)
    end
    return exact(rest == '' and dir or dir .. '/' .. rest:gsub('%.', '/')) or {}
  end

  if group == 'ecma' then
    local found = {}
    for _, alias in ipairs(M.aliases(index, here, import_path)) do
      for _, path in ipairs(alias.paths) do
        local files = script(path)
        if files then
          found = vim.tbl_extend('force', found, files) -- projects that disagree: all they mean
          break
        end
      end
    end
    if next(found) then
      return found
    end
    local name = import_path:match('^@[^/]+/[^/]+') or import_path:match('^[^/]+') or ''
    local json, dir = package_of(index, here, name)
    local part = import_path:sub(#name + 2)
    local starts = { part, 'src/' .. part }
    if json and name == import_path then
      starts = {
        json.source or 0,
        json.types or 0,
        json.module or 0,
        json.main or 0,
        'index',
        'src/index',
      }
    end
    starts = json
        and vim.list_extend(exported(json.exports, '.' .. import_path:sub(#name + 1)), starts)
      or starts
    for _, start in ipairs(json and starts or {}) do
      local files = type(start) == 'string' and script(absolute(dir, './' .. start))
      if files then
        return files
      end
    end
    -- nothing there: an empty set would say that the import names nothing in the project
  end

  local folder = group == 'lua' and import_path:match('^(.+)[./]init$')
  if folder then -- `require('a.init')`: the file itself, never a.lua
    local found = resolve(index, from, folder)
    for path in pairs(found) do
      found[path] = vim.endswith(path, '/init.lua') or nil
    end
    return found
  end

  local wanted = {}
  for part in import_path:gmatch('[^./\\:%s]+') do
    if not NO_NAME[part] then
      wanted[#wanted + 1] = part
    end
  end

  if group == 'rust' then
    local CRATE = { 'main', 'lib' }
    local name = vim.fs.basename(from):match('^[^.]*')
    local own = (name == 'mod' or name == 'main' or name == 'lib') and here or here .. '/' .. name
    local function crate_root()
      for dir in vim.fs.parents(from) do
        for _, root in ipairs(CRATE) do
          for _, sub in ipairs({ '', '/src' }) do
            if index.files[dir .. sub .. '/' .. root .. '.rs'] then
              return dir .. sub
            end
          end
        end
        if #dir <= #index.root then
          return index.root
        end
      end
    end
    local first = import_path:match('^[%w_]+')
    for _, import in ipairs(not meant and wanted[2] and index.files[from].imports or {}) do
      local start = import.name == first and import.path:match('^[%w_]+') ~= first and import.path
      if start then -- `rt::Builder` after `use tokio::runtime as rt`
        local item = import.item or not (import.tail or import.alias) and import.name
        return resolve(
          index,
          from,
          start .. (item and '::' .. item or '') .. import_path:match('^[%w_]+(.*)'),
          true
        )
      end
    end
    local starts = {}
    if first == 'crate' then
      starts[1] = crate_root()
    elseif first == 'self' then
      starts[1] = own
    elseif first == 'super' then
      starts[1] = own
      for _ in import_path:gmatch('super') do
        starts[1] = vim.fs.dirname(starts[1])
      end
    else
      starts = M.STD[first] and { own } or { own, here, crate_root() }
    end
    local rooted = first == 'crate' or first == 'self' or first == 'super'
    -- ponytail: a library where Cargo expects it; `[lib] path` is not read
    if not m.crates then
      m.crates = {}
      for _, lib in ipairs(m.base['lib.rs'] or {}) do
        local text, dir = manifest(index, vim.fs.dirname(lib), 'Cargo.toml', '.*')
        local section = text and (text:match('%[lib%](.*)') or ''):gsub('\n%[.*', '')
        local crate = text
          and (
            section:match('\n%s*name%s*=%s*"([^"]+)"')
            or text:match('%[package%].-name%s*=%s*"([^"]+)"')
          )
        if crate and (lib == dir .. '/src/lib.rs' or lib == dir .. '/lib.rs') then
          crate = crate:gsub('-', '_')
          m.crates[crate] = m.crates[crate] or vim.fs.dirname(lib)
        end
      end
    end
    if not rooted and m.crates[wanted[1]] then
      starts, rooted = { m.crates[table.remove(wanted, 1)] }, true
    end
    --- The file a crate starts with. A package can hold two crates, and a module does not say
    --- whose it is: both.
    local function crate_file(dir)
      local lib = index.files[dir .. '/lib.rs'] and dir .. '/lib.rs'
      local main = index.files[dir .. '/main.rs'] and dir .. '/main.rs'
      if lib and main and first == 'crate' and from ~= lib and from ~= main then
        return { [lib] = true, [main] = true }
      end
      local file = (first == 'crate' or first == 'self') and from == main and main or lib or main
      return file and { [file] = true }
    end
    for _, start in ipairs(starts) do
      for n = #wanted, rooted and 0 or 1, -1 do
        local path = table.concat(vim.list_extend({ start }, wanted, 1, n), '/')
        local found = n == 0 and crate_file(path) or exact(path) -- (`index.rs` is a module like others)
        if found and (rooted or not found[from]) then
          return found, vim.list_slice(wanted, n + 1)
        end
      end
    end
    local here_too = wanted[1] and M.at(index, from, wanted[1]) -- (nothing is left of `super`)
    if rooted then
      return {}
    elseif
      here_too
      and vim.iter(here_too):any(function(sym)
        return vim.iter(sym.defs):any(function(def) -- (`std` itself is a name used in the file)
          return not def.imp or index.files[from].imports[def.imp].path ~= import_path
        end)
      end)
    then
      return { [from] = true }, wanted -- `use Enum::*`
    elseif M.STD[first] then
      return {}
    end
  end

  if pack.dir_package then
    local module, dir = manifest(index, here, 'go.mod', 'module%s+"?([^%s"]+)')
    if module then
      if not inside(module, import_path) then
        return {}
      end
      return set(m.dirs[dir .. import_path:sub(#module + 1)]) or {}
    end
  end

  -- a file by its name: sub/util.zig, "lib/list.h"
  local ext = import_path:match('%.([%w_+-]+)$')
  -- (`a.name` in Python: to look for a filetype takes long, and its files have no longer extension)
  local ext_of = ext and not (group == 'python' and #ext > 3) and lang_of('x.' .. ext)
  if ext_of and langs.group(ext_of) == group then
    for _, dir in ipairs({ here, index.root }) do
      local path = vim.fs.normalize(dir .. '/' .. import_path)
      if index.files[path] then
        return { [path] = true }
      end
    end
    local tail = '/' .. import_path:gsub('^[./]*/', '')
    local best, found = -1, {}
    for _, path in ipairs(m.base[vim.fs.basename(import_path)] or {}) do
      if path ~= from and vim.endswith(path, tail) then
        local shared = shared_dirs(here, vim.fs.dirname(path))
        if shared > best then
          best, found = shared, {}
        end
        found[path] = shared == best or nil
      end
    end
    return found
  elseif
    group == 'zig'
    and not import_path:find('/')
    and not vim.list_contains({ 'root', 'std', 'builtin' }, import_path)
  then
    -- (`createModule` gives no name: the file is called like it)
    local name, root =
      vim.pesc(import_path), '%f[%w_]root_source_file%s*=%s*[%w_.]+%.path%(%s*"([^"]*'
    local file, dir =
      manifest(index, here, 'build.zig', 'addModule%(%s*"' .. name .. '"[^;]-' .. root .. ')"')
    file = file or manifest(index, here, 'build.zig', root .. '%f[^"/]' .. name .. '%.zig)"')
    local path = file and absolute(dir, file)
    return path and index.files[path] and { [path] = true } or {}
  elseif pack.packages and not import_path:find('/') then
    return {}
  end

  --- Whether the start of the path can lead to `path` in Rust: a file of the same package, or of the one it names.
  local function in_reach(path)
    local _, mine = manifest(index, here, 'Cargo.toml', '')
    local name, dir = manifest(index, path, 'Cargo.toml', '%[package%].-name%s*=%s*"([^"]+)"')
    return dir == mine
      or (name or ''):gsub('-', '_') == wanted[1]
      or vim.fs.basename(dir or ''):gsub('-', '_') == wanted[1]
  end

  --- Files whose module path, or whose directory, ends with the first `n` wanted parts.
  local function matching(n)
    local function ends_with(parts)
      for i = 0, n - 1 do
        if parts[#parts - i] ~= wanted[n - i] then
          return false
        end
      end
      return true
    end
    for _, kind in ipairs(pack.dir_package and { 'dir' } or { 'file', 'dir' }) do
      local best, score = {}, { -1, 0 }
      for _, cand in ipairs(m[kind][wanted[n]] or {}) do
        local dir = cand.dir or vim.fs.dirname(cand.path)
        -- Lua looks a name up from `lua/`, whoever asks
        local rooted = group == 'lua' and cand.parts[#cand.parts - n] == 'lua'
        -- (`import json` in json.py means another one)
        local ok = ends_with(cand.parts)
          and (cand.path ~= from or #wanted > 1 or rooted)
          and (cand.dir or same_group(cand.path))
          and (group ~= 'rust' or in_reach(dir))
        if ok and #cand.parts > n then
          -- a file of a package is not found by its bare name, but for scripts next to it
          local prefix = index.root .. '/' .. table.concat(cand.parts, '/', 1, #cand.parts - n)
          ok = prefix == here or not (m.stem[prefix .. '/__init__'] or m.stem[prefix .. '/init'])
        end
        if ok then
          local shared, extra = shared_dirs(here, dir) + (rooted and 1000 or 0), #cand.parts
          if shared > score[1] or shared == score[1] and extra < score[2] then
            best, score = {}, { shared, extra }
          end
          if shared == score[1] and extra == score[2] then
            for _, path in ipairs(cand.dir and m.dirs[cand.dir] or { cand.path }) do
              best[path] = (path ~= from or #wanted > 1 or rooted) and same_group(path) or nil
            end
          end
        end
      end
      if next(best) then
        return best
      end
    end
  end

  for _ = 1, 2 do
    for n = #wanted, 1, -1 do
      local found = matching(n)
      for path in pairs(found or {}) do -- names after the file have to be known there
        local by_path = n < #wanted and index.names[wanted[n + 1]]
        if n < #wanted and not (by_path and by_path[path]) then
          found[path] = nil
        end
      end
      if found and next(found) then
        return found, vim.list_slice(wanted, n + 1)
      elseif import_path:find('/') then
        break
      end
    end
    -- the project under its own name: `import proj.util` in proj/
    if #wanted < 2 or wanted[1] ~= vim.fs.basename(index.root) then
      break
    end
    table.remove(wanted, 1)
  end
  return {}
end

--- The files an import written in `from` refers to, as a set of paths, and the names at the end of
--- the import path that lie inside of them (`B` of `a::B`, a type in a.rs). An empty set: the
--- import names nothing in the project.
---
--- Relative paths, paths with a file extension, paths under a manifest and those a tsconfig.json
--- maps to a file are followed exactly.
--- Others (`a.b`) are matched from their end against file paths (lua/a/b.lua, a/b/init.lua), then
--- against directories; among several, the ones closest to the importing file win.
---@param index tsl.Index
---@param from string importing file
---@param import_path string
---@return table<string, true> files, string[] rest
function M.resolve_path(index, from, import_path)
  index.resolved = index.resolved or {}
  local key = from .. '\0' .. import_path
  local hit = index.resolved[key]
  if not hit then
    hit = { resolve(index, from, import_path) }
    index.resolved[key] = hit
  end
  return hit[1], hit[2] or {}
end

--- The files alone.
---@param index tsl.Index
---@param from string importing file
---@param import_path string
---@return table<string, true>
function M.resolve(index, from, import_path)
  return (M.resolve_path(index, from, import_path))
end

--- The files of the project whose paths end in `path`.
---@param index tsl.Index
---@param path string with a file name at its end
---@return table<string, true>
function M.ending(index, path)
  local out = {}
  for _, file in ipairs(modules_of(index).base[vim.fs.basename(path)] or {}) do
    out[file] = vim.endswith(file, '/' .. path) or nil
  end
  return out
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
