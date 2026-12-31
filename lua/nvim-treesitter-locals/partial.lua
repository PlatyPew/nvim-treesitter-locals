-- The symbol table of a buffer while somebody types in one function or class of it: only that one is
-- analyzed again, what the rest of the file says stays as it was in the last full analysis. For completion and
-- signature help only: it does not hold the uses in the rest of the file, only whether there are any.
--
-- The rest can stay as it is when its text and its nodes are the same as then, and when what is typed in
-- still defines the same for others: top-level names, members, imports, types. All of that is compared.

local locals = require('nvim-treesitter-locals.locals')

local M = {}

---@class tsl.Part
---@field first integer rows to analyze
---@field last integer
---@field top tsl.Top
---@field syms fun(into: tsl.Symbol[]): table<string, tsl.Symbol[]> like those of `top`, as copies without what stands in these
---  rows; those that are asked for are added to `into`
---@field members fun(into: tsl.Symbol[]): table<string, tsl.Symbol>
---@field externs fun(into: tsl.Symbol[]): table<string, tsl.Symbol>
---@field imports fun(own: tsl.Import[]): tsl.Import[]?, table<integer, tsl.Import>? those of the whole file, and those of these
---  rows by their number there; nil when these are not the same as before

---@class tsl.Whole the last full analysis
---@field bufnr integer
---@field root TSNode
---@field text string
---@field analysis tsl.Analysis
---@field rest? tsl.Rest

---@class tsl.Rest what it says about the rows around a part
---@field first integer
---@field last integer
---@field was integer the last row of the part at the time of the full analysis
---@field nodes TSNode[] top-level ones
---@field defines string
---@field symbols tsl.Symbol[]
---@field from table<tsl.Symbol, tsl.Symbol> by that of the full analysis
---@field names table<string, true> all names in these rows
---@field exports? table<string, true>

M.behind = false -- all of a buffer was analyzed since completion last looked at its entry in the index
local whole ---@type tsl.Whole?
local typed ---@type tsl.Whole? the last one of a text in which a call was closed: it stays that while arguments are typed
local params ---@type vim.treesitter.Query?

-- Top-level nodes worth it. What is typed in others (a type, a table) can change what the rest means in more
-- ways than are compared.
-- ponytail: methods in a class or namespace that is most of its file gain nothing: that needs its scope
-- to be kept as well.
local TYPES = require('nvim-treesitter-locals.lang').set(
  'function_definition function_declaration generator_function_declaration function_item method_declaration impl_item'
    .. ' class_definition class_declaration decorated_definition template_declaration'
)
-- Kinds of local names that code elsewhere may be told apart by.
local LOCAL = { class = true, type = true, interface = true, enum = true, namespace = true }

local function rows(node)
  local first, _, last, col = node:range()
  return first, col == 0 and last > first and last - 1 or last
end

--- The rows of the top-level node around `row` and of what shares a line with it.
---@param root TSNode
---@param row integer
---@return integer? first, integer? last
---@return integer? from, integer? to bytes: the start of the first row, the end of the last node
local function part_at(root, row)
  local first, last, start, stop, wanted
  for child in root:iter_children() do
    local from, to = rows(child)
    if last and from > last then
      if row <= last then
        break
      end
      last = nil
    end
    if not last then
      local _, col, byte = child:start()
      first, last, start, wanted = from, to, byte - col, false
    end
    last, stop = math.max(last, to), select(3, child:end_())
    local decl = child:type() == 'export_statement' and child:field('declaration')[1] or child
    local value = decl:type() == 'lexical_declaration' and decl:named_child(0):field('value')[1]
    wanted = wanted or TYPES[decl:type()] or value and value:type():find('function') ~= nil
  end
  if wanted and first <= row and row <= last then
    return first, last, start, stop
  end
end

--- Whether two nodes are the same but for their positions and for names. Neovim parses only what changed and
--- keeps the other nodes, with their ids.
---@param a TSNode
---@param b TSNode
---@param row? integer where the text differs, if it does
---@return boolean
function M.same(a, b, row)
  if a:id() == b:id() then
    return true
  elseif
    a:type() ~= b:type()
    or a:child_count() ~= b:child_count()
    or a:missing() ~= b:missing()
  then
    return false
  elseif not row or b:end_() < row or b:start() > row then
    if a:byte_length() ~= b:byte_length() then
      return false
    elseif not a:has_error() and not b:has_error() then
      return true -- the same text without an error is the same
    end
  end
  local others = b:iter_children()
  for child in a:iter_children() do
    if not M.same(child, others(), row) then
      return false
    end
  end
  return true
