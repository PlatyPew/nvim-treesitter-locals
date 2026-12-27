local symbols = require('nvim-treesitter-locals.symbols')

local FILES = {
  ['a.lua'] = 'local M = {}\nfunction M.greet(name)\n  return name\nend\nfunction Shout(s)\n  return s\nend\nreturn M\n',
  ['b.lua'] = "local a = require('a')\nlocal greet = 1\nprint(a.greet('x'), greet)\nShout('y')\n",
  -- a local that merely shares the name must never be linked
  ['c.lua'] = 'local function f()\n  local Shout = 1\n  return Shout\nend\n',
  -- two modules with a member of the same name, told apart by how they are reached
  ['x.lua'] = 'local M = {}\nfunction M.get() end\nreturn M\n',
  ['y.lua'] = 'local M = {}\nfunction M.get() end\nreturn M\n',
  ['z.lua'] = "local x = require('x')\nlocal y = require('y')\nx.get()\ny.get()\n",
  ['w.lua'] = "local first = require('x')\nlocal second = require('y')\nfirst.get()\n",
  ['p.py'] = 'def greet():\n    pass\n',
  ['q.py'] = 'from p import greet\ngreet()\n',
  ['m.lua'] = 'local M = {}\nfunction M.leaf() end\nlocal function helper()\n  M.leaf()\nend\nfunction M.top()\n  helper()\n  M.leaf()\nend\nreturn M\n',
}

local root

local function open(name)
  vim.cmd.edit(root .. '/' .. name)
  vim.bo.filetype = name:match('%.py$') and 'python' or 'lua'
  return vim.api.nvim_get_current_buf()
end

--- Call an async `symbols` function and return what it passes to its callback.
local function await(fn, ...)
  local res
  local args = { ... }
  args[#args + 1] = function(...)
    res = { ... }
  end
  fn(unpack(args))
  assert(vim.wait(5000, function()
    return res ~= nil
  end), 'timed out')
  return unpack(res)
end

local function fmt(locs)
  local out = {}
  for _, l in ipairs(locs) do
    out[#out + 1] = vim.fs.basename(l.file) .. ':' .. l.row .. ':' .. l.col
  end
  table.sort(out)
  return table.concat(out, ' ')
end

describe('workspace', function()
  before_each(function()
    root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/.git', 'p')
    root = vim.uv.fs_realpath(root)
    for name, text in pairs(FILES) do
      local f = assert(io.open(root .. '/' .. name, 'w'))
      f:write(text)
      f:close()
    end
    require('nvim-treesitter-locals').setup({ cross_file = true, lsp = true })
  end)

  after_each(function()
    vim.cmd('silent! %bwipeout!')
    vim.fn.delete(root, 'rf')
  end)

  it('jumps to definitions in other files', function()
    local buf = open('b.lua')
    assert.equals('a.lua:1:11', fmt(await(symbols.definition, buf, { 2, 8 })))
    assert.equals('a.lua:4:9', fmt(await(symbols.definition, buf, { 3, 0 })))
  end)

  it('finds references across files without same-named locals', function()
    local buf = open('a.lua')
    assert.equals('a.lua:4:9 b.lua:3:0', fmt(await(symbols.references, buf, { 4, 9 })))
  end)

  it('tells same-named members of different modules apart', function()
    assert.equals('x.lua:1:11', fmt(await(symbols.definition, open('z.lua'), { 2, 2 })))
    -- an alias is followed through the import it was bound by
    assert.equals('x.lua:1:11', fmt(await(symbols.definition, open('w.lua'), { 2, 6 })))
    assert.equals('w.lua:2:6 x.lua:1:11 z.lua:2:2', fmt(await(symbols.references, open('x.lua'), { 1, 11 })))
  end)

  it('separates the declaration (an import) from the definition', function()
    local buf = open('q.py')
    assert.equals('p.py:0:4', fmt(await(symbols.definition, buf, { 1, 0 })))
    assert.equals('q.py:0:14', fmt(await(symbols.declaration, buf, { 1, 0 })))
  end)

  it('lists incoming and outgoing calls by function', function()
    local buf = open('m.lua')
    local function calls(list)
      local out = {}
      for _, call in ipairs(list) do
        out[#out + 1] = call.item.name .. '@' .. call.ranges[1].row .. ':' .. call.ranges[1].col
      end
      table.sort(out)
      return table.concat(out, ' ')
    end
    assert.equals('helper@3:4 top@7:4', calls(await(symbols.incoming_calls, buf, { 1, 11 })))
    assert.equals('helper@6:2 leaf@7:4', calls(await(symbols.outgoing_calls, buf, { 5, 11 })))
  end)

  it('uses unsaved buffer contents', function()
    local b = open('b.lua')
    vim.api.nvim_buf_set_lines(b, -1, -1, false, { "Shout('z')" })
    local a = open('a.lua')
    assert.equals('a.lua:4:9 b.lua:3:0 b.lua:4:0', fmt(await(symbols.references, a, { 4, 9 })))
  end)

  it('renames across files and rejects unusable names', function()
    local buf = open('a.lua')
    local err, locs = await(symbols.rename, buf, { 4, 9 }, 'Yell')
    assert.is_nil(err)
    assert.equals('a.lua:4:9 b.lua:3:0', fmt(locs))
    assert.is_string((await(symbols.rename, buf, { 4, 9 }, 'end')))
    assert.is_string((await(symbols.rename, buf, { 4, 9 }, '1x')))
    -- `s` would be captured by the parameter of the same name
    assert.is_string((await(symbols.rename, buf, { 4, 15 }, 'Shout')))
  end)

  it('answers LSP requests through the in-process server', function()
    local buf = open('b.lua')
    assert(vim.wait(2000, function()
      return #vim.lsp.get_clients({ bufnr = buf, name = 'ts-locals' }) > 0
    end), 'server did not attach')
    local params = { textDocument = { uri = vim.uri_from_bufnr(buf) }, position = { line = 3, character = 0 } }
    local res = vim.lsp.buf_request_sync(buf, 'textDocument/definition', params, 5000)
    local _, reply = next(res)
    assert.equals(vim.uri_from_fname(root .. '/a.lua'), reply.result[1].uri)
    assert.same({ line = 4, character = 9 }, reply.result[1].range.start)

    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    vim.lsp.buf.rename('Yell')
    assert(vim.wait(5000, function()
      return vim.api.nvim_buf_get_lines(buf, 3, 4, false)[1] == "Yell('y')"
    end), 'rename was not applied')
    local a = vim.fn.bufnr(root .. '/a.lua')
    assert.equals('function Yell(s)', vim.api.nvim_buf_get_lines(a, 4, 5, false)[1])
  end)
end)
