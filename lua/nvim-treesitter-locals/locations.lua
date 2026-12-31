-- Occurrences of names as locations, what kind of thing they are, and the text of the files they are in.
-- Knows nothing of what a name means: that is up to places.lua and links.lua.

local api = vim.api
local locals = require('nvim-treesitter-locals.locals')
local index = require('nvim-treesitter-locals.index')

---@class tsl.Location
---@field file string absolute path ('' for an unnamed buffer)
---@field bufnr? integer set when the location is known to be in this buffer
---@field row integer 0-based
---@field col integer 0-based byte column
---@field end_col integer
---@field name string
---@field kind string
---@field vis string visibility of the symbol it belongs to
---@field def? true
---@field decl? true
---@field range? integer[] {start_row, end_row} of the declaration (definitions only)
---@field recv? string see tsl.Occ
---@field weak? true|'set' linked by name only: it may as well mean another definition ('set': see tsl.Group.set)
---@field builtin? true `weak` only as something that comes with the language has a method of that name, see Links:builtin in links.lua
---@field text? string rename: what to put there, when it is not just the new name
---@field sym tsl.Symbol
---@field occ tsl.Occ
---@field group? tsl.Group definitions of a linked symbol

--- Every occurrence of the given symbols of one file, as locations.
---@param out tsl.Location[]
---@param file string
---@param bufnr integer?
---@param syms tsl.Symbol[]
---@param want? fun(occ: tsl.Occ): boolean
local function collect(out, file, bufnr, syms, want)
  for _, sym in ipairs(syms) do
    for _, list in ipairs({ sym.defs, sym.refs }) do
      for _, occ in ipairs(list) do
        if not want or want(occ) then
          out[#out + 1] = {
            file = file,
            bufnr = bufnr,
            row = occ.row,
            col = occ.col,
            end_col = occ.end_col,
            name = sym.name,
            kind = occ.kind or sym.kind,
            vis = sym.vis,
            def = occ.def,
            decl = occ.decl,
            range = occ.range,
            recv = occ.recv,
            sym = sym,
            occ = occ,
          }
        end
      end
    end
  end
  return out
end

--- The occurrence of one of the given symbols of a file that stands at a place.
---@param file string
---@param bufnr integer?
---@param syms tsl.Symbol[]
---@param row integer
---@param col integer?
---@return tsl.Location?
local function standing(file, bufnr, syms, row, col)
  return collect({}, file, bufnr, syms, function(occ)
    return occ.row == row and occ.col == col
  end)[1]
end

--- A location the way `analysis:at` has it: the occurrence, and its symbol as `sym`.
---@param loc tsl.Location?
---@return tsl.Occ?
local function as_occ(loc)
  return loc and setmetatable({ sym = loc.sym }, { __index = loc.occ })
end

