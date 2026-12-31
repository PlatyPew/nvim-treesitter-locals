-- What the name under the cursor is linked to: every occurrence of it in the project (see links.lua), and
-- which of the definitions among them are meant. The references and highlights are such lists.
-- Functions taking `cb` may answer later (the index builds in the background).

local api = vim.api
local locals = require('nvim-treesitter-locals.locals')
local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')
local locations = require('nvim-treesitter-locals.locations')
local places = require('nvim-treesitter-locals.places')
local links = require('nvim-treesitter-locals.links')

local as_occ = locations.as_occ
local collect = locations.collect
local is_function = locations.is_function
local is_value = locations.is_value
local origin = locations.origin
local read_lines = locations.read_lines
local real_def = locations.real_def
local same_ns = locations.same_ns
local sorted = locations.sorted
local standing = locations.standing

local follow = places.follow
local included = places.included
local is_whole = places.is_whole
local pack_of = places.pack_of
local source_of = places.source_of

local narrow = links.narrow
local root_of = links.root_of

local M = {}

--- Run `cb` with the index `bufnr` belongs to, or one of this buffer alone.
---@param bufnr integer
---@param analysis tsl.Analysis
---@param cb fun(idx: tsl.Index)
---@param fresh? boolean see index.update
local function with_index(bufnr, analysis, cb, fresh)
  local file, root = index.path(bufnr), index.root(bufnr)
  if root and analysis.typed then
    return index.update(root, function(idx)
      cb(idx.files[file] and index.with(idx, file, analysis) or index.single(analysis, file))
    end, fresh, bufnr)
  end
  -- an injected tree (script block, fenced code) is not part of the index
  if not root or analysis ~= locals.get(bufnr) then
    return cb(index.single(analysis, file))
  end
  index.update(root, function(idx)
    -- the buffer may not be indexed (outside the root, no parser for its extension)
    cb(idx.files[file] and idx or index.single(analysis, file))
  end, fresh)
end

--- For `link` in Java, where the name of a field and that of a method mean different things, but for a component of a
--- record: whether what `s` holds of the file `path` may be the same as `sym` of `file`, by the namespace alone.
---@param idx tsl.Index
---@param file string
---@param sym tsl.Symbol
---@return fun(path: string, s: tsl.Symbol): boolean
local function java_ns(idx, file, sym)
  --- What the static import `import` of `path` brings in: 'method', 'field', or nil when nothing tells.
  local function imported(path, import)
    local called = vim.iter(index.at(idx, path, sym.name) or {}):any(function(s)
      return s.ns == 'method' and #s.refs > 0
    end)
    local read = vim.iter(import.refs):any(function(ref)
      return not ref.imp
    end)
    return called ~= read and (called and 'method' or 'field') or nil
  end
  local function of(path, s)
    return s.imports and imported(path, s) or not s.imports and (s.ns or 'field') or nil
  end
  local own, records = of(file, sym), {} ---@type string?, table<string, true>
  for path, syms in index.each(idx, sym.name, true) do
    for _, s in ipairs(syms) do
      records[path] = records[path]
        or vim.iter(s.defs):any(function(def)
          return def.virtual == true
        end)
        or nil
    end
  end
  return function(path, s)
    if records[file] or records[path] then -- (nobody else can read the field of a record)
      return true
    end
    local other = of(path, s)
    return not own or not other or own == other
  end
end

