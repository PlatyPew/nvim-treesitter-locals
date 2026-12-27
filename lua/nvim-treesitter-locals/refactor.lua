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
local LOOPS = { 'for_', '^while_', '^do_', '^repeat_', '^loop_', 'comprehension$', '^generator_expression$' }
-- Parts of a `for` that are evaluated once, before the first round.
local ONCE = { for_generic_clause = true, for_numeric_clause = true, range_clause = true }
local FUNCTIONS = { '^function_[de]', '^generator_function', '^arrow_', '^func_literal', '^method_d', 'lambda', 'closure', '^class_body' }
-- Code under these, as under loops and functions, runs conditionally or sees names they bind, so it
-- cannot move in front of them.
local REBINDS = { '^match_arm$', 'case', '^switch_block' }
-- What runs code, and what makes a new object: writing one of these twice does it twice.
local CALLS = { 'call', 'invocation', '^new_', 'creation', '^macro', '^await', '^yield', '^try_', '^<%-$' }
local ALLOCATES = { '^table_constructor$', '^list$', '^dictionary$', '^set$', '^object$', '^array$', '^composite_literal$' }
-- What can fail when the test in front of it is skipped: `p && *p`, `i < n and a[i]`.
local ACCESSES = {
  'member_ex', 'field_ex', 'field_access', 'attribute$', 'index_ex', 'array_access', '^subscript', 'selector_ex', 'slice_ex',
  'pointer_ex', 'dereference', 'null_coercion', 'type_assertion', '^%*$',
}
local SHORT_CIRCUIT = { ['and'] = true, ['or'] = true, ['&&'] = true, ['||'] = true, ['??'] = true, ['orelse'] = true, ['catch'] = true }
-- Expressions a declaration without a type cannot hold.
local UNTYPED = {
  java = { lambda_expression = true, method_reference = true, array_initializer = true, null_literal = true },
  go = { ['nil'] = true },
  c = { initializer_list = true },
  cpp = { initializer_list = true },
}
-- Kinds of names that are values too in SCRIPT languages and Zig, but not elsewhere.
local TYPES = { class = true, type = true, interface = true, enum = true, namespace = true, import = true, typeparam = true }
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

local function matches(node, patterns)
  local node_type = node:type()
  return vim.iter(patterns):any(function(pat)
    return node_type:find(pat) ~= nil
  end)
end

--- Whether evaluating `node` involves one of the node types: the body of a function inside it only
--- counts when `node` is that body. `before` ({row, col}) leaves out what ends after it.
local function involves(node, patterns, before)
  local row, col = node:end_()
  if matches(node, patterns) and not (before and (row > before[1] or row == before[1] and col > before[2])) then
    return true
  end
  for child in node:iter_children() do
    if not matches(child, FUNCTIONS) and involves(child, patterns, before) then
      return true
    end
  end
  return false
end

--- The ancestor of `node` (or itself) that sits directly in a block, or nil and why code cannot be
--- put in front of it. The second result of a statement tells whether it is at the top level.
---@param node TSNode
---@return TSNode? statement, string|boolean
local function statement(node)
  local parent = node:parent()
  while parent and parent:parent() and not BLOCKS[parent:type()] do
    if matches(parent, LOOPS) or matches(parent, REBINDS) then
      return nil, 'it is inside a loop header, comprehension, match arm or switch case'
    elseif matches(parent, FUNCTIONS) then
      return nil, 'it is part of a function or class without a block around it'
    end
    for child, field in parent:iter_children() do
      -- (the `body` of a Go composite literal holds no statements)
      if BODIES[field] and child:equal(node) and parent:type() ~= 'composite_literal' then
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

--- Whether JavaScript code at `node` is the start of a statement or arrow function body, where `{`
--- opens a block and `function` declares.
---@param node TSNode
local function leads(node)
  local parent = node:parent()
  while parent and parent:child(0):equal(node) and parent:type() ~= 'expression_statement' do
    node, parent = parent, parent:parent()
  end
  return parent ~= nil and (parent:type() == 'expression_statement' or parent:type() == 'arrow_function' and langs.is_field(node, 'body'))
end

--- Whether the variable or place `node` names is written: assigned, incremented, or has its
--- address taken (`&x`, Rust `&mut x`, a C++ reference bound to it).
---@param node TSNode
local function is_write(node)
  local parent = node:parent()
  while parent do
    local first = parent:child(0)
    if parent:type() == 'delete_statement' then
      return true
    elseif parent:type() == 'field' and first:type() == '[' then
      return false -- Lua `{ [k] = 1 }` reads k
    end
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