--- Order by file (`first` leading) and position, dropping duplicates.
---@param locs tsl.Location[]
---@param first string
---@return tsl.Location[]
local function sorted(locs, first)
  table.sort(locs, function(a, b)
    if a.file ~= b.file then
      return a.file == first or (b.file ~= first and a.file < b.file)
    elseif a.row ~= b.row then
      return a.row < b.row
    end
    return a.col < b.col
  end)
  local out = {}
  for _, loc in ipairs(locs) do
    local prev = out[#out]
    if not (prev and prev.file == loc.file and prev.row == loc.row and prev.col == loc.col) then
      out[#out + 1] = loc
    end
  end
  return out
end

local function is_function(kind)
  return kind == 'function' or kind == 'method'
end

local function is_class(kind)
  return kind == 'class' or kind == 'type'
end

--- Whether a name is nothing that can stand before `::` in Rust or be called by a constructor in C++.
local function is_value(kind, ns)
  return kind == 'function' or kind == 'var' or kind == 'namespace' and ns ~= 'mod'
end

--- Whether other packages see a name (Go).
local function is_exported(name)
  local first = vim.fn.strcharpart(name, 0, 1)
  return vim.fn.tolower(first) ~= first
end

--- Namespaces of two symbols: `module` and `import` hold the plain names of a file as others see them,
--- and C has struct tags where C++ has none.
local function same_ns(a, b, same_lang)
  a, b = a ~= 'module' and a ~= 'import' and a or nil, b ~= 'module' and b ~= 'import' and b or nil
  return a == b or not same_lang and (a == nil or b == nil)
end

--- Whether position `row`, `col` lies in the scope of `sym`; names of the whole file are everywhere.
local function in_scope(sym, row, col)
  local s = sym.scope
  return not s
    or (row > s[1] or row == s[1] and col >= s[2]) and (row < s[3] or row == s[3] and col <= s[4])
end

local function is_def(occ)
  return occ.def == true
end

--- Whether a definition is more than an import that binds the name.
local function real(def)
  return not def.imp
end

local function real_def(loc)
  return loc.def and loc.vis ~= 'extern' and not loc.occ.imp -- an import defines nothing
end

--- The occurrence under a position. A position just past a name counts as on it.
---@param bufnr integer
---@param pos integer[] {row, col}, 0-based
---@param analysis? tsl.Analysis that of the buffer, when it is known
---@return tsl.Occ?, tsl.Analysis?
local function origin(bufnr, pos, analysis)
  analysis = analysis or locals.get(bufnr, pos)
  if not analysis then
    return nil
  end
  local occ = analysis:at(pos[1], pos[2]) or (pos[2] > 0 and analysis:at(pos[1], pos[2] - 1)) or nil
  return occ, analysis
end

---@param bufnr integer
---@return integer[]
local function cursor(bufnr)
  local win = vim.fn.bufwinid(bufnr)
  local cur = api.nvim_win_get_cursor(win ~= -1 and win or 0)
  return { cur[1] - 1, cur[2] }
end

--- Lines `first..last` (0-based, inclusive) of a file, from its buffer when loaded.
---@param file string
---@param bufnr integer?
---@param first integer
---@param last integer
---@return string[]
local function read_lines(file, bufnr, first, last)
  if not bufnr and vim.fn.bufloaded(file) == 1 then -- (under whatever name: Neovim compares inodes)
    bufnr = vim.fn.bufadd(file)
  end
  if bufnr then
    return api.nvim_buf_get_lines(bufnr, first, last + 1, false)
  end
  local ok, lines = pcall(vim.fn.readfile, file, '', last + 1)
  if ok then
    local raw = table.concat(lines, '\n')
    local decoded, text = pcall(index.decode, file, raw)
    lines = decoded and text ~= raw and vim.split(text, '\n', { plain = true }) or lines
  end
  return ok and vim.list_slice(lines, first + 1, math.min(last + 1, #lines)) or {}
end

--- The text of a file as it is in the editor, when the word `needle` occurs in it at all.
---@param file string
---@param needle string
---@param bufnr? integer
---@return string?
local function text_of(file, needle, bufnr)
  local text
  local f = not bufnr and vim.fn.bufloaded(file) == 0 and io.open(file, 'rb')
  if f then
    local raw = f:read('*a')
    f:close()
    -- (every encoding of files leaves ASCII as it is, but for those with NULs)
    if
      not raw:find(needle, 1, true)
      and not needle:find('[\128-\255]')
      and not raw:find('\0', 1, true)
    then
      return nil
    end
    local ok, decoded = pcall(index.decode, file, raw)
    text = ok and decoded or raw
  else
    text = table.concat(read_lines(file, bufnr, 0, 1e7), '\n')
  end
  return text:find(needle, 1, true) and text or nil
end

--- The analysis of a file as it is in the editor, when the word `needle` occurs in it at all.
---@param idx tsl.Index
---@param file string
---@param needle string
local function analysis_of(idx, file, needle)
  local text = text_of(file, needle)
  if not text then
    return nil
  end
  local ok, analysis = pcall(index.analyze_text, text, idx.files[file].lang)
  return ok and analysis or nil
end

--- The name node of a location, in a syntax tree of the text up to there or to the end of the declaration.
---@param loc tsl.Location
---@param lang string
---@return TSNode? name
---@return string text
local function name_node(loc, lang)
  local lines = read_lines(loc.file, loc.bufnr, 0, loc.range and loc.range[2] or loc.row)
  local text = table.concat(lines, '\n') .. '\n'
  local root = locals.parse(text, lang)
  return root:named_descendant_for_range(loc.row, loc.col, loc.row, loc.end_col), text
end

return {
  collect = collect,
  standing = standing,
  as_occ = as_occ,
  sorted = sorted,
  is_function = is_function,
  is_class = is_class,
  is_value = is_value,
  is_exported = is_exported,
  same_ns = same_ns,
  in_scope = in_scope,
  is_def = is_def,
  real = real,
  real_def = real_def,
  origin = origin,
  cursor = cursor,
  read_lines = read_lines,
  text_of = text_of,
  analysis_of = analysis_of,
  name_node = name_node,
}