--- Every occurrence in the index of the symbol that occurs at `from`, nil when that is not in there.
---@param idx tsl.Index
---@param from { file: string, bufnr?: integer, row: integer, col: integer, sym: tsl.Symbol, occ: tsl.Occ, new?: boolean }
---  `new`: the index may not have it
---@param from_lang string
---@param defs_only? boolean|'fast' leave out the references in other files; `fast`: without a look at files that
---  define no such name, so constructors there may be missing
---@param overrides? boolean see `narrow` in links.lua
---@return tsl.Location[]?, tsl.Links?
local function link(idx, from, from_lang, defs_only, overrides)
  local file, sym, occ = from.file, from.sym, from.occ
  local pack, group = langs.get(from_lang), langs.group(from_lang)
  local member = sym.vis == 'member'
  local all = {}
  local java = from_lang == 'java' and java_ns(idx, file, sym)
  for path, syms in index.each(idx, sym.name, defs_only == 'fast' and file) do
    local lang = idx.files[path].lang
    if langs.group(lang) == group then
      -- members and top-level names only mix where `mod.name` reaches a top-level name
      collect(
        all,
        path,
        path == file and from.bufnr or nil,
        vim.tbl_filter(function(s)
          return (pack.qualified or (s.vis == 'member') == member or lang == 'cpp') -- (see `Links:spaceless` in links.lua)
            and index.shared(s, path, lang)
            -- (in C++ a member may be a value in one owner and a field in another)
            and (not occ.ns or not is_value(s.kind, s.ns) or s.vis == 'extern' or s.vis == 'member' and pack.merge_exports)
            and (
              java and java(path, s)
              or not java and same_ns(s.ns, sym.ns, lang == from_lang)
              -- Rust: `use` imports a name from every namespace
              or s.ns == 'macro' and sym.imports ~= nil
              or sym.ns == 'macro' and s.imports ~= nil
              or s.ns == 'mod' and (occ.imp or occ.ns) ~= nil
              or sym.ns == 'mod' and s.vis == 'extern'
            )
        end, syms),
        defs_only
            and path ~= file
            and function(o)
              return o.def or o.embed ~= nil or o.range ~= nil
            end
          or nil
      )
    end
  end
  for _, loc in ipairs(all) do
    if loc.file == file and loc.row == from.row and loc.col == from.col and loc.vis == sym.vis then
      return narrow(all, loc, idx, pack, overrides)
    end
  end
  if from.new then
    collect(
      all,
      file,
      from.bufnr,
      { setmetatable({ defs = {}, refs = { occ } }, { __index = sym }) }
    )
    return narrow(all, all[#all], idx, pack, overrides)
  end
end

---@class tsl.Named a position ({row, col}) that a completion item came from
---@field [integer] integer
---@field name string
---@field file? string when it is not in the buffer
---@field entry? tsl.FileEntry what the index said about that file then

--- Every occurrence in the workspace of the symbol under `pos`.
--- `cb(occ, analysis, locs, idx, links)`; `locs` is sorted, the origin's file first. For a symbol other
--- files cannot see there is no `idx` and no `links`.
---@param bufnr integer
---@param pos integer[]|tsl.Named
---@param cb fun(occ?: tsl.Occ, analysis?: tsl.Analysis, locs?: tsl.Location[], idx?: tsl.Index, links?: tsl.Links)
---@param defs_only? boolean leave out the references in other files, and take `Self` for the type it is (Rust)
---@param rename? boolean with a fresh index (see index.update), and methods that override each other as one
---@param known? tsl.Analysis that of the buffer, when it is known
local function linked(bufnr, pos, cb, defs_only, rename, known)
  if pos.file then
    return with_index(bufnr, assert(known), function(idx)
      local entry = idx.files[pos.file]
      local from = entry
        and entry == pos.entry
        and standing(pos.file, nil, index.at(idx, pos.file, pos.name) or {}, pos[1], pos[2])
      local locs, links = nil, nil
      if from then
        locs, links = link(idx, from, entry.lang, defs_only)
      end
      if not locs then
        return cb(nil)
      end
      cb(as_occ(from), entry, sorted(locs, pos.file), idx, links)
    end)
  end
  if index.undecided(bufnr) then
    return index.update(index.root(bufnr) --[[@as string]], function()
      linked(bufnr, pos, cb, defs_only, rename, pos.name and known or nil)
    end)
  end
  local occ, analysis = nil, known
  if pos.name then -- (`analysis:at` knows only what stands in the function that is typed in)
    local named = vim.tbl_filter(function(sym)
      return sym.name == pos.name
    end, assert(known).symbols)
    occ = as_occ(standing('', bufnr, named, pos[1], pos[2]))
  else
    occ, analysis = origin(bufnr, pos, known)
  end
  local stands_for = not occ
    and not pos.name
    and defs_only
    and analysis
    and langs.get(analysis.lang).stands_for
  local node = stands_for and vim.treesitter.get_node({ bufnr = bufnr, pos = { pos[1], pos[2] } })
  node = node
    and locals
      .tree(node:tree():root(), bufnr, analysis.lang)
      :named_descendant_for_range(node:range())
  local at = node and stands_for(node, bufnr)
  if at then
    occ, analysis = origin(bufnr, at, known)
  end
  if not occ or not analysis then
    return cb(nil, analysis)
  end
  local sym = occ.sym
  local file = index.path(bufnr)
  if not index.shared(sym, file, analysis.lang) then
    return cb(occ, analysis, sorted(collect({}, file, bufnr, { sym }), file))
  end

  with_index(bufnr, analysis, function(idx)
    if not api.nvim_buf_is_valid(bufnr) then -- closed while this waited: there is nothing to say, but an answer is due
      return cb(nil, { imports = {}, symbols = {} })
    end
    local locs, links = link(
      idx,
      { file = file, bufnr = bufnr, row = occ.row, col = occ.col, sym = sym, occ = occ },
      analysis.lang,
      defs_only,
      rename
    )
    if not locs then -- the buffer has a syntax tree the index has not
      return cb(occ, analysis, sorted(collect({}, file, bufnr, { sym }), file))
    end
    cb(occ, analysis, sorted(locs, file), idx, links)
  end, rename)
end

--- Definitions among `locs`, split into real definitions, declarations and imports.
---@param locs tsl.Location[]?
---@param occ? tsl.Occ for the name of a constructor or destructor those of its class, not the class
---@param all? boolean see `definition` in definition.lua
local function split_defs(locs, occ, all)
  local defs, decls, imports = {}, {}, {}
  local kind = occ and occ.range and not occ.def and occ.kind
  local known = {} -- groups with a definition that is no key of a literal
  for _, loc in ipairs(locs or {}) do
    if loc.group and not all and not loc.occ.sets then
      known[root_of(loc.group)] = true
    end
  end
  for _, loc in ipairs(locs or {}) do
    if loc.weak == 'set' or loc.occ.sets and loc.group and known[root_of(loc.group)] then -- (what is certain is there as well)
    elseif kind and loc.kind == kind and not loc.weak or not kind and real_def(loc) then
      table.insert(loc.decl and decls or defs, loc)
    elseif loc.def then
      imports[#imports + 1] = loc
    end
  end
  if kind and #defs + #decls == 0 then
    return split_defs(locs)
  end
  return defs, decls, imports
end

--- The file of the import whose module path is under `pos`.
---@param bufnr integer
---@param analysis tsl.Analysis?
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
---@param look? fun(idx: tsl.Index, file: string, i: integer, part?: string): tsl.Location[] gives what to list instead
local function imported_file(bufnr, analysis, pos, cb, look)
  for i, import in ipairs(analysis and analysis.imports or {}) do
    local at = import.path_pos
    if at and at[1] == pos[1] and at[2] <= pos[2] and pos[2] <= at[3] then
      local part ---@type string? the package in front of it that the cursor is on: `a.b` in `from a.b.c import d`
      if analysis.lang == 'python' and #import.path == at[3] - at[2] then
        local n = pos[2] - at[2]
        part = import.path:sub(1, n) .. import.path:sub(n + 1):match('^%.*[^.]*')
        part = part ~= import.path and part or nil
      end
      return with_index(bufnr, analysis, function(idx)
        if look then
          return cb(look(idx, index.path(bufnr), i, part))
        end
        cb(follow(idx, index.path(bufnr), part or i, true))
      end)
    end
  end
  cb({})
end

--- Whether a C++ function that `file` defines may be one of several overloads: what the file sees has
--- another definition or a second prototype.
---@param locs tsl.Location[]
local function overloaded(idx, file, name, locs)
  local places, seen, decls = included(idx, file, name), { [file] = true }, 0
  for _, place in ipairs(places or {}) do
    seen[place.file] = true
  end
  for _, loc in ipairs(locs) do
    if seen[loc.file] and loc.def then
      if not loc.decl and loc.file ~= file then
        return true
      end
      decls = decls + (loc.decl and 1 or 0)
    end
  end
  return not places or decls > 1
end

--- `locs` without the C++ overloads that cannot be meant at `occ`, going by the number of arguments of the
--- call or the parameters of the declaration there. All of them when that is unclear, when none fits, or
--- when only one does that `file` does not see, while it sees others.
---@param idx tsl.Index?
---@param bufnr integer
---@param occ tsl.Occ?
---@param locs tsl.Location[]? all occurrences of the symbol
---@param file? string the file `occ` is in, when that is not the buffer
---@return tsl.Location[]?
local function fitting(idx, bufnr, occ, locs, file)
  local parser = occ and locals.parser(bufnr)
  local all = vim.tbl_filter(function(loc)
    return loc.def and is_function(loc.kind) or loc.kind == 'constructor'
  end, parser and parser:lang() == 'cpp' and locs or {})
  local signature = require('nvim-treesitter-locals.signature')
  local from = file
    and vim.iter(all):find(function(loc)
      return loc.file == file and loc.row == occ.row and loc.col == occ.col
    end)
  local own = #all > 1
    and occ
    and (
      from and signature.count_of(from)
      or not file and signature.count_at(bufnr, { occ.row, occ.col })
    )
  if not own then
    return locs
  end
  local takes, required = {}, {}
  local function key(n)
    return n.total .. tostring(n.variadic)
  end
  for _, loc in ipairs(all) do
    local n = signature.count_of(loc)
    takes[loc] = n
    if n then -- only the prototype has the default values
      required[key(n)] = math.min(required[key(n)] or n.required, n.required)
    end
  end
  file = file or index.path(bufnr)
  local seen = { [file] = true }
  for _, place in ipairs(idx and included(idx, file, all[1].name, true) or {}) do
    seen[place.file] = true
  end
  local misfit, sees, fits = {}, false, {}
  local body = occ.kind == 'constructor' and not occ.decl -- `occ` is the definition, no other is
  for _, loc in ipairs(all) do
    local n, here = takes[loc], seen[loc.file] or false
    sees = sees or here
    if
      n
      and (
        own.call
          and (own.total < required[key(n)] and not own.variadic or own.total > n.total and not n.variadic)
        or not own.call and key(n) ~= key(own)
        or body
          and not loc.decl
          and not (loc.file == file and loc.row == occ.row and loc.col == occ.col)
      )
    then
      misfit[loc] = true
    elseif n then
      fits[here] = true
    end
  end
  return fits[sees] and vim.tbl_filter(function(loc)
    return not misfit[loc]
  end, locs or {}) or locs
end

--- Name and column of the struct, union or enum that a typedef without a body of its own stands for:
--- `typedef struct Node Node;`
-- ponytail: read from the text, and only when all of it is on one line
---@param loc tsl.Location
---@return string? tag, integer? col
local function tag_of(idx, loc)
  if loc.kind == 'type' and pack_of(idx, loc.file).merge_exports then
    local line = read_lines(loc.file, loc.bufnr, loc.row, loc.row)[1] or ''
    local word, col, tag = line:sub(1, loc.col):match('typedef%s.-%f[%w_](%a+)%s+()([%w_]+)%s+$')
    if word == 'struct' or word == 'union' or word == 'enum' or word == 'class' then
      return tag, col - 1
    end
  end
end

--- In C and C++ a top-level name is one symbol in all files, related or not. When `file` defines it
--- itself, only that is meant, else what the files it includes define.
---@param idx tsl.Index?
---@param file string
---@param sym tsl.Symbol?
---@param locs tsl.Location[]? all occurrences of the symbol
---@param defs tsl.Location[] its definitions, or its declarations
---@return tsl.Location[]
local function nearest(idx, file, sym, locs, defs)
  if
    not idx
    or not sym
    or sym.vis == 'member'
    or not pack_of(idx, file).merge_exports
    or defs[1] and not defs[1].def
  then
    return defs -- (what is no `def` is a constructor, a member as well)
  end
  local cpp, name = idx.files[file].lang == 'cpp', sym.name
  local own = vim.tbl_filter(function(loc)
    return loc.file == file
  end, defs)
  local function whole(part)
    return vim.iter(part):any(function(loc)
      return not cpp or tag_of(idx, loc) ~= name -- `typedef struct Node Node;` says nothing in C++
    end)
  end
  local decl = defs[1] and defs[1].decl
  if
    not decl
    and whole(own)
    and not (cpp and is_function(sym.kind) and overloaded(idx, file, name, locs))
  then
    return own
  end
  local places, seen = #defs > 1 and included(idx, file, name, true), { [file] = true }
  if not places then
    return defs
  end
  for _, place in ipairs(places) do
    seen[place.file] = true
  end
  local near = vim.tbl_filter(function(loc)
    return seen[loc.file]
  end, defs)
  -- what it sees declared may be defined elsewhere: next to a macro of the name, or as a C++ overload
  local elsewhere = not decl
    and vim.iter(locs or {}):any(function(loc)
      return loc.decl
        and seen[loc.file]
        and (
          is_function(loc.kind)
          or not vim.iter(near):any(function(def)
            return def.kind == loc.kind
          end)
        )
    end)
  return whole(near) and not elsewhere and near or defs
end

--- The bodies of the struct that a definition stands for when it is such a typedef.
---@param idx tsl.Index
---@param loc tsl.Location
---@param file string where it is used
---@return tsl.Location[]
local function body_of(idx, loc, file)
  local tag, col = tag_of(idx, loc)
  local from = tag
    and standing(loc.file, loc.bufnr, index.at(idx, loc.file, tag) or {}, loc.row, col)
  local defs = vim.tbl_filter(function(def)
    return not tag_of(idx, def) -- C++ has both under one name
  end, (split_defs(from and link(idx, from, idx.files[loc.file].lang, true))))
  defs = from and nearest(idx, loc.file, from.sym, defs, defs) or {}
  return nearest(idx, file, from and from.sym, defs, defs)
end

--- Add the uses under another name to `locs`: of the aliases in `import { name as alias }` and, with
--- `far`, of the names it is exported again under. They are uses of `name`, but a rename leaves them
--- alone. `lost`: how many mean another thing the same import brings in.
---@param locs tsl.Location[]
---@param idx tsl.Index?
---@param links tsl.Links?
---@param far? boolean
---@return tsl.Location[] locs, integer lost
local function with_aliases(locs, idx, links, far)
  if not idx or not links then
    return locs, 0
  end
  local lost, seen = 0, {}
  for _, loc in ipairs(locs) do
    seen[loc.occ] = true
  end
  --- Add what import number `i` of `file` binds, and what the file exports it as.
  local function add(file, bufnr, i)
    local entry = idx.files[file]
    local import = entry.imports[i]
    local syms = vim.list_extend({}, index.at(idx, file, import.name) or {})
    vim.list_extend(syms, import.as ~= import.name and index.at(idx, file, import.as) or {})
    local uses = collect(
      {},
      file,
      bufnr,
      vim.tbl_filter(function(sym)
        return sym.name == import.name and vim.tbl_contains(sym.imports or {}, i)
          or sym.name == import.as and sym.ns == 'module'
      end, syms),
      function(occ)
        return not seen[occ] and not (occ.imp and (import.item or import.as))
      end
    )
    for _, use in ipairs(uses) do
      local other = next(links.targets) ~= nil
        and vim.iter(vim.tbl_keys(links.targets)):all(function(group)
          return links:other_ns(use, group)
        end)
      seen[use.occ] = true
      lost = lost + (other and 1 or 0)
      locs[#locs + 1] = not other and use or nil
    end
  end
  for n = 1, #locs do
    local loc = locs[n]
    local import = loc.occ.imp and idx.files[loc.file].imports[loc.occ.imp]
    if import and import.item and import.item:match('[^.]*$') == loc.name then
      add(loc.file, loc.bufnr, loc.occ.imp)
    end
  end

  -- the names it goes by so far; whether it is a default export, which importers name as they like
  local names, whole, done, group = { [links.name] = true }, false, {}, nil
  for target in pairs(far and links.targets or {}) do
    group = langs.group(idx.files[target.defs[1].file].lang)
    whole = whole or target.file ~= nil and is_whole(idx, target.file, links.name)
  end
  local more = group ~= nil
  while more do
    more = false
    for file, entry in pairs(idx.files) do
      for i, import in ipairs(langs.group(entry.lang) == group and entry.imports or {}) do
        local want = import.item or not import.alias and import.name or 'default'
        local maybe = names[want:match('[^.]*$')] or want == 'default' and whole
        if maybe and not done[import] and links:leads(file, i) then
          done[import] = true
          add(file, nil, i)
          for _, name in pairs({ import.name, import.as }) do
            more = more or not names[name]
            names[name] = true
          end
        end
      end
    end
  end
  return locs, lost
end

--- The imports in the project of the file that import number `i` of `file` certainly leads to.
local function imports_like(idx, file, i, part)
  local import = idx.files[file].imports[i]
  -- (the files of a package in Go have the same importers, but for its tests, which have none)
  local files = vim.tbl_filter(function(path)
    return not path:find('_test%.go$')
  end, vim.tbl_keys(index.resolve(idx, file, part or import.path)))
  local target = (#files == 1 or pack_of(idx, file).dir_package) and files[1]
  local locs = target and require('nvim-treesitter-locals.move').importers(idx, target) or {}
  local certain = part
    or vim.iter(locs):any(function(loc)
      return loc.file == file and loc.row == import.path_pos[1] and loc.col == import.path_pos[2]
    end)
  return certain and sorted(locs, file) or {}
end

--- The imports of the buffer's file in the project, or why they cannot be told.
---@param bufnr integer
---@param cb fun(locs?: tsl.Location[], err?: string)
function M.importers(bufnr, cb)
  local root, file = index.root(bufnr), index.path(bufnr)
  if not root then
    return cb(nil, 'listing importers needs `cross_file` and a project')
  end
  index.update(root, function(idx)
    local entry = idx.files[file]
    if not entry or not langs.get(entry.lang).imports then
      return cb(nil, 'not known what imports a file like this one')
    end
    cb(sorted(require('nvim-treesitter-locals.move').importers(idx, file), file))
  end)
end

--- The other names the file of `def` exports it under: the `b` of `export { a as b }`, `exports.b = a`.
-- ponytail: read from the text, when both names are on one line; not where another file does that with an import
---@param idx tsl.Index
---@param def tsl.Location
---@param locs tsl.Location[] all of its occurrences
---@return tsl.Location[]
local function given_names(idx, def, locs)
  local out = {}
  if def.vis ~= 'export' or langs.group(idx.files[def.file].lang) ~= 'ecma' then
    return out
  end
  local lines = read_lines(def.file, def.bufnr, 0, 1e7)
  for _, loc in ipairs(locs) do
    local line = loc.file == def.file and loc.vis == 'export' and lines[loc.row + 1] or ''
    local name = line:sub(loc.end_col + 1):match('^%s+as%s+([%w_$\128-\255]+)')
      or line:sub(1, loc.col):match('([%w_$\128-\255]+)%s*[:=]%s*$')
    collect(
      out,
      def.file,
      def.bufnr,
      vim.tbl_filter(function(sym)
        return sym.ns == 'module'
      end, name and index.at(idx, def.file, name) or {}),
      function(occ)
        return occ.def and occ.row == loc.row
      end
    )
  end
  return out
end

--- Every occurrence of the symbol under `pos`, definitions included (`loc.def`). On the path of an
--- import, the imports of that file.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.references(bufnr, pos, cb)
  linked(bufnr, pos, function(occ, analysis, locs, idx, links)
    if not occ then
      return imported_file(bufnr, analysis, pos, cb, imports_like)
    end
    local file = index.path(bufnr)
    locs = with_aliases(locs or {}, idx, links, true)
    -- the name of an import, or one exported again: also what it stands for, and the other uses of that
    local def = split_defs(locs)[1]
    for _, i in
      ipairs(idx and occ and not def and (occ.imp and { occ.imp } or occ.sym.imports) or {})
    do
      def = def or follow(idx, file, i, nil, occ.ns)[1]
    end
    local function add(list)
      for _, from in ipairs(list) do
        local listed = vim.iter(locs):any(function(loc)
          return loc.occ == from.occ
        end)
        if from.sym and not listed then
          local others, other_links = link(idx, from, idx.files[from.file].lang)
          vim.list_extend(locs, (with_aliases(others or {}, idx, other_links, true)))
        end
      end
    end
    if idx and def and def.sym then
      local source, way = source_of(idx, def)
      add(way)
      add(given_names(idx, source, locs))
    end
    cb(sorted(locs, file))
  end)
end

--- The same without the definitions. An import is a usage.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.usages(bufnr, pos, cb)
  M.references(bufnr, pos, function(locs)
    cb(vim.tbl_filter(function(loc)
      return not real_def(loc)
    end, locs))
  end)
end

local MAX_FAST = 20 -- `highlights` looks at other files when no more than these define the name

--- Occurrences of the symbol under `pos` in its own buffer: those `references` has, as far as an index
--- that is there tells. This runs when the cursor rests, and waits for nothing.
---@param bufnr integer
---@param pos integer[]
---@return tsl.Location[]
function M.highlights(bufnr, pos)
  local occ, analysis = origin(bufnr, pos)
  if not occ or not analysis then
    return {}
  end
  local file, sym = index.path(bufnr), occ.sym
  local named = collect({}, file, bufnr, { sym }) -- uses of the name that may all be the same
  if not index.shared(sym, file, analysis.lang) then
    return sorted(named, file)
  end
  local main = analysis == locals.get(bufnr)
  local idx = main and index.loaded(bufnr, file)
  if idx and index.common(idx, sym.name, MAX_FAST) then
    idx = nil -- ponytail: `__init__`, `name`: to tell all of them apart takes too long here
  end
  local from = { file = file, bufnr = bufnr, row = occ.row, col = occ.col, sym = sym, occ = occ }
  local ok, locs, links =
    pcall(link, idx or index.single(analysis, file), from, analysis.lang, 'fast') -- (a damaged index raises an error)
  if not ok or not locs or not links then
    return sorted(named, file)
  end
  locs = vim.tbl_filter(function(loc)
    return loc.file == file
  end, locs)
  if main and not idx and index.root(bufnr) then -- other files may tell more: leave out only what is something else in this one
    vim.list_extend(
      locs,
      vim.tbl_filter(function(loc)
        return next(links.targets) == nil or not real_def(loc) and links:bind(loc) ~= 'bound'
      end, named)
    )
  end
  return sorted(locs, file)
end

-- For the other files.
M.with_index = with_index
M.link = link
M.linked = linked
M.split_defs = split_defs
M.imported_file = imported_file
M.fitting = fitting
M.nearest = nearest
M.body_of = body_of
M.with_aliases = with_aliases

return M
