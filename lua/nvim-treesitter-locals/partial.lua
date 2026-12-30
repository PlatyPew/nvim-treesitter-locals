-- The symbol table of a buffer while somebody types in one function or class of it: only that one is
-- analyzed again, what the rest of the file says stays as it was in the last full analysis. For completion
-- only: it does not hold the uses in the rest of the file, only whether there are any, nor which import binds a name.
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

local whole ---@type tsl.Whole?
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
  elseif a:type() ~= b:type() or a:child_count() ~= b:child_count() or a:missing() ~= b:missing() then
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
        out[#out + 1] = table.concat({ sym.name, sym.ns or '', sym.vis == 'local' and '' or 'top', def.kind or sym.kind, recv }, ' ')
      end
    end
  end
  for _, import in ipairs(analysis.imports) do
    if import.path_pos and first <= import.path_pos[1] and import.path_pos[1] <= last then
      out[#out + 1] = table.concat({ import.path, import.name or '', import.item or '' }, ' ')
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
  local rest = { first = first, last = last, was = was, nodes = nodes, symbols = {}, from = {}, names = {} }
  rest.defines = defines(whole.analysis, first, was)
  local move = last - was

  local function outside(occ)
    return occ.row < first or occ.row > was
  end
  local function moved(def)
    if def.row < first then
      return def
    end
    -- an owner told by a position (`t@120`, `@7:4`) below is not the one that has this position now
    local at = tonumber(def.recv and def.recv:match('[@:](%d+)'))
    local below = at and at >= (def.recv:find('^@') and first or start) -- (a row there, else a byte)
    local range = def.range
    return setmetatable({
      row = def.row + move,
      range = range and { range[1] + move, range[2] + move },
      recv = below and def.recv .. '?' or nil,
    }, { __index = def })
  end

  local hidden = {} -- names of locals: not seen from the part, but they tell that `x.` is not the module x
  for _, sym in ipairs(whole.analysis.symbols) do
    local defs, ref = {}, vim.iter(sym.refs):find(outside)
    for _, def in ipairs(sym.defs) do
      if outside(def) then
        defs[#defs + 1] = moved(def)
      end
    end
    if ref or defs[1] then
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
          refs = { ref and moved(ref) },
        }
        copy.later = defs[1] and defs[1].row > last or nil
        -- whether a definition of the part comes first, and whether the name is known before the part is read
        copy.second = sym.defs[1] and not outside(sym.defs[1]) or nil
        copy.known = sym.defs[1] ~= nil or ref ~= nil and ref.row < first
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
  local after = text:sub((stop > 0 and text:sub(stop, stop) == '\n' and stop or text:find('\n', stop + 1, true)) + 1)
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
        new = setmetatable({ defs = vim.list_slice(sym.defs), refs = vim.list_slice(sym.refs) }, { __index = sym })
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
        return sym and sym.known and copy(sym) or nil
      end)
    end,
    externs = function(into)
      return lazy(into, function(name, copy)
        local sym = rest.from[top.externs[name]]
        return sym and copy(sym)
      end)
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
  local typed = lang == 'python' and analysis:at(row, col)
  if typed and typed.def and typed.sym.kind == 'parameter' and rest.names[typed.sym.name] then
    return nil -- `f(name=1)` elsewhere is a use of the parameter
  end

  local imports = {}
  for _, import in ipairs(whole.analysis.imports) do
    if import.path_pos and import.path_pos[1] < first then
      imports[#imports + 1] = import
    end
  end
  vim.list_extend(imports, analysis.imports)
  for _, import in ipairs(whole.analysis.imports) do
    if not import.path_pos or import.path_pos[1] > was then
      imports[#imports + 1] = import
    end
  end
  analysis.imports, analysis.symbols = imports, merge(rest, analysis.symbols, copies)
  return analysis
end

return M
