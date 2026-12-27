local locals = require('nvim-treesitter-locals.locals')

--- Analyze `src` and describe the symbol at (row, col): "vis defs | refs" with 0-based row:col.
local function sym(lang, src, row, col)
  local parser = vim.treesitter.get_string_parser(src, lang)
  local a = locals.analyze(parser:parse()[1]:root(), src, lang)
  local occ = a:at(row, col)
  if not occ then
    return nil
  end
  local function fmt(list)
    local out = {}
    for _, o in ipairs(list) do
      out[#out + 1] = o.row .. ':' .. o.col
    end
    return table.concat(out, ' ')
  end
  return occ.sym.vis .. ' ' .. fmt(occ.sym.defs) .. ' | ' .. fmt(occ.sym.refs)
end

describe('locals.analyze', function()
  it('keeps a shadowing inner variable out of the outer symbol', function()
    local src = 'id = 1\ndef f():\n    id = 2\n    return id\nprint(id)\n'
    assert.equals('export 0:0 | 4:6', sym('python', src, 0, 0))
    assert.equals('local 2:4 | 3:11', sym('python', src, 3, 11))
  end)

  it("does not resolve a name to another function's local", function()
    local src = 'def f():\n    len = 3\n    return len\n\ndef g(xs):\n    return len(xs)\n'
    assert.equals('extern  | 5:11', sym('python', src, 5, 11))
  end)

  it('finds call sites when starting from the function name', function()
    local src = 'local function helper(a)\n  return a\nend\nprint(helper(1))\nprint(helper(2))\n'
    assert.equals('file 0:15 | 3:6 4:6', sym('lua', src, 0, 15))
  end)

  it('binds by declaration order in declare-before-use languages', function()
    local src = 'local x = 1\ndo\n  local x = x + 1\n  print(x)\nend\nprint(x)\n'
    assert.equals('file 0:6 | 2:12 5:6', sym('lua', src, 2, 12))
    assert.equals('local 2:8 | 3:8', sym('lua', src, 3, 8))
  end)

  it('keeps fields apart from locals of the same name', function()
    local src = 'local uv = 1\nprint(vim.uv, uv)\n'
    assert.equals('file 0:6 | 1:14', sym('lua', src, 0, 6))
    assert.equals('member  | 1:10', sym('lua', src, 1, 10))
  end)

  it('treats assignment to an existing variable as a reference', function()
    local src = 'local n = 0\nlocal function inc()\n  n = n + 1\nend\nG = 1\nprint(G)\n'
    assert.equals('file 0:6 | 2:2 2:6', sym('lua', src, 2, 2))
    assert.equals('export 4:0 | 5:6', sym('lua', src, 5, 6))
  end)
end)
