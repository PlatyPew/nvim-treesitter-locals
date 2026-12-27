-- Prebuilt parsers for languages that have none installed (option `parsers`): downloaded from the
-- plugin's GitHub release, checked against the hashes in parsers.json, and loaded by path. They stay
-- off the runtimepath, so an installed parser wins as soon as there is one.

local api = vim.api
local uv = vim.uv
local language = vim.treesitter.language

local M = {}

local URL = 'https://github.com/PlatyPew/nvim-treesitter-locals/releases/download/%s/%s-%s.so'

-- Buffers waiting for a parser, by language. false: handled in this session, for better or worse.
local waiting = {} ---@type table<string, table<integer, true>|false>

local lock ---@type { release: string, parsers: table<string, table>, sha256: table<string, table<string, string>> }?

---@return string? platform as named in parsers.json, nil when nothing is built for it
local function platform()
  local uname = uv.os_uname()
  local arch = ({ arm64 = 'arm64', aarch64 = 'arm64', x86_64 = 'x86_64' })[uname.machine]
  if uname.sysname == 'Darwin' then
    return arch == 'arm64' and 'macos-arm64' or nil
  elseif uname.sysname == 'Linux' and arch then
    -- The Linux files need glibc. Elsewhere (musl) a missing function may only show as a crash
    -- while parsing, so ask first.
    local has_ffi, ffi = pcall(require, 'ffi')
    if has_ffi then
      ffi.cdef('const char *gnu_get_libc_version(void);')
      if not pcall(function()
        return ffi.C.gnu_get_libc_version
      end) then
        return nil
      end
    end
    return 'linux-' .. arch
  end
end

---@param cmd string[]
---@param cb fun(res: { code: integer, stdout: string, stderr: string })
local function run(cmd, cb)
  local ok, err = pcall(vim.system, cmd, { text = true }, vim.schedule_wrap(cb))
  if not ok then -- not executable
    cb({ code = -1, stdout = '', stderr = tostring(err) })
  end
end

-- An external tool, because Neovim 0.11's sha256() does not take binary data.
---@param path string
---@param cb fun(hash: string?)
local function sha256(path, cb)
  local cmd = vim.fn.executable('sha256sum') == 1 and { 'sha256sum', path } or { 'shasum', '-a', '256', path }
  run(cmd, function(res)
    cb(res.code == 0 and res.stdout:match('^\\?(%x+)') or nil)
  end)
end

---@param lang string
---@param opts? { path: string }
---@return boolean? loaded, string? err
local function add(lang, opts)
  local ok, loaded, err = pcall(language.add, lang, opts)
  return ok and loaded, ok and err or loaded
end

--- Whether the lock file has the language and no parser is installed or loaded.
---@param lang string
local function needed(lang)
  if not lock then
    local path = api.nvim_get_runtime_file('lua/nvim-treesitter-locals/parsers.json', false)[1]
    lock = vim.json.decode(table.concat(vim.fn.readfile(path), '\n'))
  end
  -- the file check also covers an installed parser that is broken: that is for the user to fix
  return lock.parsers[lang] and #api.nvim_get_runtime_file('parser/' .. lang .. '.*', false) == 0 and not add(lang)
end

--- Where the parser is stored once downloaded, and its hash. nil: none is built for this system.
---@param lang string
---@return string? file, string? hash
local function stored(lang)
  local target = platform()
  local hash = target and vim.tbl_get(lock, 'sha256', target, lang)
  if hash then
    return ('%s/nvim-treesitter-locals/parsers/%s-%s.so'):format(vim.fn.stdpath('data'), hash:sub(1, 12), lang), hash
  end
end

local rejected = {} ---@type table<string, true> stored files that are damaged: ensure() replaces them

--- Load the parsers of `langs` that an earlier session downloaded, then call `cb`. For the project
--- index, which must see files nobody has opened yet, but is no reason to download anything.
---@param langs table<string, true>
---@param cb fun()
function M.load_stored(langs, cb)
  local pending = 1
  local function done()
    pending = pending - 1
    if pending == 0 then
      cb()
    end
  end
  for lang in pairs(langs) do
    local file, hash
    if not rejected[lang] and needed(lang) then
      file, hash = stored(lang)
    end
    if file and uv.fs_stat(file) then
      pending = pending + 1
      sha256(file, function(got)
        if got == hash and add(lang, { path = file }) then
          require('nvim-treesitter-locals.index').recheck()
        else
          rejected[lang] = true
        end
        done()
      end)
    end
  end
  done()
end

--- Get the parser for a buffer's language when none is installed and there is a prebuilt one, then
--- call `attach` with every buffer that waited for it.
---@param bufnr integer
---@param attach fun(bufnr: integer)
function M.ensure(bufnr, attach)
  local lang = language.get_lang(vim.bo[bufnr].filetype)
  if not lang or waiting[lang] == false then
    return
  end
  if not needed(lang) then
    return
  end
  if waiting[lang] then
    waiting[lang][bufnr] = true
    return
  end
  waiting[lang] = { [bufnr] = true }

  local file, hash = stored(lang)
  if not file then
    waiting[lang] = false
    local uname = uv.os_uname()
    vim.notify_once(
      ('nvim-treesitter-locals: no prebuilt %s parser for this system (%s %s), install one'):format(lang, uname.sysname, uname.machine),
      vim.log.levels.WARN
    )
    return
  end

  -- ponytail: quitting during a download leaves this file behind; sweep old ones if that adds up.
  local part = ('%s.%d.part'):format(file, uv.os_getpid())

  local function fail(reason)
    uv.fs_unlink(part)
    waiting[lang] = false
    vim.notify(('nvim-treesitter-locals: no %s parser: %s'):format(lang, reason), vim.log.levels.WARN)
  end

  local function load()
    if not add(lang) then -- one may have been installed meanwhile
      local loaded, err = add(lang, { path = file })
      if not loaded then
        return fail(err)
      end
    end
    local bufs = waiting[lang] or {}
    waiting[lang] = false
    require('nvim-treesitter-locals.index').recheck()
    for buf in pairs(bufs) do
      attach(buf)
    end
  end

  local function download()
    run({
      'curl', '--disable', -- no .curlrc
      '--silent', '--show-error', '--fail', '--location', '--proto', '=https',
      '--connect-timeout', '15', '--max-time', '300',
      '--create-dirs', '--output', part,
      URL:format(lock.release, lang, platform()),
    }, function(res)
      if res.code ~= 0 then
        return fail('download failed: ' .. vim.trim(res.stderr))
      end
      sha256(part, function(got)
        if got ~= hash then
          return fail('the download does not match its checksum and was deleted')
        end
        local ok, err = uv.fs_rename(part, file)
        if not ok then
          return fail(err)
        end
        load()
      end)
    end)
  end

  if not uv.fs_stat(file) then
    return download()
  end
  sha256(file, function(got)
    if got == hash then
      load()
    else
      download()
    end
  end)
end

return M
