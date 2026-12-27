-- Extract variable and inline variable. Both are computed as text edits from the syntax tree and
-- only offered when the edited text still parses, so no language needs its own expression rules.

local api = vim.api
local ts = vim.treesitter
local locals = require('nvim-treesitter-locals.locals')
local langs = require('nvim-treesitter-locals.lang')

local M = {}

-- Languages whose top level takes statements.
local SCRIPT = { lua = true, python = true, javascript = true, typescript = true, tsx = true }
-- Node types that hold statements.
local BLOCKS = {
  block = true, statement_block = true, compound_statement = true, statement_list = true, constructor_body = true,
}
-- Code under these runs repeatedly, conditionally or sees names they bind, so it cannot move in
-- front of them (loop headers, comprehensions, match arms, switch cases without a block).
local REBINDS = {
  '^for_', '^while_', '^do_', '^repeat_', '^loop_', 'comprehension$', '^generator_', '^match_arm$', 'case', '^switch_block',
}
-- A statement or expression in one of these fields without a block around it (`if (a) return b;`,
-- `x => x + 1`) has no place for another statement before it.
local BODIES = { body = true, consequence = true, alternative = true }
-- Tokens ending in `=` that assign nothing.
local COMPARE = {
  ['=='] = true, ['!='] = true, ['<='] = true, ['>='] = true, ['==='] = true, ['!=='] = true, ['~='] = true, ['..='] = true,
}
-- Tokens that bind tighter than any operator: a node built from only these needs no parentheses.
local TIGHT = {
  ['.'] = true, [':'] = true, ['::'] = true, ['->'] = true, ['?.'] = true, ['('] = true, [')'] = true, ['['] = true, [']'] = true,
}

local function warn(msg)
  vim.notify('nvim-treesitter-locals: ' .. msg, vim.log.levels.WARN)
  return false
end

--- nil for a buffer without a parser or a locals query, or one the language pack fails on.
---@return TSNode? root, string? lang, tsl.Analysis? analysis
local function tree(bufnr)
  local ok, parser = pcall(ts.get_parser, bufnr, nil, { error = false })
  local t = ok and parser and parser:parse()[1]
  local found, analysis = pcall(locals.get, bufnr)
  if t and found and analysis then
    return t:root(), parser:lang(), analysis
  end
end

--- The named node spanning exactly this range.
local function exact(root, sr, sc, er, ec)
  local node = root:named_descendant_for_range(sr, sc, er, ec)
  if node then
    local a, b, c, d = node:range()
    return a == sr and b == sc and c == er and d == ec and node or nil
  end
end

local function edit(sr, sc, er, ec, text)
  return { range = { start = { line = sr, character = sc }, ['end'] = { line = er, character = ec } }, newText = text }
end

--- The ancestor of `node` (or itself) that sits directly in a block, or nil and why code cannot be
--- put in front of it. The second result of a statement tells whether it is at the top level.
---@param node TSNode
---@return TSNode? statement, string|boolean
local function statement(node)
  local parent = node:parent()
  while parent and parent:parent() and not BLOCKS[parent:type()] do
    for _, pat in ipairs(REBINDS) do
      if parent:type():find(pat) then
        return nil, 'it is inside a loop header, comprehension, match arm or switch case'
      end
    end
    for child, field in parent:iter_children() do
      if BODIES[field] and child:equal(node) then
        return nil, 'it is inside a body without a block'
      end
    end
    node, parent = parent, parent:parent()
  end
  if not parent then
    return nil, 'nothing here'
  end
  return node, parent:parent() == nil
end

--- Whether the variable or place `node` names is written: assigned, incremented, or has its
--- address taken (`&x`, Rust `&mut x`, a C++ reference bound to it).
---@param node TSNode
local function is_write(node)
  local parent = node:parent()
  while parent do
    local first = parent:child(0)
    local shared = parent:type() == 'reference_expression' and parent:child(1):type() ~= 'mutable_specifier'
    if first:type() == '&' and not shared then
      return true
    elseif first:type() == 'reference_declarator' and not first:equal(node) then
      return true -- C++ `int &r = x;`
    end
    local after = false
    for child in parent:iter_children() do
      local t = child:type()
      if child:equal(node) then
        after = true
      elseif not child:named() and (t == '++' or t == '--' or after and t:find('=$') and not COMPARE[t]) then
        return true
      end
    end
    -- `x.f = 1`, `x[i] = 1` and `a, x = 1, 2` write x too
    if not (first:equal(node) or parent:type():find('_list$') or parent:type():find('pattern')) then
      return false
    end
    node, parent = parent, parent:parent()
  end
  return false
