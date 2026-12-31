-- Go to definition, declaration and type definition. Functions taking `cb` may answer later (the index builds
-- in the background).

local api = vim.api
local locals = require('nvim-treesitter-locals.locals')
local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')
local locations = require('nvim-treesitter-locals.locations')
local places = require('nvim-treesitter-locals.places')
local links = require('nvim-treesitter-locals.links')
local lookup = require('nvim-treesitter-locals.lookup')

local analysis_of = locations.analysis_of
local as_occ = locations.as_occ
local collect = locations.collect
local is_class = locations.is_class
local is_def = locations.is_def
local is_function = locations.is_function
local name_node = locations.name_node
local origin = locations.origin
local read_lines = locations.read_lines
local real_def = locations.real_def
local sorted = locations.sorted
local standing = locations.standing

local defined = places.defined
local defs_at = places.defs_at
local follow = places.follow
local lineage = places.lineage
local pack_of = places.pack_of
local passed_on = places.passed_on
local source_of = places.source_of
local type_places = places.type_places

local delegates = links.delegates
local root_of = links.root_of

local body_of = lookup.body_of
local fitting = lookup.fitting
local imported_file = lookup.imported_file
local link = lookup.link
local linked = lookup.linked
local nearest = lookup.nearest
local split_defs = lookup.split_defs
local with_index = lookup.with_index

local M = {}

--- The function of the same file that a field of Lua is set to by its name: `{ get = get }`, `M.get = get`.
---@param idx tsl.Index
---@param loc tsl.Location the field
---@return tsl.Location?
local function set_to(idx, loc)
  if idx.files[loc.file].lang ~= 'lua' or loc.vis ~= 'member' or loc.kind ~= 'field' then
    return nil
  end
  local lines = read_lines(loc.file, loc.bufnr, loc.row, loc.row + 1)
  local line, below = lines[1] or '', lines[2] or ''
  local col, name, rest = line:match('^%s*=%s*()([%a_][%w_]*)%s*(.?.?)', loc.end_col + 1)
  local alone = name and rest:find('^[;}]')
  if name and rest:find('^,') then
    alone = line:sub(loc.col, loc.col) ~= '.' -- `M.a, M.b = a, b`
  elseif name and (rest == '' or rest == '--') then -- unless the next line goes on with it
    alone = not (
      below:find('^%s*[^%w_%s}%-]')
      or below:find('^%s*or%f[^%w_]')
      or below:find('^%s*and%f[^%w_]')
    )
  end
  local analysis = alone
    and (loc.bufnr and locals.get(loc.bufnr) or analysis_of(idx, loc.file, name)) -- which one is visible there takes the whole file
  local value = analysis and analysis:at(loc.row, col - 1)
  return value
      and is_function(value.sym.kind)
      and collect({}, loc.file, loc.bufnr, { value.sym }, is_def)[1]
    or nil
end

--- The call of a constructor whose name, `this` or `super` is under `pos`: where a name of the class is,
--- and the number of arguments.
---@param bufnr integer
---@param pos integer[]
---@param analysis? tsl.Analysis that of the buffer, when it is known
---@return integer[]? at, integer? count
local function construction(bufnr, pos, analysis)
  analysis = analysis or not index.undecided(bufnr) and locals.get(bufnr, pos) or nil
  local construct = analysis and langs.get(analysis.lang).construct
  if not construct then
    return nil
  end
  for col = pos[2], math.max(pos[2] - 1, 0), -1 do
    local range = { pos[1], col, pos[1], col + 1 }
    local tree = locals.parser(bufnr):language_for_range(range):tree_for_range(range)
    local node = tree and tree:root():named_descendant_for_range(unpack(range))
    local name, args = nil, nil
    if node then
      name, args = construct(node)
    end
    if name and args then
      local count = 0
      for arg in args:iter_children() do
        count = count + (arg:named() and not arg:type():find('comment') and 1 or 0)
      end
      return { name:start() }, count
    end
  end
end