--- The syntax tree after `edits`, or nil when they break the syntax. `at(i, skip)` is the position
--- of the text put in by the i-th edit, `skip` bytes into it.
---@return TSNode? root, (fun(i: integer, skip?: integer): integer, integer)? at
local function rewrite(bufnr, root, lang, edits)
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local starts, n = {}, 0
  for i, line in ipairs(lines) do
    starts[i], n = n, n + #line + 1
  end
  starts[#lines + 1] = n
  local order = {}
  for i, e in ipairs(edits) do
    local s, f = e.range.start, e.range['end']
    order[i] = { i = i, s = starts[s.line + 1] + s.character, f = starts[f.line + 1] + f.character, text = e.newText }
  end
  table.sort(order, function(a, b)
    return a.s < b.s or a.s == b.s and a.f < b.f
  end)
  local old = table.concat(lines, '\n') .. '\n'
  local out, from, size, offsets = {}, 0, 0, {}
  for _, e in ipairs(order) do
    out[#out + 1] = old:sub(from + 1, e.s)
    offsets[e.i] = size + #out[#out]
    out[#out + 1] = e.text
    size, from = offsets[e.i] + #e.text, e.f
  end
  local text = table.concat(out) .. old:sub(from + 1)
  local new = ts.get_string_parser(text, lang):parse()[1]:root()
  if new:has_error() and not root:has_error() then
    return nil
  end
  return new, function(i, skip)
    local head = text:sub(1, offsets[i] + (skip or 0))
    return select(2, head:gsub('\n', '')), #head:match('[^\n]*$')
  end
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

--- Whether evaluating `node` depends on a test in the same statement: a branch of a conditional
--- expression, the right side of `and`.
---@param node TSNode
---@param stmt TSNode
local function guarded(node, stmt)
  while not node:equal(stmt) do
    local parent, before = node:parent(), node:prev_sibling()
    while before and before:type():find('comment') do
      before = before:prev_sibling()
    end
    local token = before and before:type()
    if SHORT_CIRCUIT[token] then
      return true
    elseif parent:type():find('^ternary') or parent:type():find('^conditional') or parent:type() == 'if_expression' then
      -- the test itself always runs: it comes first, or after `if`
      local test = langs.is_field(node, 'condition') or token == 'if' or token == '('
      if not test then
        return true
      end
    end
    node = parent
  end
  return false
end

--- Whether `node` stands for several values: the only expression behind `v, ok :=`, or behind the
--- `return` of a function with several results.
---@param node TSNode
local function multiple(node, bufnr)
  local parent = node:parent()
  while parent:type():find('_list$') and parent:named_child_count() == 1 do
    node, parent = parent, parent:parent()
  end
  if parent:type() == 'return_statement' then
    while parent and not parent:field('result')[1] do
      parent = parent:parent()
    end
    local result = parent and parent:field('result')[1]
    return result ~= nil and result:type() == 'parameter_list' and ts.get_node_text(result, bufnr):find(',', 1, true) ~= nil
  end
  local targets = node:prev_named_sibling()
  -- (Python unpacks one value: its targets are a pattern_list)
  local several = targets and (targets:type() == 'expression_list' or targets:type() == 'variable_list')
  return several and targets:named_child_count() > 1 or #parent:field('name') > 1
end

--- Why `node`, one whole expression in the statement `stmt`, cannot move in front of it.
---@param node TSNode
---@param stmt TSNode
---@param lang string
---@param analysis tsl.Analysis
---@param bufnr integer
---@return string?
local function stuck(node, stmt, lang, analysis, bufnr)
  local ntype, ptype = node:type(), node:parent():type()
  if ptype == 'expression_statement' or ptype == 'go_statement' or ptype == 'defer_statement' then
    return 'it is a statement, which may have no value'
  elseif ntype:find('splat') or ntype:find('spread') or ntype:find('vararg') or ntype:find('variadic') or multiple(node, bufnr) then
    return 'it may stand for several values'
  elseif UNTYPED[lang] and UNTYPED[lang][ntype] then
    return 'its type is only known where it stands'
  end
  -- `local f = a.b; f()` calls without `a`; Python and Go bind it, C has no methods
  local member = ntype == 'member_expression' or ntype == 'subscript_expression' or ntype == 'field_expression'
  if member and lang ~= 'c' and langs.is_field(node, 'function') then
    return 'it is a method, called on an object'
  elseif guarded(node, stmt) and (involves(node, CALLS) or involves(node, ACCESSES)) then
    return 'it only runs when a test before it succeeds'
  end
  local srow, scol = stmt:start()
  local row, col, erow, ecol = node:range()
  local function before(o, r, c)
    return o.row < r or o.row == r and o.col < c
  end
  for _, o in ipairs(analysis.occs) do
    if o.sym.vis ~= 'member' and not before(o, row, col) and before(o, erow, ecol) then
      if o.row == row and o.col == col and o.end_col == ecol and not SCRIPT[lang] and lang ~= 'zig' then
        local package = vim.iter(analysis.imports):any(function(import)
          return (import.name or import.path):match('[^/]*$') == o.sym.name
        end)
        if TYPES[o.sym.kind] or package then
          return o.sym.name .. ' is not a value'
        end
      end
      -- bound by the statement itself: `if x := f(); x > 0`, `if (o) |v| v + 1`
      local first = o.sym.defs[1]
      if first and not before(first, srow, scol) and before(first, row, col) then
        return o.sym.name .. ' does not exist before this statement'
      end
    end
  end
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
  local why = stuck(node, stmt, lang, analysis, bufnr)
  if why then
    return nil, why
  end

  local edits = { edit(row, 0, row, 0, indent .. declare:format(name, text) .. '\n'), edit(sr, sc, er, ec, name) }
  -- the value must parse as what it was, and the name as a variable where the value stood (a type,
  -- a property name or JSX text would not)
  local new, at = rewrite(bufnr, root, lang, edits)
  local vcol = #indent + declare:format(name, '\0'):find('\0', 1, true) - 1
  local value = new and exact(new, row, vcol, row + rows, rows > 0 and ec or vcol + #text)
  local urow, ucol = 0, 0
  if new then
    urow, ucol = at(2)
  end
  local use = new and exact(new, urow, ucol, urow, ucol + #name)
  if not value or value:type() ~= node:type() or not use or use:type() ~= 'identifier' then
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
  local def, pack = sym.defs[1], langs.get(lang)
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
  value = exact(root, vsr, vsc, ver, vec) or value -- a list of one (`expression_list`) is that one
  local sr, sc, er, ec = stmt:range()
  if value:type():find('vararg') then
    return nil, sym.name .. ' may stand for several values'
  elseif lang == 'go' and node:field('type')[1] then
    return nil, sym.name .. ' has a type its value may not have'
  end
  local alone_in = lang == 'python' and stmt:parent():type() == 'block' and vim.iter(stmt:parent():iter_children())
  if alone_in and not alone_in:any(function(c)
    return c:named() and c:type() ~= 'comment' and not c:equal(stmt)
  end) then
    return nil, 'the block would be empty without the declaration'
  end
  for child in stmt:iter_children() do
    -- Rust and Zig only let a variable be mutable when something mutates it
    if child:type() == 'mutable_specifier' or lang == 'zig' and child:type() == 'var' then
      return nil, sym.name .. ' is mutable'
    end
  end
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
    if n and o.sym.vis == 'member' and not n:parent():child(0):equal(n) and n:prev_sibling() and not n:prev_sibling():named() then
      n = n:parent() -- `a.n = 1` writes the whole `a.n`
    end
    return n ~= nil and is_write(n)
  end

  -- how the uses relate to the declaration
  local last, repeated, rebound = stmt, false, false
  local uses = {}
  for i, ref in ipairs(sym.refs) do
    local use = exact(root, ref.row, ref.col, ref.row, ref.end_col)
    if not use then
      return nil, 'a use of ' .. sym.name .. ' was not found'
    elseif is_write(use) then
      return nil, sym.name .. ' is written after it is set'
    end
    uses[i] = use
    while use and not use:parent():equal(stmt:parent()) do
      local parent = use:parent()
      -- what a `for ... in` loop runs over is evaluated once
      local once = langs.is_field(use, 'right') or langs.is_field(use, 'value') or ONCE[use:type()] or ONCE[parent:type()]
      repeated = repeated or matches(parent, FUNCTIONS) or matches(parent, LOOPS) and not (parent:type():find('for_') and once)
      rebound = rebound or parent:type():find('^function') ~= nil or parent:type():find('^method_d') ~= nil
      use = parent
      if not use:parent() then
        break
      end
    end
    last = use
  end
  if rebound and involves(value, { '^this$' }) then
    return nil, '`this` is another object where ' .. sym.name .. ' is used'
  end
  local calls = involves(value, CALLS)
  if (#uses > 1 or repeated) and (calls or involves(value, ALLOCATES)) then
    return nil, 'the value of ' .. sym.name .. ' would be evaluated more than once'
  elseif calls then
    -- ponytail: only other calls count as something the value may depend on, not a field written in
    -- another function they call
    local between = stmt:next_sibling()
    while between do
      if involves(between, CALLS, { uses[1]:start() }) then
        return nil, 'the value of ' .. sym.name .. ' would be evaluated after another call'
      end
      between = between:next_sibling()
    end
  end

  -- Names the value is computed from must mean the same and keep their value up to the uses.
  local lrow, lcol = last:end_()
  for _, o in ipairs(analysis.occs) do
    if not before(o, vsr, vsc) and before(o, ver, vec) then
      local member = o.sym.vis == 'member'
      for _, list in ipairs({ o.sym.defs, o.sym.refs }) do
        for _, later in ipairs(list) do
          local after = not before(later, er, ec)
          if member then
            -- members are matched by name: other functions may write them, so only what lies between
            after = after and before(later, lrow, lcol) and (not o.recv or not later.recv or o.recv == later.recv)
          end
          if after and (later.def and o.sym.vis == 'local' or written(later)) then
            return nil, o.sym.name .. ' changes after ' .. sym.name .. ' is set'
          end
        end
      end
      local lead = api.nvim_buf_get_text(bufnr, o.row, 0, o.row, o.col, {})[1]
      for _, other in ipairs(lead:find('[.:>]%s*$') and {} or analysis.symbols) do
        if other ~= o.sym and other.name == o.sym.name and other.vis ~= 'member' and other.defs[1] then
          for _, ref in ipairs(sym.refs) do
            local s = other.scope or { 0, 0, math.huge, 0 }
            local outer = not before(def, s[1], s[2]) and before(def, s[3], s[4])
            local captured = not before(ref, s[1], s[2]) and before(ref, s[3], s[4])
              -- in a scope around both, only a definition between the two gets in the way
              and (not outer or vim.iter(other.defs):any(function(d)
                return not before(d, ver, vec) and before(d, ref.row, ref.col)
              end))
            if captured then
              return nil, o.sym.name .. ' is something else where ' .. sym.name .. ' is used'
            end
          end
        end
      end
    end
  end
  if lang == 'rust' then -- `println!("{x}")` uses x, but is only text to the parser
    for _, line in ipairs(api.nvim_buf_get_lines(bufnr, er, (sym.scope or { 0, 0, -2 })[3] + 1, false)) do
      if line:find('{' .. sym.name .. '[:}]') then
        return nil, sym.name .. ' is used in a format string'
      end
    end
  end

  local text = ts.get_node_text(value, bufnr)
  local first, last = value:child(0), value:child(value:child_count() - 1)
  local atom = not value:type():find('lambda') and not value:type():find('closure')
  local function bracket(n)
    return not n:named() and n:type():find('^%p+$') ~= nil
  end
  if value:child_count() > 1 and not (bracket(first) and bracket(last)) then -- `(a + b)`, `{ 1, 2 }`, `"s"` are atoms
    atom = atom and first:named()
    for child in value:iter_children() do
      atom = atom and (child:named() or TIGHT[child:type()] or false)
    end
  end

  local lines = api.nvim_buf_get_lines(bufnr, sr, er + 1, false)
  local alone = not lines[1]:sub(1, sc):find('%S') and not lines[#lines]:sub(ec + 1):find('%S')
  local gap = #lines[#lines]:match('^%s*', ec + 1)
  local edits = { alone and edit(sr, 0, er + 1, 0, '') or edit(sr, sc, er, ec + gap, '') }
  local wrapped = {}
  for i, ref in ipairs(sym.refs) do
    -- a Lua call at the end of a list gives all its results, the variable held one
    local parent = uses[i]:parent():type()
    local open = lang == 'lua' and value:type() == 'function_call' and not uses[i]:next_named_sibling()
      and (parent == 'arguments' or parent == 'expression_list' or parent == 'field')
    wrapped[i] = not atom or open
    edits[i + 1] = edit(ref.row, ref.col, ref.row, ref.end_col, wrapped[i] and '(' .. text .. ')' or text)
  end
  local new, at = rewrite(bufnr, root, lang, edits)
  if not new then
    return nil, 'the result would not parse'
  end
  -- the value must still be what it was: not a property name (`{ x }`), a block (`() => {}`), ...
  local _, rows = text:gsub('\n', '')
  for i, use in ipairs(uses) do
    local row, col = at(i + 1, wrapped[i] and 1 or 0)
    local got = exact(new, row, col, row + rows, rows > 0 and vec or col + #text)
    -- (Rust does not parse the arguments of a macro)
    local same = got and got:type() == value:type() and (not wrapped[i] or got:parent():type():find('paren'))
    local opens = pack.group == 'ecma' and not wrapped[i] and (text:find('^{') or text:find('^function') or text:find('^class'))
    if opens and leads(use) or not same and use:parent():type() ~= 'token_tree' then
      return nil, 'a use of ' .. sym.name .. ' cannot be replaced by its value'
    elseif lang == 'java' and value:type() == 'lambda_expression' and langs.is_field(use, 'object') then
      return nil, 'a lambda cannot be called where it stands'
    end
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