end

--- The top-level nodes around these rows, nil when one is only partly in them.
---@param root TSNode
---@param first integer
---@param last integer
---@return TSNode[]?
local function around(root, first, last)
  local out = {}
  for child in root:iter_children() do
    local from, to = rows(child)
    if to < first or from > last then
      out[#out + 1] = child
    elseif from < first or to > last then
      return nil
    end
  end
  return out
end

--- Everything these rows define that code elsewhere can see.
---@param analysis tsl.Analysis
---@param first integer
---@param last integer
---@return string
local function defines(analysis, first, last)
  local out = {}
  for _, sym in ipairs(analysis.symbols) do
    for _, def in ipairs((sym.vis ~= 'local' or LOCAL[sym.kind]) and sym.defs or {}) do
      if first <= def.row and def.row <= last then
        local recv = (def.recv or ''):gsub('([@:])%d+', '%1') -- owners without a name are told by their position
        out[#out + 1] = table.concat(
          { sym.name, sym.ns or '', sym.vis == 'local' and '' or 'top', def.kind or sym.kind, recv },
          ' '
        )
      end
    end
  end
  for owner, bases in pairs(analysis.lang == 'python' and analysis.bases or {}) do -- (that pack looks members up in them)
    if bases.at and first <= bases.at[1] and bases.at[1] <= last then
      out[#out + 1] = owner .. ' < ' .. table.concat(bases, ' ')
    end
  end
  table.sort(out)
  return table.concat(out, '\n')
end

--- What the last full analysis says about the rows around `first` to `was`, moved to where they are when
--- the part ends in row `last`.
---@param first integer
---@param last integer
---@param was integer
---@param start integer byte where the part starts
---@return tsl.Rest?
local function rest_of(first, last, was, start)
  local nodes = around(whole.root, first, was)
  if not nodes then
    return nil
  end
  local rest =
    { first = first, last = last, was = was, nodes = nodes, symbols = {}, from = {}, names = {} }
  rest.defines = defines(whole.analysis, first, was)
  local move = last - was

  local function outside(occ)
    return occ.row < first or occ.row > was
  end
  -- an owner told by a position (`t@120`, `@7:4`) below is not the one that has this position now
  local function owner(name)
    local at = tonumber(name and name:match('[@:](%d+)'))
    return at and at >= (name:find('^@%d') and first or start) and name .. '?' or name -- (a row there, else a byte)
  end
  local function moved(def)
    if def.row < first then
      return def
    end
    local range = def.range
    return setmetatable({
      row = def.row + move,
      range = range and { range[1] + move, range[2] + move },
      recv = owner(def.recv),
      own = owner(def.own),
    }, { __index = def })
  end
  for name in pairs(whole.analysis.exports or {}) do
    rest.exports = rest.exports or {}
    rest.exports[owner(name)] = true
  end

  local hidden = {} -- names of locals: not seen from the part, but they tell that `x.` is not the module x
  for _, sym in ipairs(whole.analysis.symbols) do
    local defs, refs = {}, {}
    for _, def in ipairs(sym.defs) do
      if outside(def) then
        defs[#defs + 1] = moved(def)
      end
    end
    for _, ref in ipairs(sym.refs) do
      -- the first one, and those that say something about the definitions (a constructor, `@name.setter`)
      if (not refs[1] or ref.range or ref.embed or ref.lex) and outside(ref) then
        refs[#refs + 1] = moved(ref)
      end
    end
    if refs[1] or defs[1] then
      rest.names[sym.name] = true
      local shown = sym.vis ~= 'local' or sym.kind == 'field' or sym.kind == 'method'
      if shown or defs[1] and not hidden[sym.name] then
        hidden[sym.name] = hidden[sym.name] or not shown
        local copy = {
          name = sym.name,
          kind = sym.kind,
          vis = sym.vis,
          ns = sym.ns,
          module = sym.module,
          scope = sym.scope and { -1, 0, -1, 0 },
          from = sym.from,
          s0 = sym.s0,
          defs = defs,
          refs = refs,
          imports = sym.imports,
        }
        copy.later = defs[1] and defs[1].row > last or nil
        -- whether a definition of the part comes first
        copy.second = sym.defs[1] and not outside(sym.defs[1]) or nil
        rest.symbols[#rest.symbols + 1], rest.from[sym] = copy, copy
      end
    end
  end
  return rest
end

--- The symbols of the whole file from those of the part and of the rest.
---@param rest tsl.Rest
---@param symbols tsl.Symbol[] of the part
---@param copies table<tsl.Symbol, tsl.Symbol> by that of the rest
---@return tsl.Symbol[]
local function merge(rest, symbols, copies)
  local own, seen, new = {}, {}, {}
  for _, copy in pairs(copies) do
    own[copy] = true
  end
  for _, sym in ipairs(symbols) do
    if not own[sym] then
      new[#new + 1] = sym
      -- a top-level name that only the part defines: the uses elsewhere are its own
      if sym.vis ~= 'local' and sym.vis ~= 'member' and sym.defs[1] then
        local key = sym.ns and sym.ns .. ':' .. sym.name or sym.name
        local n = 0
        for _, candidate in ipairs(whole.analysis.top.syms[key] or {}) do
          local other = rest.from[candidate]
          if not (other and other.defs[1]) then
            n = n + 1
            if n == (seen[key] or 0) + 1 and other then
              copies[other] = sym
              vim.list_extend(sym.refs, other.refs)
            end
          end
        end
        seen[key] = (seen[key] or 0) + 1
      end
    end
  end
  local out = {}
  for _, sym in ipairs(rest.symbols) do
    local copy = copies[sym]
    if copy and own[copy] and sym.second and #copy.defs > #sym.defs then
      table.insert(copy.defs, 1, table.remove(copy.defs, #sym.defs + 1))
    end
    out[#out + 1] = not copy and sym or own[copy] and copy or nil
  end
  return vim.list_extend(out, new)
end

--- Remember a full analysis for M.analyze.
---@param bufnr integer
---@param root TSNode
---@param text string
---@param analysis tsl.Analysis?
function M.keep(bufnr, root, text, analysis)
  M.behind = true
  whole = analysis and { bufnr = bufnr, root = root, text = text, analysis = analysis }
end

--- The analysis of a buffer whose text changed only around `row` since the last full one.
---@param bufnr integer
---@param root TSNode
---@param text string
---@param lang string
---@param row integer
---@param col integer where the word at the cursor starts
---@return tsl.Analysis? nil when it takes a full one
function M.analyze(bufnr, root, text, lang, row, col)
  if not whole or whole.bufnr ~= bufnr or whole.analysis.lang ~= lang or lang == 'java' then
    return nil -- (the Java pack collects the variables of a file while it goes through all of it)
  end
  local first, last, start, stop = part_at(root, row)
  if not first or last - first > root:end_() / 2 then
    return nil -- it would take as long
  end
  -- the text around these rows is the same
  local after = text:sub(
    (stop > 0 and text:sub(stop, stop) == '\n' and stop or text:find('\n', stop + 1, true)) + 1
  )
  local old = whole.text:sub(start + 1, #whole.text - #after)
  if whole.text ~= text:sub(1, start) .. old .. after or old ~= '' and old:sub(-1) ~= '\n' then
    return nil
  end
  local was = first + select(2, old:gsub('\n', '')) - 1
  local rest = whole.rest
  if not rest or rest.first ~= first or rest.last ~= last or rest.was ~= was then
    rest = rest_of(first, last, was, start)
    whole.rest = rest
  end
  local nodes = rest and around(root, first, last) or {}
  if not rest or #nodes ~= #rest.nodes then
    return nil
  end
  for i, node in ipairs(nodes) do
    if not M.same(rest.nodes[i], node) then
      return nil
    end
  end

  local top, copies = whole.analysis.top, {} ---@type tsl.Top, table<tsl.Symbol, tsl.Symbol>
  local function lazy(into, find)
    local function copy(sym)
      local new = copies[sym]
      if not new then
        new = setmetatable(
          { defs = vim.list_slice(sym.defs), refs = vim.list_slice(sym.refs) },
          { __index = sym }
        )
        copies[sym], into[#into + 1] = new, new
      end
      return new
    end
    return setmetatable({}, {
      __index = function(names, name)
        names[name] = find(name, copy)
        return rawget(names, name)
      end,
    })
  end
  local analysis = locals.analyze(root, text, lang, {
    first = first,
    last = last,
    top = top,
    syms = function(into)
      return lazy(into, function(name, copy)
        local list = {}
        for _, sym in ipairs(top.syms[name] or {}) do
          sym = rest.from[sym]
          if sym and sym.defs[1] and not (sym.from and sym.later) then
            list[#list + 1] = copy(sym)
          end
        end
        return list[1] and list
      end)
    end,
    members = function(into)
      return lazy(into, function(name, copy)
        local sym = rest.from[top.members[name]]
        return sym and copy(sym)
      end)
    end,
    externs = function(into)
      return lazy(into, function(name, copy)
        local sym = rest.from[top.externs[name]]
        return sym and copy(sym)
      end)
    end,
    imports = function(own)
      local all, by_number, n = {}, {}, 0
      for i, import in ipairs(whole.analysis.imports) do
        local at = import.path_pos and import.path_pos[1]
        if at and first <= at and at <= was then
          n = n + 1
          local new = own[n]
          if
            not new
            or new.path ~= import.path
            or new.name ~= import.name
            or new.item ~= import.item
          then
            return nil
          end
          import, by_number[i] = new, new
        end
        all[i] = import
      end
      if n == #own then
        return all, by_number
      end
    end,
  })
  if not analysis or defines(analysis, first, last) ~= rest.defines then
    return nil
  end
  if lang == 'python' then -- `f(name=1)` elsewhere defines the parameter that the parser does not see
    params = params or vim.treesitter.query.parse(lang, '(parameters) @parameters')
    for _, node in params:iter_captures(root, text, first, last + 1) do
      if node:has_error() then
        return nil
      end
    end
  end
  local occ = lang == 'python' and analysis:at(row, col)
  if occ and occ.def and occ.sym.kind == 'parameter' and rest.names[occ.sym.name] then
    return nil -- `f(name=1)` elsewhere is a use of the parameter
  end

  for name in pairs(analysis.exports or {}) do
    if not (rest.exports or {})[name] then
      return nil
    end
  end
  analysis.exports, analysis.symbols = rest.exports, merge(rest, analysis.symbols, copies)
  analysis.part = true
  local full, at = whole.analysis, analysis.at
  --- (elsewhere in the file, what the full analysis found there)
  function analysis:at(line, column)
    local found = at(self, line, column)
    if found or first <= line and line <= last then
      return found
    end
    local old = full:at(line > last and line - last + was or line, column)
    local sym = old and rest.from[old.sym]
    return sym and setmetatable({ sym = copies[sym] or sym, row = line }, { __index = old }) or nil
  end
  for name, own in pairs(analysis.bases) do
    local old = whole.analysis.bases[name]
    if old and (own.impls or old.impls) then -- Rust: the traits of the other `impl`s
      local all = vim.list_slice(own)
      for _, base in ipairs(old) do
        all[#all + 1] = not vim.list_contains(own, base) and base or nil
      end
      all.at, all.several = own.at or old.at, own.several or old.several
      all.impls = vim.list_extend(vim.list_slice(own.impls or {}), old.impls or {})
      analysis.bases[name] = all
    end
  end
  analysis.bases = vim.tbl_extend('keep', analysis.bases, whole.analysis.bases)
  local spaces, move = analysis.spaces or {}, last - was
  for _, space in ipairs(whole.analysis.spaces or {}) do
    if space[1] < first or space[1] > was then
      local by = space[1] < first and 0 or move
      spaces[#spaces + 1] = { space[1] + by, space[2], space[3] + by, space[4], space[5], space[6] }
    end
  end
  analysis.spaces = spaces[1] and locals.sort(spaces)
  return analysis
end

--- `text` with `new` in place of what is between two positions, and its tree.
---@param tree TSTree of `text`
---@param text string
---@param from integer[] row, column and byte
---@param to integer[]
---@param new string
---@param lang string
---@return string, TSNode
function M.replace(tree, text, from, to, new, lang)
  text = text:sub(1, from[3]) .. new .. text:sub(to[3] + 1)
  local _, lines = new:gsub('\n', '')
  local col = #new:match('[^\n]*$') + (lines == 0 and from[2] or 0)
  -- Neovim parses only what changed in a buffer, but has no public function to do so in a string
  local ok, root = pcall(function()
    tree = tree:edit(
      from[3],
      to[3],
      from[3] + #new,
      from[1],
      from[2],
      to[1],
      to[2],
      from[1] + lines,
      col
    )
    return (vim._create_ts_parser(lang):parse(tree, text, true))
  end)
  return text, (ok and root or vim.treesitter.get_string_parser(text, lang):parse()[1]):root()
end

local CLOSE = { ['('] = ')', ['['] = ']' }

--- The brackets that nothing closes up to the end of row `last`, in what stands at the left edge around `row`.
---@param root TSNode
---@param row integer
---@param last integer
---@return { at: integer, close: string }[]? `at`: byte behind it; nil when there is no error
local function unclosed(root, row, last)
  local function around(node)
    local out = {}
    for child in node:iter_children() do
      local at, col = child:start()
      if at > last then
        break
      elseif col == 0 and at <= row then
        out = {}
      end
      out[#out + 1] = child
    end
    -- (an error can start far above)
    return out[1] and out[1]:type() == 'ERROR' and vim.list_extend(around(out[1]), out, 2) or out
  end
  local nodes, open = around(root), {}
  if
    root:type() ~= 'ERROR'
    and not vim.iter(nodes):any(function(node)
      return node:has_error() or node:parent():type() == 'ERROR'
    end)
  then
    return nil
  end
  local function visit(node)
    local ntype = node:type()
    if CLOSE[ntype] then
      open[#open + 1] = { at = select(3, node:end_()), close = CLOSE[ntype] }
    elseif open[1] and ntype == open[#open].close and not node:missing() then
      open[#open] = nil
    end
    for child in node:iter_children() do
      if child:start() > last then
        break -- the rest of the file may be in there
      elseif child:has_error() or child:end_() > last or not child:named() then -- else all in it are closed
        visit(child)
      end
    end
  end
  vim.iter(nodes):each(visit)
  return open
end

--- The text of a buffer and its tree while the arguments of a call are typed. As long as the call is not
--- closed, the parser takes what follows for arguments: then as if it ended at the cursor and had none.
---@param bufnr integer
---@param tree TSTree
---@param lang string
---@param from integer[] row, column and byte behind the `(` of the call
---@param pos integer[] of the cursor
---@return string text, TSNode root, boolean closed whether something was put in
local function closed(bufnr, tree, lang, from, pos)
  local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n') .. '\n'
  local root = tree:root()
  local open = unclosed(root, from[1], pos[1]) or {}
  local own = #open
  while own > 0 and open[own].at ~= from[3] do
    own = own - 1
  end
  local c = lang == 'c' or lang == 'cpp'
  -- (in C, what starts at the left edge is no call but a function that is being defined, or a macro)
  if
    own == 0
    or c and vim.api.nvim_buf_get_lines(bufnr, from[1], from[1] + 1, false)[1]:find('^%S')
  then
    return text, root, false
  end
  local line, start =
    vim.api.nvim_buf_get_lines(bufnr, pos[1], pos[1] + 1, false)[1],
    vim.api.nvim_buf_get_offset(bufnr, pos[1])
  local cursor, stop = { pos[1], pos[2], start + pos[2] }, { pos[1], #line, start + #line }
  -- what is around the call may be closed further down, and what is behind the cursor belong to its arguments
  for _, to in ipairs(pos[2] < #line and { cursor, stop } or { cursor }) do
    for _, first in ipairs(own > 1 and { own, 1 } or { own }) do
      local new = ('\n'):rep(pos[1] - from[1])
      for i = own, first, -1 do
        new = new .. open[i].close
      end
      -- without the `;` that is yet to come, `f()` and a `for (...) {` below it are a function called `for`
      if c and to[2] == #line then
        new = new .. ';'
      end
      local done, tidy = M.replace(tree, text, from, to, new, lang)
      if not unclosed(tidy, from[1], pos[1]) then
        return done, tidy, true
      end
    end
  end
  return text, root, false
end

--- The analysis of a buffer that tells what is called at `name`, while the arguments are typed.
---@param bufnr integer
---@param name integer[] {row, col}, 0-based
---@param from integer[] row, column and byte behind the `(`
---@param pos integer[] of the cursor
---@return tsl.Analysis?
function M.get(bufnr, name, from, pos)
  local parser = locals.parser(bufnr)
  if
    not parser
    or parser:language_for_range({ name[1], name[2], name[1], name[2] + 1 }):lang()
      ~= parser:lang()
  then
    return locals.get(bufnr, name)
  end
  local lang = parser:lang()
  local text, root, changed = closed(bufnr, parser:trees()[1], lang, from, pos)
  if
    changed
    and typed
    and typed.bufnr == bufnr
    and typed.text == text
    and typed.analysis.lang == lang
  then
    return typed.analysis
  end
  root = locals.tree(root, text, lang)
  local analysis = M.analyze(bufnr, root, text, lang, name[1], name[2])
  if not analysis then
    if changed then
      analysis = locals.analyze(root, text, lang)
    else
      analysis = locals.get(bufnr)
    end
    M.keep(bufnr, root, text, analysis)
    if not changed then
      return analysis
    end
  end
  if analysis then
    analysis.typed = true
    typed = changed and { bufnr = bufnr, root = root, text = text, analysis = analysis } or typed
  end
  return analysis
end

return M