--- The constructors of a class that take `count` arguments, all when none does, the class without any.
---@param class tsl.Location
---@param locs tsl.Location[] all occurrences of the class
---@param count integer
---@param lang string
---@return tsl.Location[]
local function constructors(class, locs, count, lang)
  local all = vim.tbl_filter(function(loc)
    return loc.occ.range
      and not loc.def
      and not loc.weak
      and loc.file == class.file
      and class.range[1] <= loc.row
      and loc.row <= class.range[2]
  end, class.range and locs or {})
  local name, text = nil, nil
  if #all > 0 then
    name, text = name_node(class, lang)
  end
  local decl = name and name:parent()
  if not decl then
    return { class }
  end
  local root, header, fits = decl:tree():root(), decl:field('parameters')[1], {}
  local function consider(loc, params)
    local n, rest = 0, false
    for param in (params and params:iter_children() or function() end) do
      n = n + (param:type() == 'formal_parameter' and 1 or 0)
      rest = rest or param:type() == 'spread_parameter'
    end
    fits[#fits + 1] = (n == count or rest and n < count) and loc or nil
  end
  local whole = false -- whether the body of a record has the constructor that its header stands for
  for _, loc in ipairs(all) do
    local node = root:named_descendant_for_range(loc.row, loc.col, loc.row, loc.end_col)
    local params = node and node:parent() and node:parent():field('parameters')[1] or header -- (`R { ... }`)
    whole = whole
      or header ~= nil
        and vim.treesitter.get_node_text(params, text) == vim.treesitter.get_node_text(header, text)
    consider(loc, params)
  end
  if header and not whole then
    all[#all + 1] = class
    consider(class, header)
  end
  return #fits > 0 and fits or all
end

--- The parameters that the keyword argument `occ` sets (Python): `size` in `def f(size)` for `f(size=1)`, those of
--- `__init__` or `__new__` when it is a class that is called, or of the nearest base that takes it.
---@param bufnr integer
---@param idx tsl.Index
---@param occ tsl.Occ
---@param cb fun(locs: tsl.Location[])
local function parameters(bufnr, idx, occ, cb)
  local name = occ.sym.name
  local node = vim.treesitter.get_node({ bufnr = bufnr, pos = { occ.row, occ.col } })
  node = langs.closest(node, { call = true })
  local callee = node and node:field('function')[1]
  callee = callee and callee:field('attribute')[1] or callee
  if not callee then
    return cb({})
  end
  local read, count = {}, 0 ---@type table<string, tsl.Symbol[]> the parameters called `name` in a file
  --- Those of the functions defined at `locs`.
  -- ponytail: every file is parsed whole, on the main loop, so a method that more than ten define has to do without
  local function of(locs)
    local out = {}
    for _, loc in ipairs(locs) do
      if not read[loc.file] then
        count = count + 1
        local analysis = count <= 10 and analysis_of(idx, loc.file, name) or nil
        read[loc.file] = vim.tbl_filter(function(sym)
          return sym.name == name and sym.kind == 'parameter' and sym.scope ~= nil
        end, analysis and analysis.symbols or {})
      end
      for _, sym in ipairs(read[loc.file]) do
        local here = sym.scope[1] == loc.row and sym.scope[2] <= loc.col
        collect(out, loc.file, loc.bufnr, here and { sym } or {}, function(o)
          return o == sym.defs[1] -- the others set it in the body
        end)
      end
    end
    return count <= 10 and out or {}
  end
  M.definition(bufnr, { callee:start() }, function(locs)
    local out = {}
    for _, loc in ipairs(locs) do
      if is_function(loc.kind) then
        vim.list_extend(out, of({ loc }))
      elseif is_class(loc.kind) then
        for _, class in ipairs((lineage(idx, loc.file, loc.name, idx.files[loc.file].bases))) do
          local found = {}
          for _, new in ipairs({ '__init__', '__new__' }) do
            vim.list_extend(
              found,
              of(collect({}, class.file, nil, index.at(idx, class.file, new) or {}, function(o)
                return o.def and o.recv == class.name
              end))
            )
          end
          if #found > 0 then
            vim.list_extend(out, found)
            break
          end
        end
      end
    end
    cb(sorted(out, index.path(bufnr)))
  end)
end

--- The path up to `occ`, a module that something is reached through (Rust): `crate::io` for the `io` of
--- `crate::io::Read`, of `use crate::{io::Read}` or of `pub(in crate::io)`.
---@param bufnr integer
---@param occ tsl.Occ
---@return string?
local function module_path(bufnr, occ)
  local node = vim.treesitter.get_node({ bufnr = bufnr, pos = { occ.row, occ.col } })
  local around = node and node:parent()
  local path = node and around and vim.treesitter.get_node_text(node, bufnr) or ''
  if not path:find('^%l') or not around:type():find('^scoped') then
    return nil
  elseif node:equal(around:field('name')[1] or around) then
    path, node, around = vim.treesitter.get_node_text(around, bufnr), around, around:parent()
    if
      not around
      or not around:type():find('^scoped')
        and around:type() ~= 'visibility_modifier'
        and occ.sym.ns ~= 'mod'
    then
      return nil
    end
  end
  while around do
    local before = around:type() == 'scoped_use_list' and around:field('path')[1]
    path = before
        and not before:equal(node)
        and vim.treesitter.get_node_text(before, bufnr) .. '::' .. path
      or path
    node, around = around, around:parent()
  end
  return (path:gsub('%s', ''))
end

--- Where the symbol under `pos` is defined. Real definitions win over declarations, and those
--- over imports. A call that creates an object leads to the constructor.
---@param bufnr integer
---@param pos integer[]|tsl.Named
---@param cb fun(locs: tsl.Location[], decls?: tsl.Location[], idx?: tsl.Index) `decls`: the declarations, next to definitions
---@param class? boolean for a constructor, or a call of one, its class
---@param all? boolean with the keys of literals that have a type, which may hold a function
---@param known? tsl.Analysis that of the buffer, when it is known
function M.definition(bufnr, pos, cb, class, all, known)
  local at, count = nil, nil
  if not pos.name then
    at, count = construction(bufnr, pos, known)
  end
  linked(bufnr, at or pos, function(occ, analysis, locs, idx, links)
    local rust = idx and occ and analysis.lang == 'rust' and not pos.name
    local path = rust and not occ.def and not occ.sym.imports and module_path(bufnr, occ)
    local first = path and path:match('^[%w_]+')
    if
      path
      and first
      and not vim
        .iter(first == 'crate' and {} or index.at(idx, index.path(bufnr), first) or {})
        :any(function(sym)
          return #sym.defs > 0
        end)
    then
      local modules = not index.STD[first] and follow(idx, index.path(bufnr), path, true) or {}
      if #modules > 0 or index.STD[first] then
        return cb(modules, nil, idx)
      end
    end
    if rust and occ.at == 'val' and not occ.def then
      local own = {}
      M.type_definition(bufnr, { occ.row, occ.col }, function(places)
        own = vim.tbl_filter(function(loc)
          return real_def(loc)
            and vim.iter(places):any(function(place)
              return loc.file == place.file and loc.recv == place.name
            end)
        end, locs)
      end, { analysis = analysis }, idx)
      if #own == 0 and links.library then
        return cb({}, nil, idx) -- `x.len()` on something of unknown type
      end
      local trait = vim.iter(own):any(function(loc) -- any type that has it may be meant
        return (defined(idx, loc.file, loc.recv) or {}).kind == 'interface'
      end)
      locs = #own > 0 and not trait and own
        or vim.tbl_filter(function(loc)
          return not (loc.def and delegates({ file = index.path(bufnr), row = occ.row }, loc))
        end, locs)
    end
    locs = fitting(idx, bufnr, occ, locs, pos.file)
    local defs, decls, imports = split_defs(locs, not class and occ or nil, all)
    local file = pos.file or index.path(bufnr)
    if
      occ
      and idx
      and analysis.lang == 'python'
      and #defs > 0
      and (occ.def or not occ.loose)
      and not occ.sym.name:find('^__')
      and vim.iter(defs):all(function(loc)
        return loc.occ.loose
      end)
    then -- `c.debug = True` on something of unknown type: what the one class that has it defines
      local real, of = {}, {}
      for _, group in pairs(links.groups) do
        if group.member and not group.loose then
          of[root_of(group)] = true
          vim.list_extend(real, group.defs)
        end
      end
      defs = vim.tbl_count(of) == 1 and real or defs
    end
    defs, decls =
      nearest(idx, file, occ and occ.sym, locs, defs),
      nearest(idx, file, occ and occ.sym, locs, decls)
    if not occ then
      return imported_file(bufnr, analysis, pos, cb)
    end
    if idx and not pos.name and (occ.sym.ns == 'argument' or occ.kind == 'argument') then
      return parameters(bufnr, idx, occ, function(found)
        cb(#found > 0 and found or defs, nil, idx)
      end)
    end
    local passed, there = idx and passed_on(idx, file, occ, occ.sym.name) or {}, {}
    for _, loc in ipairs(passed) do
      vim.list_extend(there, follow(idx, loc.file, loc.occ.imp))
    end
    if #passed > 0 then
      return cb(#there > 0 and there or passed)
    end
    --- Where the imports that bind the name lead: it may go by another name there
    --- (`import { orig as alias }`) or be the module itself (a default import).
    local function followed(all)
      local out = {}
      for _, i in ipairs(occ.imp and { occ.imp } or occ.sym.imports or {}) do
        vim.list_extend(out, follow(all, file, i, nil, occ.ns))
      end
      return out
    end
    local import = occ.sym.imports and analysis.imports[occ.sym.imports[1]]
    if not idx and import and import.item then -- `local f = require('m').g`
      return with_index(bufnr, analysis, function(all)
        local out = followed(all)
        cb(#out > 0 and out or defs, nil, all)
      end)
    end
    if #defs == 0 and #decls == 0 and idx then
      defs = followed(idx)
      local via = analysis.imports[(occ.via or {})[1]]
      if #defs == 0 and occ.sym.ns == 'mod' and occ.recv and (not via or via.path == via.name) then
        defs = follow(idx, file, (via and via.path or occ.recv) .. '::' .. occ.sym.name, true) -- `b` in `crate::b::c`
      elseif
        #defs == 0
        and analysis.lang == 'python'
        and occ.at == 'imp'
        and not occ.deep
        and #occ.via == 1
      then
        local whole = via.alias and not via.item or vim.deep_equal(via.pos, via.path_pos) -- `import a.b as x`, `import a`
        local path = whole and via.path
          or via.path .. (via.path:find('%.$') and '' or '.') .. (via.item or via.name)
        defs = follow(idx, file, path .. '.' .. occ.sym.name, true)
      end
    end
    if idx and #defs > 0 and not pack_of(idx, file).merge_exports then
      -- a method of an interface is no prototype of the others (one next to a body of its own is)
      vim.list_extend(
        defs,
        vim.tbl_filter(function(loc)
          return loc.vis == 'member'
            and loc.recv ~= nil
            and is_function(loc.kind)
            and loc.group.decl
        end, decls)
      )
    end
    local sources = {}
    for _, loc in ipairs(idx and defs or {}) do
      vim.list_extend(
        sources,
        vim.tbl_map(function(source)
          return #defs <= 10 and set_to(idx, source) or source -- (it reads the whole file)
        end, (select(3, source_of(idx, loc))))
      )
      local on = not pos.name
        and occ.def
        and loc.file == file
        and loc.row == occ.row
        and loc.col == occ.col
      local bodies = on and body_of(idx, loc, file) or {}
      if #bodies > 0 then
        sources = bodies
        break
      end
    end
    defs = idx and sorted(sources, file) or defs
    if occ.range and not occ.def and not occ.kind and not class then -- the name of a Java constructor
      return cb(vim.tbl_filter(function(loc)
        return loc.file == file and loc.row == occ.row and loc.col == occ.col
      end, locs))
    elseif count and not class then
      defs = vim
        .iter(defs)
        :map(function(loc)
          return constructors(loc, locs, count, analysis.lang)
        end)
        :flatten()
        :totable()
    end
    local own = vim.tbl_filter(function(loc) -- other files import it as well
      return loc.file == file
    end, imports)
    cb(
      #defs > 0 and defs or #decls > 0 and decls or (#own > 0 or rust) and own or imports,
      #defs > 0 and decls or nil,
      idx
    )
  end, true, nil, known)
end

--- Where the symbol under `pos` is declared: its prototype or forward declaration, else the
--- import that brings it into the file, else its definition.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.declaration(bufnr, pos, cb)
  linked(bufnr, pos, function(occ, analysis, locs, idx)
    if not occ then
      return imported_file(bufnr, analysis, pos, cb)
    end
    locs = fitting(idx, bufnr, occ, locs)
    local defs, decls = split_defs(locs, occ)
    local file = index.path(bufnr)
    local imports = idx and passed_on(idx, file, occ, occ.sym.name) or {}
    for _, i in ipairs(#decls == 0 and occ.sym.imports or {}) do
      local at = analysis.imports[i].pos
      if at then
        imports[#imports + 1] = {
          file = file,
          bufnr = bufnr,
          row = at[1],
          col = at[2],
          end_col = at[3],
          name = occ.sym.name,
          kind = 'import',
          vis = 'extern',
          def = true,
        }
      end
    end
    cb(
      #decls == 0 and #imports > 0 and sorted(imports, file)
        or nearest(idx, file, occ.sym, locs, #decls > 0 and decls or defs)
    )
  end, true)
end

local NO_TYPE = langs.set(
  'var parameter function method field constant constructor macro label namespace import file'
)

-- Declarations of another name for a type, by the field of that.
local ALIAS = {
  type_definition = 'type',
  alias_declaration = 'type',
  type_item = 'type',
  type_alias = 'type',
  type_spec = 'type',
  type_alias_declaration = 'value',
}

-- Languages where a value of an enum does not have the others as members.
local ENUMS = langs.set('cpp rust typescript tsx zig')

local parsed = {} ---@type table<string, table> files that types were looked up in, for as long as the index says the same about them

--- Where the type of the symbol under `pos` is defined, as far as the code names it: with a variable or
--- field, as the result of a function, or in `x = User()`. A type leads to itself.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[]|tsl.Place[], open?: boolean)
---@param known? tsl.Typing|{ analysis: tsl.Analysis }|{ file: string, sources: table, whole: boolean } what the buffer is while the member at `pos`
---  is typed, or a file of the index and what was read for it, `whole` if the variables in its functions count as well:
---  `cb` gets where the members of the object in front of it are, if that is certain, and whether there may be more
---@param all? tsl.Index with `known`
function M.type_definition(bufnr, pos, cb, known, all)
  local typed = require('nvim-treesitter-locals.typed') -- (here: nothing else needs it)
  if not known and index.undecided(bufnr) then
    return index.update(index.root(bufnr) --[[@as string]], function()
      M.type_definition(bufnr, pos, cb)
    end)
  end
  local occ, analysis ---@type tsl.Occ?, tsl.Analysis?
  if not (known and known.file) then
    occ, analysis = origin(bufnr, pos, known and known.analysis)
    if not analysis then
      return cb({})
    end
  end
  local function run(idx)
    if analysis and not api.nvim_buf_is_valid(bufnr) then
      return cb({})
    end
    local file, sources = known and known.file or index.path(bufnr), known and known.sources or {}
    local range = { pos[1], pos[2], pos[1], pos[2] }
    if analysis then
      local parser = locals.parser(bufnr)
      local ltree = parser:language_for_range(range)
      ltree = ltree:lang() == parser:lang() and parser or ltree
      sources[file] = {
        file = file,
        bufnr = bufnr,
        text = bufnr,
        analysis = analysis,
        root = locals.tree(
          (ltree:tree_for_range(range) or ltree:trees()[1]):root(),
          bufnr,
          ltree:lang()
        ),
      }
    end
    if known and known.root then
      sources[file].text, sources[file].root = known.text, known.root
    end

    local function source(path)
      if known and not (known.whole and path == known.file) and not sources[path] then -- for each letter that is typed: what the index says has to do
        local entry = idx.files[path]
        if not parsed[path] or parsed[path].entry ~= entry then
          parsed = vim.tbl_count(parsed) < 8 and parsed or {}
          local text = table.concat(read_lines(path, nil, 0, 1e7), '\n') .. '\n'
          local root = locals.parse(text, entry.lang)
          parsed[path] = {
            file = path,
            text = text,
            root = root,
            entry = entry,
            analysis = {
              lang = entry.lang,
              imports = entry.imports,
              at = function(_, row, col)
                local node = root:named_descendant_for_range(row, col, row, col)
                local name = node and vim.treesitter.get_node_text(node, text)
                return as_occ(standing(path, nil, index.at(all, path, name) or {}, row, col))
              end,
            },
          }
        end
        sources[path] = parsed[path]
      elseif not sources[path] then
        local text = table.concat(read_lines(path, nil, 0, 1e7), '\n') .. '\n'
        local lang = idx.files[path].lang
        local root = locals.parse(text, lang)
        sources[path] =
          { file = path, text = text, root = root, analysis = locals.analyze(root, text, lang) }
      end
      return sources[path]
    end
    local function node_of(loc)
      local src = source(loc.file)
      local node = src.root:named_descendant_for_range(loc.row, loc.col, loc.row, loc.end_col)
      -- (the index may be about another text)
      return known
          and loc.kind ~= 'file'
          and (not node or vim.treesitter.get_node_text(node, src.text) ~= loc.name)
          and src.root
        or node
    end

    --- Whether `loc` defines a type, and no type parameter.
    local function is_type(loc)
      if loc.vis ~= 'local' and idx.files[loc.file].lang ~= 'zig' then
        return not NO_TYPE[loc.kind]
      end
      local decl = loc.kind ~= 'file' and node_of(loc):parent()
      if not decl or idx.files[loc.file].lang ~= 'zig' then
        return decl
          and not NO_TYPE[loc.kind]
          and not decl:type():find('type_param')
          and decl:type() ~= 'infer_type'
      end
      local value = decl:named_child(decl:named_child_count() - 1)
      local text, result = source(loc.file).text, decl:field('type')[1]
      if decl:type() == 'function_declaration' then -- `fn List(T: type) type`
        return result ~= nil and vim.treesitter.get_node_text(result, text) == 'type'
      end
      return decl:type() == 'variable_declaration'
        and (
          value:type():find('^%l+_declaration$')
          or value:type() == 'error_set_declaration'
          or vim.treesitter.get_node_text(value, text) == '@This()'
        )
    end

    local types, places_of
    local busy = {} ---@type table<string, true> what is being looked at: `x = x.y`
    local function spot(file, occ) -- (what is made from the index is another table each time)
      return ('%s:%d:%d'):format(file, occ.row, occ.col)
    end

    --- Where the members of `type` are: with it and all it is based on. `open`: there may be more.
    function places_of(type)
      local pack = pack_of(idx, type.file)
      -- (the parser may not see all of a class with macros in it)
      local broken = known
          and pack.merge_exports
          and type.occ
          and node_of(type):parent():has_error()
        or false
      if known and (idx.files[type.file].lang == 'c' or idx.files[type.file].lang == 'zig') then -- (based on nothing)
        return { type }, broken
      end
      local places, open = lineage(idx, type.file, type.name, idx.files[type.file].bases)
      places[1] = known and pack.merge_exports and type or places[1]
      if not known or pack.merge_exports then
        return places, open or broken
      end
      local lang, name = idx.files[type.file].lang, type.name
      for path, entry in pairs(idx.files) do -- an `impl` or method in another file
        if
          path ~= type.file
          and entry.lang == lang
          and (entry.bases[name] or (idx.owners[name] or {})[path])
          and vim.iter(type_places(idx, path, name, entry.bases)):any(function(at)
            return at.file == type.file and at.name == name
          end)
        then
          vim.list_extend(places, { { file = path, name = name } })
          vim.list_extend(places, (lineage(idx, path, name, entry.bases)))
        end
        for param, names in pairs(lang == 'rust' and entry.lang == lang and entry.bases or {}) do
          if names.impls and not names.at then -- `impl<T> Trait for T`
            for _, place in ipairs((lineage(idx, path, param, entry.bases))) do
              places[#places + 1] = { file = place.file, name = place.name, loose = true }
            end
          end
        end
      end
      if lang == 'go' and type.occ and not busy[spot(type.file, type.occ)] then
        busy[spot(type.file, type.occ)] = true
        local decl = node_of(type):parent()
        local body = decl and decl:field('type')[1]
        body = body and body:type() == 'struct_type' and body:named_child(0) or body
        for _, child in ipairs(body and body:named_children() or {}) do
          local embeds = child:type() == 'field_declaration'
              and not child:field('name')[1]
              and child:field('type')[1]
            or child:type() == 'type_elem' and child:named_child(0)
          local found = embeds and types(source(type.file), embeds) or {}
          open = open or embeds and #found == 0
          for _, other in ipairs(found) do
            local more, unclear = places_of(other)
            vim.list_extend(places, more)
            open = open or unclear
          end
        end
        busy[spot(type.file, type.occ)] = nil
      end
      if lang == 'rust' then -- (nearly all there have traits of the library)
        open = vim.iter(places):any(function(place)
          return vim
            .iter((idx.files[place.file].bases[place.name] or {}).impls or {})
            :any(function(impl)
              return impl.trait:match('%w+$') == 'Deref' -- it has the members of another type too
            end)
        end)
      end
      return places, open
    end

    local of, meant

    --- What `node` of `src` means there (or the occurrence `at`): definitions that are certain. And whether it
    --- also names a function: C++ `stat()`, next to `struct stat`.
    function meant(src, node, at)
      local lang = src.analysis.lang
      at = at or src.analysis:at((node:start()), (select(2, node:start())))
      if not at and node:type() == 'string' then -- `x: "User | None"`
        local text, out = vim.treesitter.get_node_text(node, src.text), {}
        local plain = not text:find('Callable')
          and not text:find('Annotated')
          and text:match('^["\']([%w_%s|,%[%]]+)["\']$')
        for word in (plain or ''):gmatch('[%w_]+') do
          local def = ((src.analysis.top.syms[word] or {})[1] or { defs = {} }).defs[1]
          vim.list_extend(out, def and meant(src, node, def) or {})
        end
        return out
      elseif not at then
        local stands_for = langs.get(lang).stands_for
        local to = stands_for and stands_for(node, src.text)
        at = to and src.analysis:at(to[1], to[2])
      end
      if not at then
        return {}
      end
      local sym, object, element, how = at.sym, nil, nil, nil
      if sym.vis == 'member' and not at.def then
        object, element, how = typed.object(node)
      end

      --- In Rust `x.pet` is the field and `x.pet()` the method, where a type has both.
      local function fitting(defs)
        local around = lang == 'rust' and sym.vis == 'member' and node:parent()
        if not around then
          return defs
        end
        local call = around:parent()
        local method = around:type() == 'scoped_identifier'
          or around:type() == 'field_expression'
            and call:type() == 'call_expression'
            and call:field('function')[1]:equal(around)
        if at.def then
          method = is_function(at.kind)
        end
        local fit = vim.tbl_filter(function(def)
          return is_function(def.kind) == method
        end, defs)
        return #fit > 0 and fit or defs
      end

      local members, holds = {}, object and of(src, object, element, how or known and 'type') or {}
      for _, type in ipairs(not (element and #holds > 1) and holds or {}) do -- (`m[k].x`: of the key or the value)
        local found = {}
        for _, place in ipairs((places_of(type))) do
          found = #found > 0 and found
            or vim.tbl_filter(function(def)
              return not (known and place.range)
                or place.range[1] <= def.row and def.row <= place.range[2]
            end, defs_at(
              idx,
              { { file = place.file, name = sym.name, owner = place.name } }
            ))
        end
        found = (#found > 0 or known) and found
          or vim.tbl_filter(function(def) -- `typedef struct { int size; } Box;`, whatever the tag
            return type.range
              and def.file == type.file
              and type.range[1] <= def.row
              and def.row <= type.range[2]
          end, defs_at(idx, { { file = type.file, name = sym.name } }))
        vim.list_extend(members, fitting(found))
      end
      if #members > 0 then
        return members
      end
      local unknown = sym.vis == 'member'
        and not at.def
        and at.at == 'val'
        and not at.self -- `f()().name`, `.name`
        and node:parent():type() ~= 'field_initializer' -- (`A() : name(1) {}`)
      if (object or unknown) and at.at ~= 'own' and at.at ~= 'name' and at.at ~= 'imp' then
        return {}
      end
      local value = object
        and at.at ~= 'own'
        and vim.iter(meant(src, object)):any(function(def) -- of unknown type
          return def.kind == 'var' or def.kind == 'parameter' or def.kind == 'field'
        end)
      local from = {
        file = src.file,
        bufnr = src.bufnr,
        row = at.row,
        col = at.col,
        sym = sym,
        occ = at,
        new = known ~= nil,
      }
      local locs = index.shared(sym, src.file, lang)
          and link(idx, from, lang, known and 'fast' or true)
        or collect({}, src.file, src.bufnr, { sym })
      local own, self = {}, at.recv or at.self -- the types that have the member: another may have the only one that is found
      for _, place in
        ipairs(known and self and lineage(idx, src.file, self, idx.files[src.file].bases) or {})
      do
        own[place.name] = true
      end
      locs = vim.tbl_filter(function(loc)
        local other = known and not at.def and loc.recv and NO_TYPE[loc.kind] and not own[loc.recv]
        return not loc.weak
          and (not value or loc.recv == at.recv)
          and (not other or not at.recv and loc.file == src.file)
      end, locs)
      local defs, decls = split_defs(locs)
      defs = fitting(#defs > 0 and defs or decls)
      local out = {}
      if #defs == 0 then
        for _, i in ipairs(at.imp and { at.imp } or sym.imports or {}) do
          vim.list_extend(out, follow(idx, src.file, i, nil, at.ns))
        end
        for _, loc in ipairs(passed_on(idx, src.file, at, sym.name)) do
          vim.list_extend(out, follow(idx, loc.file, loc.occ.imp))
        end
      end
      for _, loc in ipairs(nearest(idx, src.file, sym, locs, defs)) do
        loc = source_of(idx, loc)
        if lang == 'zig' and loc.kind ~= 'file' then -- `const Self = @This();` in a struct with a name
          local there = source(loc.file)
          local decl = node_of(loc):parent()
          local value, outer =
            decl:named_child(decl:named_child_count() - 1), decl:parent() and decl:parent():parent()
          local named = outer
            and outer:type() == 'variable_declaration'
            and vim.treesitter.get_node_text(value, there.text) == '@This()'
          local own = named and there.analysis:at(outer:named_child(0):start())
          loc = own and collect({}, loc.file, loc.bufnr, { own.sym }, is_def)[1] or loc
        end
        local bodies = loc.occ and not known and body_of(idx, loc, src.file) or {} -- (see `original`)
        vim.list_extend(out, #bodies > 0 and bodies or { loc })
      end
      return out, vim.iter(locs):any(function(loc)
        return is_function(loc.kind)
      end)
    end

    --- The struct, class or the like that the type at `loc` is, which may be another name for one: `typedef struct A B;`
    local function original(loc)
      local decl = loc.kind ~= 'file' and loc.sym.ns ~= 'tag' and node_of(loc)
      while decl and (decl:type():find('identifier$') or decl:type():find('_declarator$')) do
        decl = decl:parent()
      end
      local field = decl and ALIAS[decl:type()]
      local to = field and decl:field(field)[1]
      if
        not to
        or to:type() == 'struct_type'
        or to:type() == 'interface_type'
        or to:type() == 'object_type'
      then
        return { loc }
      elseif busy[spot(loc.file, loc.occ)] then
        return {}
      end
      busy[spot(loc.file, loc.occ)] = true
      local out = types(source(loc.file), to)
      busy[spot(loc.file, loc.occ)] = nil
      if decl:type() == 'type_spec' then -- (Go: a type of its own, with the fields of the other)
        return #out == 0 and to:type() ~= 'qualified_type' and { loc } or {}
      end
      return out
    end

    --- The types that the names in `node` stand for. With `known` only one that a value has itself, or with `element`
    --- what it holds.
    function types(src, node, element)
      local out, names = {}, typed.names(node, src.text)
      if known and node then
        local owner = langs.get(src.analysis.lang).owner
        if owner and node:field('body')[1] and not node:field('name')[1] then -- `struct { int a; } x;`
          local first, _, last = node:range()
          return {
            {
              file = src.file,
              name = owner(node, src.text) or '',
              kind = 'type',
              range = { first, last },
              row = first,
              col = 0,
            },
          }
        elseif #names > 1 or not typed.plain(node, element and not owner) then
          return out
        end
      end
      for _, name in ipairs(names) do
        for _, loc in ipairs(meant(src, name)) do
          local is = loc.kind == 'file' and src.analysis.lang == 'zig' or is_type(loc)
          vim.list_extend(out, is and (known and original(loc) or { loc }) or {})
        end
      end
      local behind = #out == 0 and node and node:parent():field('type')[1] and node:next_sibling()
      if
        behind
        and behind:type() == 'ERROR'
        and behind:named_child_count() == 1
        and langs.get(src.analysis.lang).owner
      then
        return types(src, behind:named_child(0), element) -- `EXTERN win_T *curwin;`: the parser takes the macro for the type
      end
      return out
    end

    local function result_of(src, node)
      return typed.written(node, src.text) or {}
    end

    --- The types of what `loc` defines. `step`: it is the `a` of `b = a`, and no other may follow.
    local function types_of_def(loc, step, element)
      if loc.kind == 'file' or known and step and is_function(loc.kind) then
        return {}
      end
      local src = source(loc.file)
      local own = src.analysis:at(loc.row, loc.col)
      local all, lang = { result_of(src, node_of(loc)) }, src.analysis.lang
      if own and (lang == 'python' or lang == 'javascript') then -- where a variable may be set to anything later
        for _, other in ipairs(vim.list_extend(vim.list_slice(own.sym.defs), own.sym.refs)) do
          local node = other ~= own
            and other.recv == own.recv
            and src.root:named_descendant_for_range(other.row, other.col, other.row, other.end_col)
          local written = node and typed.written(node, src.text)
          if
            written and (written.type or written.value)
            or node and (other.def or typed.rebound(node))
          then
            all[#all + 1] = written or {}
          end
        end
      end
      local out = {}
      for _, written in ipairs(all) do
        local holder = known and element and lang == 'cpp' and node_of(loc):parent()
        if not holder or holder:type():find('^array') or holder:type():find('^pointer') then -- (else it has an operator)
          vim.list_extend(out, types(src, written.type, element))
        end
      end
      if vim.iter(all):any(function(written)
        return written.type
      end) then
        return out
      end
      local value = known and all[1].value
      if value then
        local object, inner, how = typed.base(value)
        return object and not (element and inner) and of(src, object, element or inner, how) or {}
      end
      for _, written in ipairs(all) do
        local made, found = typed.made(written.value, src.text), {}
        if made.type then
          found = types(src, made.type, element)
        elseif made.class and not (made.called and langs.group(lang) == 'ecma') then -- (no class is called without `new`)
          local defs, call = meant(src, made.class)
          for _, def in ipairs(defs) do
            local result = made.path
              and is_function(def.kind)
              and (lang == 'rust' or lang == 'zig')
              and result_of(source(def.file), node_of(def)).type
            if is_type(def) and not call then
              found[#found + 1] = def
            elseif result then -- `User::new()`
              local name = vim.treesitter
                .get_node_text(result, source(def.file).text)
                :gsub('^.*[!*]', '')
                :gsub('<.*', '')
              found = (name == 'Self' or name == '@This()' or name == def.recv)
                  and types(src, made.path)
                or found
            end
          end
        elseif made.name and not made.empty and not step then
          for _, def in ipairs(meant(src, made.name)) do
            vim.list_extend(
              found,
              is_type(def) and (known and {} or { def }) or types_of_def(def, true, element)
            )
          end
        end
        if #found == 0 and not made.empty and not written.unset then
          return {}
        end
        vim.list_extend(out, found)
      end
      return out
    end

    --- `how`: see typed.object, or 'type' when it may be the name of a type as well.
    function of(src, node, element, how)
      local at = src.analysis:at((node:start()), (select(2, node:start())))
      local out = {}
      local key = at and spot(src.file, at)
      if not key or busy[key] then
        return out
      end
      busy[key] = true
      for _, loc in ipairs(meant(src, node)) do
        local is = is_type(loc)
        if known and (is and not how or not is and is_function(loc.kind) ~= (how == 'called')) then
          out = {}
          break
        end
        vim.list_extend(
          out,
          is and (known and original(loc) or { loc }) or types_of_def(loc, nil, element)
        )
      end
      busy[key] = nil
      return out
    end

    local at = occ and { occ.row, occ.col, occ.row, occ.end_col } or range
    local src = source(file)
    if known then
      local name = src.root:named_descendant_for_range(pos[1], pos[2], pos[1], pos[2] + 1)
      local object, element, how = nil, nil, nil
      if name then
        object, element, how = typed.object(name)
      end
      local places, open = {}, false
      for _, type in ipairs(object and of(src, object, element, how) or {}) do
        local more, unclear = places_of(type)
        local arrow = name:prev_sibling():type() == '->'
          and vim.iter(more):any(function(place)
            return vim.iter(index.at(idx, place.file, 'operator->') or {}):any(function(sym)
              return vim.iter(sym.defs):any(function(def)
                return def.recv == place.name
              end)
            end)
          end)
        if arrow then -- (C++: what that returns)
          return cb({})
        end
        local decl = ENUMS[idx.files[type.file].lang]
          and type.kind ~= 'file'
          and node_of(type):parent()
        more[1].enum = decl
          and decl:named_child(decl:named_child_count() - 1):type():find('^enum') ~= nil
        vim.list_extend(places, more)
        open = open or unclear
      end
      return cb(places, open)
    end
    local node = src.root:named_descendant_for_range(unpack(at))
    local keyword = node and not occ and node:type():find('identifier$') -- `Self`
    local out = sorted(node and (occ and of(src, node) or keyword and types(src, node)) or {}, file)
    for i = #out, 2, -1 do
      local loc, tag = out[i], out[i - 1]
      if
        loc.file == tag.file
        and loc.name == tag.name
        and tag.range
        and loc.row <= tag.range[2]
      then
        table.remove(out, i) -- C++: `typedef struct Box { ... } Box;`
      end
    end
    cb(out)
  end
  if known and known.file then
    return run(all)
  elseif known then
    local file = index.path(bufnr)
    local idx = all and all.files[file] and index.with(all, file, analysis)
      or index.single(analysis, file)
    if all and analysis.part then -- (it defines what the file did before: what was found out about names holds)
      all.resolved = all.resolved or {}
      idx.links, idx.resolved = all.links, all.resolved
    end
    return run(idx)
  end
  with_index(bufnr, analysis, run)
end

return M
