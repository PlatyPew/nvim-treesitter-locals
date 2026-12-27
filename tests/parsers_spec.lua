-- The download path of the `parsers` option, with curl replaced by a copy of an installed parser.
-- Own file: a parser cannot be unloaded, so nothing else may run in this process.

local real_system = vim.system
local fixture = vim.api.nvim_get_runtime_file('parser/javascript.*', false)[1]
local stored = vim.api.nvim_get_runtime_file('parser/typescript.*', false)[1]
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

describe('parsers option', function()
  before_each(function()
    vim.env.XDG_DATA_HOME = data
    vim.opt.runtimepath:remove(vim.fs.dirname(vim.fs.dirname(fixture))) -- no parser is installed
    -- typescript was downloaded in an earlier session
    local dir = vim.fn.stdpath('data') .. '/nvim-treesitter-locals/parsers/'
    vim.fn.mkdir(dir, 'p')
    assert(vim.uv.fs_copyfile(stored, dir .. sha256(stored):sub(1, 12) .. '-typescript.so'))
    local uname = vim.uv.os_uname()
    local platform = uname.sysname == 'Darwin' and 'macos-arm64'
      or uname.machine == 'aarch64' and 'linux-arm64'
      or 'linux-x86_64'
    local lock = vim.fn.tempname()
    vim.fn.mkdir(lock .. '/lua/nvim-treesitter-locals', 'p')
    vim.fn.writefile({
      vim.json.encode({
        release = 'v0',
        parsers = { javascript = vim.empty_dict(), go = vim.empty_dict(), typescript = vim.empty_dict() },
        sha256 = { [platform] = { javascript = sha256(fixture), go = ('0'):rep(64), typescript = sha256(stored) } },
      }),
    }, lock .. '/lua/nvim-treesitter-locals/parsers.json')
    vim.opt.runtimepath:prepend(lock)

    vim.system = function(cmd, opts, on_exit)
      if cmd[1] ~= 'curl' then
        return real_system(cmd, opts, on_exit)
      end
      requests[#requests + 1] = cmd[#cmd]
      local output = cmd[vim.fn.index(cmd, '--output') + 2]
      vim.fn.mkdir(vim.fs.dirname(output), 'p')
      assert(vim.uv.fs_copyfile(fixture, output))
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
end)
