-- What an editor asks about the symbol under the cursor: its definition, references, a rename,
-- its documentation, and symbol outlines. Answers combine the buffer's symbol table with the
-- workspace index. Functions taking `cb` may answer later (the index builds in the background).
--
-- This is the entry to all of that. Hover text and outlines are here, the rest is in files of its own. Each
-- of them needs only those above it, but links.lua, which asks definition.lua for the type of a variable:
--   locations.lua      occurrences of names, and the text around them
--   places.lua         where a name leads: imports, modules, types and what they are based on
--   links.lua          which definition each occurrence of a name is bound to
--   lookup.lua         that for the name under the cursor: references, highlights
--   definition.lua     definition, declaration, type definition
--   rename_symbol.lua  rename of a symbol
--   rename_module.lua  rename of a module and its file
--   hierarchy.lua      supertypes, subtypes, implementations, calls

local locals = require('nvim-treesitter-locals.locals')
local index = require('nvim-treesitter-locals.index')
local locations = require('nvim-treesitter-locals.locations')
local places = require('nvim-treesitter-locals.places')
local lookup = require('nvim-treesitter-locals.lookup')
local definition = require('nvim-treesitter-locals.definition')
local rename_symbol = require('nvim-treesitter-locals.rename_symbol')
local rename_module = require('nvim-treesitter-locals.rename_module')
local hierarchy = require('nvim-treesitter-locals.hierarchy')

local collect = locations.collect
local is_def = locations.is_def
local is_function = locations.is_function
local sorted = locations.sorted

local included = places.included
local pack_of = places.pack_of

local M = {}

-- What can be asked, by the file that answers it.
M.cursor = locations.cursor
M.read_lines = locations.read_lines
M.references = lookup.references
M.usages = lookup.usages
M.highlights = lookup.highlights
M.importers = lookup.importers
M.definition = definition.definition
M.declaration = definition.declaration
M.type_definition = definition.type_definition
M.prepare_rename = rename_symbol.prepare_rename
M.rename = rename_symbol.rename
M.module_at = rename_module.module_at
M.rename_module = rename_module.rename_module
M.implementation = hierarchy.implementation
M.types = hierarchy.types
M.supertypes = hierarchy.supertypes
M.subtypes = hierarchy.subtypes
M.incoming_calls = hierarchy.incoming_calls
M.outgoing_calls = hierarchy.outgoing_calls
M.functions = hierarchy.functions

-- How a line starts that is a comment, where that is not `//` or `/*`.
local COMMENT = { lua = '^%s*%-%-', python = '^%s*#' }

