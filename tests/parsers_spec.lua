-- The download path of the `parsers` option, with curl replaced by a copy of an installed parser.
-- Own file: a parser cannot be unloaded, so nothing else may run in this process.

local real_system = vim.system
local function installed(lang)
  return vim.api.nvim_get_runtime_file('parser/' .. lang .. '.*', false)[1]
end
local fixture, stored = installed('javascript'), installed('typescript')
local python, rust, tsx, zig = installed('python'), installed('rust'), installed('tsx'), installed('zig')
local data = vim.fn.tempname()
local requests, messages = {}, {}

--- Open a file in a new window, run its FileType event, and return its buffer.
local function open(path, ft)
  vim.cmd.edit(path)
  vim.bo.filetype = ft
  return vim.api.nvim_get_current_buf()
end

local function has_map(buf)
  return vim.api.nvim_buf_call(buf, function()
    return vim.fn.maparg('gd', 'n', false, true).buffer == 1
  end)
end

local function downloaded()
  return vim.fn.glob(data .. '/**/*.so*', false, true)
end

local function sha256(path)
  local cmd = vim.fn.executable('sha256sum') == 1 and { 'sha256sum', path } or { 'shasum', '-a', '256', path }
  return real_system(cmd, { text = true }):wait().stdout:match('%x+')
end

--- Put a parser where an earlier session would have stored it.
local function store(path, lang)
  local dir = vim.fn.stdpath('data') .. '/nvim-treesitter-locals/parsers/'
  vim.fn.mkdir(dir, 'p')
  assert(vim.uv.fs_copyfile(path, dir .. sha256(path):sub(1, 12) .. '-' .. lang .. '.so'))
end

describe('parsers option', function()
  before_each(function()
    vim.env.XDG_DATA_HOME = data
    vim.opt.runtimepath:remove(vim.fs.dirname(vim.fs.dirname(fixture))) -- no parser is installed
    store(stored, 'typescript')
    requests, messages = {}, {}
    local uname = vim.uv.os_uname()
    local platform = uname.sysname == 'Darwin' and 'macos-arm64'
      or uname.machine == 'aarch64' and 'linux-arm64'
      or 'linux-x86_64'
    local lock = vim.fn.tempname()
    vim.fn.mkdir(lock .. '/lua/nvim-treesitter-locals', 'p')
    local hashes = {
      javascript = sha256(fixture),
      go = ('0'):rep(64),
      typescript = sha256(stored),
      python = sha256(python),
      rust = sha256(rust),
      tsx = sha256(tsx),
      zig = sha256(zig),
    }
    vim.fn.writefile({
      vim.json.encode({ release = 'v0', parsers = hashes, sha256 = { [platform] = hashes } }),
    }, lock .. '/lua/nvim-treesitter-locals/parsers.json')
    vim.opt.runtimepath:prepend(lock)

    vim.system = function(cmd, opts, on_exit)
      if cmd[1] ~= 'curl' then
        return real_system(cmd, opts, on_exit)
      end
      requests[#requests + 1] = cmd[#cmd]
      local output = cmd[vim.fn.index(cmd, '--output') + 2]
      vim.fn.mkdir(vim.fs.dirname(output), 'p')
      local lang = cmd[#cmd]:match('v0/(%a+)')
      assert(vim.uv.fs_copyfile(({ python = python, tsx = tsx })[lang] or fixture, output))
      on_exit({ code = 0, stdout = '', stderr = '' })
    end
    vim.notify = function(msg)
      messages[#messages + 1] = msg
    end
  end)

  it('loads a parser whose hash is right, and rejects any other', function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/.git', 'p')
    vim.fn.writefile({ 'function a() {}' }, root .. '/a.js')
    vim.fn.writefile({ 'int x;' }, root .. '/b.c')
    vim.fn.writefile({ 'export function f() {}' }, root .. '/c.ts')
    local index = require('nvim-treesitter-locals.index')
    require('nvim-treesitter-locals').setup({ parsers = true, cross_file = true, keymaps = { goto_definition = 'gd' } })

    -- indexing alone loads what is stored, but downloads nothing
    open(root .. '/b.c', 'c')
    local idx
    index.update(vim.uv.fs_realpath(root), function(i)
      idx = i
    end)
    assert.is_true(vim.wait(5000, function()
      return idx ~= nil
    end))
    assert.equals(2, vim.tbl_count(idx.files))
    assert.same({}, requests)

    -- a rename says that a.js was left out
    open(root .. '/c.ts', 'typescript')
    local unread
    require('nvim-treesitter-locals.symbols').rename(0, { 0, 16 }, 'g', function(_, _, _, n)
      unread = n
    end)
    vim.wait(5000, function()
      return unread ~= nil
    end)
    assert.equals(1, unread)

    -- two buffers wait for one download; .jsx uses the same parser
    local js, jsx = open(root .. '/new.js', 'javascript'), open(root .. '/new.jsx', 'javascriptreact')
    assert.is_true(vim.wait(5000, function()
      return has_map(js) and has_map(jsx)
    end))
    assert.equals(1, #requests)
    assert.truthy(requests[1]:find('^https://github.com/PlatyPew/nvim%-treesitter%-locals/releases/download/v0/javascript%-[%w_-]+%.so$'))
    assert.equals(2, #downloaded())
    idx = nil
    index.update(vim.uv.fs_realpath(root), function(i)
      idx = i
    end)
    vim.wait(5000, function()
      return idx ~= nil
    end)
    assert.is_not_nil(idx.files[vim.uv.fs_realpath(root) .. '/a.js'])
    assert.same({}, messages)

    -- a wrong hash: one message, no file, no second try
    for _, name in ipairs({ '/a.go', '/b.go' }) do
      open(root .. name, 'go')
      vim.wait(5000, function()
        return #messages > 0
      end)
    end
    assert.equals(1, #messages)
    assert.truthy(messages[1]:find('checksum', 1, true))
    assert.equals(2, #requests)
    assert.equals(2, #downloaded())
    assert.is_falsy(vim.treesitter.language.add('go'))
  end)

  it('downloads what ensure_installed lists and is not there, without a file of it', function()
    store(rust, 'rust')
    local plugin = require('nvim-treesitter-locals')
    assert.has_error(function()
      plugin.setup({ ensure_installed = 'python' })
    end, "ensure_installed: expected a list of languages like { 'cpp', 'go' }, got python")
    plugin.setup({
      ensure_installed = { 'c', 'cobol', 'rust', 'python', 'typescriptreact', 'tsx', 'ada' },
      keymaps = { goto_definition = 'gd' },
    })
    assert.same({}, requests)
    assert.is_true(vim.wait(5000, function()
      return #requests == 2 and vim.treesitter.language.add('tsx')
    end))
    assert.truthy(requests[1]:find('/python-', 1, true))
    assert.truthy(requests[2]:find('/tsx-', 1, true))
    assert.equals(1, #messages)
    assert.truthy(messages[1]:find('cobol, ada', 1, true))
    assert.truthy(messages[1]:find('python, rust', 1, true))
    assert.is_falsy(vim.treesitter.language.add('rust')) -- stored: not before a file needs it

    local root = vim.fn.tempname()
    vim.fn.mkdir(root)
    open(root .. '/a.zig', 'zig') -- not listed
    local rs = open(root .. '/a.rs', 'rust')
    assert.is_true(vim.wait(5000, function()
      return has_map(rs)
    end))
    assert.equals(2, #requests)
    assert.equals(1, #messages)
  end)
end)