end

--- Whether the buffer still parses after `edits`, and the new root.
local function parses(bufnr, root, lang, edits)
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local starts, n = {}, 0
  for i, line in ipairs(lines) do
    starts[i], n = n, n + #line + 1
  end
  starts[#lines + 1] = n
  local function offsets(e)
    local s, f = e.range.start, e.range['end']
    return starts[s.line + 1] + s.character, starts[f.line + 1] + f.character
  end
  edits = vim.list_slice(edits)
  table.sort(edits, function(a, b)
    local as, ae = offsets(a)
    local bs, be = offsets(b)
    return as > bs or as == bs and ae > be
  end)
  local text = table.concat(lines, '\n') .. '\n'
  for _, e in ipairs(edits) do
    local s, f = offsets(e)
    text = text:sub(1, s) .. e.newText .. text:sub(f + 1)
  end
  local new = ts.get_string_parser(text, lang):parse()[1]:root()
  return root:has_error() or not new:has_error(), new
end

--- Whether a variable, function or type of this name exists in the file: a new one could shadow it.
---@param analysis tsl.Analysis
---@param name string
local function taken(analysis, name)
  for _, sym in ipairs(analysis.symbols) do
    if sym.name == name and sym.vis ~= 'member' then
      return true
    end
  end
  return false
end

---@param bufnr integer
---@param range integer[] {start_row, start_col, end_row, end_col}
---@param name? string default: a placeholder
---@return lsp.TextEdit[]? edits, string name_or_why the name used, or why there are no edits
local function extract(bufnr, range, name)
  local root, lang, analysis = tree(bufnr)
  local pack = lang and langs.get(lang)
  if not root or not pack.declare then
    return nil, 'extract variable is not supported here'
  end
  local declare, n = pack.declare, 1
  while not name or n > 1 and taken(analysis, name) do
    name, n = 'extracted' .. (n > 1 and n or ''), n + 1 -- no name given: the first free placeholder
  end
  local keyword = (' ' .. (pack.keywords or '') .. ' '):find(' ' .. name .. ' ', 1, true)
  if keyword or not name:find(pack.ident or '^[%a_\128-\255][%w_\128-\255]*$') then
    return nil, name .. ' is not a usable name'
  elseif taken(analysis, name) then
    return nil, name .. ' is already used in this file'
  end
  local ok, got = pcall(api.nvim_buf_get_text, bufnr, range[1], range[2], range[3], range[4], {})
  local text = ok and table.concat(got, '\n') or ''
  local lead = text:match('^%s*')
  text = vim.trim(text)
  if text == '' then
    return nil, 'nothing selected'
  end
  -- the selection without the whitespace around it
  local _, skipped = lead:gsub('\n', '')
  local sr, sc = range[1] + skipped, skipped > 0 and #lead:match('[^\n]*$') or range[2] + #lead
  local _, rows = text:gsub('\n', '')
  local er, ec = sr + rows, rows > 0 and #text:match('[^\n]*$') or sc + #text

  local node = exact(root, sr, sc, er, ec)
  local occ = analysis:at(sr, sc)
  -- a name being declared or assigned, or the `b` of `a.b`, is no expression of its own
  local bound = occ and occ.end_col == ec and (occ.def or occ.sym.vis == 'member')
  if not node or bound or node:has_error() or node:type():find('assign') or is_write(node) then
    return nil, 'the selection is not one whole expression'
  end
  local stmt, top = statement(node)
  if not stmt then
    return nil, top
  elseif top and not SCRIPT[lang] then
    return nil, 'it is not inside a function'
  end
  local row, col = stmt:range()
  local indent = api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1]:match('^%s*')
  if col ~= #indent then
    return nil, 'the statement around it does not start its line'
  end

  local edits = { edit(row, 0, row, 0, indent .. declare:format(name, text) .. '\n'), edit(sr, sc, er, ec, name) }
  -- the value must parse as what it was (a type, a property name or a statement would not)
  local valid, new = parses(bufnr, root, lang, edits)
  local vcol = #indent + declare:format(name, '\0'):find('\0', 1, true) - 1
  local value = valid and exact(new, row, vcol, row + rows, rows > 0 and ec or vcol + #text)
  if not value or value:type() ~= node:type() then
    return nil, 'the selection is not an expression'
  end
  return edits, name
end

---@param bufnr integer
---@param pos integer[] {row, col}
---@return lsp.TextEdit[]? edits, string? why
local function inline(bufnr, pos)
  local root, lang, analysis = tree(bufnr)
  local occ = root and analysis:at(pos[1], pos[2])
  local sym = occ and occ.sym
  if not sym or (sym.vis ~= 'local' and sym.vis ~= 'file') or #sym.defs ~= 1 then
    return nil, 'not a local variable with one definition'
  elseif #sym.refs == 0 then
    return nil, sym.name .. ' is never used'
  end
  local def = sym.defs[1]
  local name = exact(root, def.row, def.col, def.row, def.end_col)
  if not name then
    return nil, 'no declaration found'
  end
  local stmt, why = statement(name)
  if not stmt then
    return nil, why
  end

  -- the value follows the `=` of the smallest node around the name that has one
  local node, value = name, nil
  while not value and not node:equal(stmt) do
    local parent, after = node:parent(), false
    if parent:type():find('pattern') then
      return nil, sym.name .. ' is destructured'
    end
    for child in parent:iter_children() do
      if child:equal(node) then
        after = true
      elseif after and not child:named() and (child:type() == '=' or child:type() == ':=') then
        value = child:next_named_sibling()
      end
    end
    node = parent
  end
  if not value then
    return nil, sym.name .. ' has no initializer'
  end
  local vsr, vsc, ver, vec = value:range()
  local sr, sc, er, ec = stmt:range()
  local semi = stmt:next_sibling()
  if semi and semi:type() == ';' then
    er, ec = semi:end_()
  end
  local function before(o, row, col)
    return o.row < row or o.row == row and o.col < col
  end
  local declared = 0
  for _, o in ipairs(analysis.occs) do
    if o.def and not before(o, sr, sc) and before(o, vsr, vsc) then
      declared = declared + 1
    end
  end
  -- the statement must be this declaration and nothing else (not `for i = 1, n`, `if x := f(); x`)
  local rest = table.concat(api.nvim_buf_get_text(bufnr, ver, vec, er, ec, {}), '\n')
  if declared ~= 1 or not rest:find('^%s*;?$') then
    return nil, 'the declaration of ' .. sym.name .. ' declares more than this one name'
  end

  local function written(o)
    local n = exact(root, o.row, o.col, o.row, o.end_col)
    return n ~= nil and is_write(n)
  end
  -- Names the value is computed from must keep their value up to the uses. Members are matched by
  -- name only, so they are not checked; a later definition only counts for locals (functions and
  -- globals are often defined further down).
  for _, o in ipairs(analysis.occs) do
    if o.sym.vis ~= 'member' and not before(o, vsr, vsc) and before(o, ver, vec) then
      for _, list in ipairs({ o.sym.defs, o.sym.refs }) do
        for _, later in ipairs(list) do
          if not before(later, er, ec) and (later.def and o.sym.vis == 'local' or written(later)) then
            return nil, o.sym.name .. ' changes after ' .. sym.name .. ' is set'
          end
        end
      end
    end
  end

  local text = ts.get_node_text(value, bufnr)
  while value:child_count() == 1 do
    value = value:child(0) -- a list of one (`expression_list`) is that one
  end
  local first, last = value:child(0), value:child(value:child_count() - 1)
  local atom = not value:type():find('lambda') and not value:type():find('closure')
  local function bracket(n)
    return not n:named() and n:type():find('^%p+$') ~= nil
  end
  if first and not (bracket(first) and bracket(last)) then -- `(a + b)`, `{ 1, 2 }`, `"s"` are atoms
    atom = atom and first:named()
    for child in value:iter_children() do
      atom = atom and (child:named() or TIGHT[child:type()] or false)
    end
  end
  text = atom and text or '(' .. text .. ')'

  local lines = api.nvim_buf_get_lines(bufnr, sr, er + 1, false)
  local alone = not lines[1]:sub(1, sc):find('%S') and not lines[#lines]:sub(ec + 1):find('%S')
  local gap = #lines[#lines]:match('^%s*', ec + 1)
  local edits = { alone and edit(sr, 0, er + 1, 0, '') or edit(sr, sc, er, ec + gap, '') }
  for _, ref in ipairs(sym.refs) do
    if written(ref) then
      return nil, sym.name .. ' is written after it is set'
    end
    edits[#edits + 1] = edit(ref.row, ref.col, ref.row, ref.end_col, text)
  end
  if not parses(bufnr, root, lang, edits) then
    return nil, 'the result would not parse'
  end
  return edits
end

local function apply(bufnr, edits, why)
  if not edits then
    return warn(why)
  elseif not vim.bo[bufnr].modifiable then
    return warn('the buffer is not modifiable')
  end
  vim.lsp.util.apply_text_edits(edits, bufnr, 'utf-8')
  return true
end

--- Put the selected expression in a new local variable declared before the statement it is in.
---@param bufnr? integer
---@param range? integer[] {start_row, start_col, end_row, end_col}, 0-based, end-exclusive
---  (default: the visual selection)
---@param name? string asked for when omitted
---@return boolean applied false also when the name prompt is answered later (an asynchronous vim.ui.input)
function M.extract_variable(bufnr, range, name)
  bufnr = (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
  if not range then
    if bufnr == api.nvim_get_current_buf() and vim.fn.mode():find('^[vV\22]') then
      vim.cmd('normal! \27') -- the marks are only set once visual mode ends
    end
    local s, e = api.nvim_buf_get_mark(bufnr, '<'), api.nvim_buf_get_mark(bufnr, '>')
    local line = api.nvim_buf_get_lines(bufnr, e[1] - 1, e[1], false)[1] or ''
    local ec = e[2] < #line and e[2] + 1 + vim.str_utf_end(line, e[2] + 1) or #line
    range = { s[1] - 1, s[2], e[1] - 1, ec }
  end
  if name then
    return apply(bufnr, extract(bufnr, range, name))
  end
  local edits, placeholder = extract(bufnr, range)
  if not edits then
    return warn(placeholder)
  end
  local applied = false
  vim.ui.input({ prompt = 'Variable name: ', default = placeholder }, function(input)
    if input and input ~= '' and api.nvim_buf_is_valid(bufnr) then
      applied = apply(bufnr, extract(bufnr, range, input))
    end
  end)
  return applied
end

--- Replace every use of the local variable under the cursor with its initializer and delete its
--- declaration. Refused when the variable, or a name its value is computed from, is written later.
---@param bufnr? integer
---@param pos? integer[] {row, col}, 0-based (default: the cursor)
---@return boolean applied
function M.inline_variable(bufnr, pos)
  bufnr = (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
  if not pos then
    pos = api.nvim_win_get_cursor(0)
    pos[1] = pos[1] - 1
  end
  return apply(bufnr, inline(bufnr, pos))
end

M.lsp = {
  capabilities = { codeActionProvider = { codeActionKinds = { 'refactor.extract', 'refactor.inline' } } },
  handlers = {
    ['textDocument/codeAction'] = function(bufnr, params, reply)
      local s, e = params.range.start, params.range['end']
      local actions = {}
      local function offer(title, kind, compute)
        local wanted = not (params.context and params.context.only)
        for _, only in ipairs(params.context and params.context.only or {}) do
          wanted = wanted or kind == only or vim.startswith(kind, only .. '.')
        end
        local edits = wanted and compute()
        if edits then
          actions[#actions + 1] = { title = title, kind = kind, edit = { changes = { [params.textDocument.uri] = edits } } }
        end
      end
      if s.line ~= e.line or s.character ~= e.character then
        offer('Extract variable', 'refactor.extract', function()
          return (extract(bufnr, { s.line, s.character, e.line, e.character }))
        end)
      end
      offer('Inline variable', 'refactor.inline', function()
        return (inline(bufnr, { s.line, s.character }))
      end)
      reply(actions)
    end,
  },
}

return M