--- The comment that `lines` start with.
---@param lines string[]
---@param lang? string
---@return string[]
local function comment_of(lines, lang)
  local out, close = {}, nil
  for _, line in ipairs(lines) do
    if not close then
      if not line:find(COMMENT[lang] or '^%s*/[/*]') then
        break
      end
      local level = line:match('^%s*%-%-%[(=*)%[')
      close = level and ']' .. level .. ']' or line:find('^%s*/%*') and '*/' or nil
    end
    out[#out + 1] = line
    if close and line:find(close, 1, true) then
      close = nil
    end
  end
  return out
end

--- The comment above the prototype of the C or C++ function whose body is `defs[1]`.
-- ponytail: none for constructors and overloads with as many parameters, where telling which prototype it is takes the parameter types
---@param idx tsl.Index?
---@param defs tsl.Location[]
---@param decls tsl.Location[]?
---@param changed fun(there: tsl.Location): boolean whether the index is wrong about its place
---@return string[]
local function prototype_comment(idx, defs, decls, changed)
  local loc = defs[1]
  local places = idx
    and decls
    and is_function(loc.kind)
    and pack_of(idx, loc.file).merge_exports
    and included(idx, loc.file, loc.name)
  if not places then
    return {}
  end
  local seen = { [loc.file] = true } -- another program may have a function of that name
  for _, place in ipairs(places) do
    seen[place.file] = true
  end
  local found = vim.tbl_filter(function(other)
    return other ~= loc and seen[other.file]
  end, vim.list_extend(vim.list_slice(defs), decls))
  local decl = found[1]
  if
    #found ~= 1
    or not decl.decl
    or decl.recv ~= loc.recv
    or not decl.range
    or decl.range[1] == decl.row
    or changed(decl)
  then
    return {}
  end
  return comment_of(M.read_lines(decl.file, decl.bufnr, decl.range[1], decl.row - 1))
end

local HOVER_LINES = 16 -- of the declaration itself

--- Source of the declaration of the symbol under `pos`, with the comment above it.
---@param bufnr integer
---@param pos integer[]|tsl.Named
---@param cb fun(hover: { lines: string[], filetype: string, loc: tsl.Location }?)
---@param known? tsl.Analysis that of the buffer, when it is known: then nothing is shown of a file that changed since it was read
function M.hover(bufnr, pos, cb, known)
  local analysis = known or locals.get(bufnr, pos)
  M.definition(bufnr, pos, function(locs, decls, idx)
    local loc = locs[1]
    if not loc or not loc.range then
      return cb(nil)
    end
    loc.bufnr = loc.bufnr or loc.file == index.path(bufnr) and bufnr or nil
    local function changed(there)
      return known and not there.bufnr and not (idx and index.current(idx, there.file))
    end
    if changed(loc) then
      return cb(nil)
    end
    local first, last = loc.range[1], loc.range[2]
    local lines = M.read_lines(
      loc.file,
      loc.bufnr,
      first,
      math.min(last, math.max(first, loc.row) + HOVER_LINES - 1)
    )
    if #lines == 0 then
      return cb(nil)
    end
    -- (not the lines above the name: these may be the body of a typedef in C, or a group of constants in Go)
    local comment = #comment_of(lines, analysis and analysis.lang)
    local most = comment + HOVER_LINES
    if last - first >= most then
      lines = vim.list_slice(lines, 1, most)
      lines[#lines + 1] = '…'
    end
    if comment == 0 then
      lines = vim.list_extend(prototype_comment(idx, locs, decls, changed), lines)
    end
    local ft = loc.bufnr and vim.bo[loc.bufnr].filetype
      or vim.filetype.match({ filename = loc.file })
    cb({ lines = lines, filetype = ft or vim.bo[bufnr].filetype, loc = loc })
  end, nil, nil, known)
end

--- Definitions worth listing in an outline of the buffer, constructors included, in source order.
---@param bufnr integer
---@return tsl.Location[]
function M.document(bufnr)
  local analysis = locals.get(bufnr)
  if not analysis then
    return {}
  end
  local syms = vim.tbl_filter(function(sym)
    local named = sym.kind ~= 'var' and sym.kind ~= 'import' and sym.kind ~= 'label'
    return sym.vis ~= 'extern' and sym.kind ~= 'parameter' and (named or sym.vis ~= 'local')
  end, analysis.symbols)
  local locs = collect({}, index.path(bufnr), bufnr, syms, function(occ)
    -- the declaration of a type parameter is the one its scope belongs to
    local scope = occ.sym.kind:find('^type') and occ.sym.vis == 'local' and occ.sym.scope
    if
      scope
      and occ.def
      and not occ.cols.error
      and (occ.range[1] < scope[1] or occ.range[1] == scope[1] and occ.cols[1] <= scope[2])
    then
      return false
    end
    return occ.def or occ.range ~= nil -- (see tsl.RefRule.range)
  end)
  for _, loc in ipairs(locs) do
    if not loc.def then
      loc.name = (loc.kind == 'destructor' and '~' or '') .. loc.name
      loc.kind = 'constructor'
    end
  end
  return sorted(locs, '')
end

local MAX_WORKSPACE_SYMBOLS = 1000

--- Top-level and member definitions of the workspace whose name contains `query`: of those that are private to
--- their file the functions and types.
---@param bufnr integer buffer that selects the workspace
---@param query string
---@param cb fun(locs: tsl.Location[])
---@param dropped? fun(): boolean whether nobody wants the answer any more
function M.workspace(bufnr, query, cb, dropped)
  query = query:lower()
  local root = index.root(bufnr)
  if not root then
    return cb(vim.tbl_filter(function(loc)
      return loc.def and loc.vis ~= 'local' and loc.name:lower():find(query, 1, true) ~= nil
    end, M.document(bufnr)))
  end
  index.update(root, function(idx)
    if dropped and dropped() then
      return
    end
    local locs = {}
    for path, entry in vim.spairs(idx.files) do
      local syms = {}
      for i = 1, #entry.names, 2 do
        local name, at = entry.names[i], entry.names[i + 1]
        if (type(at) == 'table' or at > 0) and name:lower():find(query, 1, true) then
          for _, sym in ipairs(index.at(idx, path, name)) do
            syms[#syms + 1] = #sym.defs > 0 and (sym.vis == 'export' or sym.vis == 'member') and sym
              or nil
          end
        end
      end
      local found = collect({}, path, nil, syms, is_def)
      for _, loc in ipairs(index.private(entry, query)) do
        if loc.name:lower():find(query, 1, true) then
          found[#found + 1] =
            vim.tbl_extend('force', loc, { file = path, vis = 'file', def = true })
        end
      end
      vim.list_extend(locs, sorted(found, ''))
      if #locs >= MAX_WORKSPACE_SYMBOLS then
        break
      end
    end
    cb(vim.list_slice(locs, 1, MAX_WORKSPACE_SYMBOLS))
  end)
end

return M
