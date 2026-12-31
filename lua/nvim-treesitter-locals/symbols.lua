-- What an editor asks about the symbol under the cursor: its definition, references, a rename,
-- its documentation, and symbol outlines. Answers combine the buffer's symbol table with the
-- workspace index. Functions taking `cb` may answer later (the index builds in the background).

local api = vim.api
local locals = require('nvim-treesitter-locals.locals')
local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')
local short = require('nvim-treesitter-locals.ui').short
local locations = require('nvim-treesitter-locals.locations')
local places = require('nvim-treesitter-locals.places')
local links = require('nvim-treesitter-locals.links')
local lookup = require('nvim-treesitter-locals.lookup')
local rename_symbol = require('nvim-treesitter-locals.rename_symbol')
local definition = require('nvim-treesitter-locals.definition')

local module_name = index.module_name

local collect = locations.collect
local is_class = locations.is_class
local is_def = locations.is_def
local is_exported = locations.is_exported
local is_function = locations.is_function
local origin = locations.origin
local real = locations.real
local real_def = locations.real_def
local sorted = locations.sorted

local defs_at = places.defs_at
local entity = places.entity
local find = places.find
local home = places.home
local included = places.included
local locate = places.locate
local pack_of = places.pack_of
local reach = places.reach
local source_of = places.source_of
local traits_around = places.traits_around
local type_places = places.type_places
local types_of = places.types_of

local meet = links.meet
local root_of = links.root_of

local body_of = lookup.body_of
local linked = lookup.linked
local split_defs = lookup.split_defs
local with_aliases = lookup.with_aliases
local with_index = lookup.with_index

local unread_of = rename_symbol.unread_of

local M = {}

M.cursor = locations.cursor
M.read_lines = locations.read_lines
M.lineage = places.lineage
M.references = lookup.references
M.usages = lookup.usages
M.highlights = lookup.highlights
M.importers = lookup.importers
M.definition = definition.definition
M.declaration = definition.declaration
M.type_definition = definition.type_definition
M.prepare_rename = rename_symbol.prepare_rename
M.rename = rename_symbol.rename

--- Whether the class used at `loc` is one an object is made of there: `new C(1)`, `C(1)` in Python and C++.
-- ponytail: read from the line, so a `new` on the one before is missed, as is `C{1}` anywhere but behind `=`,
-- `(` and `return`; the syntax tree tells, but incoming calls would have to parse every file.
---@param loc tsl.Location
---@param line string
---@param lang string
---@param fn tsl.Location the function around it
---@return boolean
local function creates(loc, line, lang, fn)
  local before, after = line:sub(1, loc.col), line:sub(loc.end_col + 1):gsub('^%s*%b<>', '')
  if before:find('%f[%w_]new%s+[%w_.:]*$') then
    return not after:find('^%s*%.')
      and not after:find('^%s*::')
      and not (lang == 'java' and after:find('^%s*%['))
  elseif lang ~= 'cpp' then
    return lang == 'python' and after:find('^%s*%(') ~= nil
  end
  return after:find('^%s*%(') and not before:find('<%s*$') -- (`function<C(int)>`)
    or after:find('^%s*{') and (before:find('[=(]%s*$') or before:find('%f[%w_]return%s+$')) ~= nil
    -- `C c(1);`, which is the head of a function anywhere else
    or fn.kind ~= 'file'
      and (fn.row < loc.row or fn.row == loc.row and fn.col < loc.col)
      and (';' .. before)
        :gsub('%f[%w_]const%s+', '')
        :gsub('%f[%w_]static%s+', '')
        :find('[;{}]%s*[%w_:]*$') ~= nil
      and after:find('^%s+[%w_]+%s*[({;]') ~= nil
end

-- Languages `creates` knows, by group or name.
local CREATES = { cpp = true, ecma = true, java = true, python = true }

---@class tsl.Module a module name in an import
---@field file string the file it means
---@field name string
---@field row integer
---@field col integer
---@field end_col integer

-- Languages where a module has a name in the code, and what stands between the names of a path.
local MODULE_SEP = { python = '.', go = '/', rust = '::' }

--- The import path under `pos` in a file of a language that move.lua knows, or the name taken from
--- one, which may be a module too (`from pkg import mod`). On a use of that name in Python, what is at
--- its import. With `within` nothing that can be renamed here, if `item` is a module at all: one of the
--- module `within` or, when that is false, what the import `imp` brings in.
---@param bufnr integer
---@param pos integer[]
---@return { group: string, pos?: integer[], path?: string, last?: integer, imp?: integer, item?: string, within?: string|false }? `pos`: in the import, `last`: end column
local function import_at(bufnr, pos)
  local occ, analysis = origin(bufnr, pos)
  local group = analysis and langs.group(analysis.lang)
  local move = require('nvim-treesitter-locals.move')
  local sym = occ and MODULE_SEP[group] and occ.sym
  if
    occ
    and sym
    and sym.vis == 'member'
    and occ.at == 'imp'
    and not occ.deep
    and not occ.imp
    and #occ.via == 1
  then
    return { group = group, item = sym.name, within = analysis.imports[occ.via[1]].path } -- `pkg.mod.name`
  end
  local from = sym
    and sym.vis ~= 'member'
    and not vim.iter(sym.defs):any(real)
    and analysis.imports[(sym.imports or {})[1]]
  if
    from
    and not from.alias
    and vim.iter(sym.imports):all(function(i)
      return analysis.imports[i].path == from.path and analysis.imports[i].name == from.name
    end)
  then
    if group ~= 'python' then
      return { group = group, item = sym.name, imp = sym.imports[1], within = false }
    elseif not occ.imp then
      pos = { from.pos[1], from.pos[3] - 1 }
      occ = analysis:at(pos[1], pos[2])
    end
  end
  if not analysis or not move.DIR_FILE[group] then
    return nil
  end
  local out
  for _, import in ipairs(analysis.imports) do
    local at = import.path_pos
    local on = at and at[1] == pos[1] and at[2] <= pos[2] and pos[2] <= at[3]
    if at and on and (not out or #import.path > #out.path) then -- `import a.b` is one of `a` as well
      local path, _, last = move.written(group, import)
      out = path and { group = group, path = path, last = last } or nil
    end
  end
  local import = not out and group == 'python' and occ and analysis.imports[occ.imp]
  local item = import and not import.tail and (import.item or not import.alias and import.name)
  if occ and item and item == occ.sym.name then
    local path = import.path .. (import.path:find('%.$') and '' or '.') .. item
    out = { group = group, path = path, last = occ.end_col, imp = occ.imp, item = item }
  end
  if out then
    out.pos = pos
  end
  return out
end

--- The module whose name is under `pos` in an import, or the reason it cannot be renamed. Neither when
--- there is something else.
---@param idx tsl.Index
---@param bufnr integer
---@param pos integer[]
---@return tsl.Module?, string? err
local function module_of(idx, bufnr, pos)
  local at = api.nvim_buf_is_valid(bufnr) and import_at(bufnr, pos)
  if not at then
    return nil
  end
  local from, path, group = index.path(bufnr), at.path, at.group
  if at.within then
    local function files(name)
      local found, rest = index.resolve_path(idx, from, name)
      return #rest == 0 and vim.tbl_keys(found) or {}
    end
    if
      #files(at.within .. (at.within:find('%.$') and '' or MODULE_SEP[group]) .. at.item) == 0
      or vim.iter(files(at.within)):any(function(file)
        return vim.iter(find(idx, file, at.item)):any(function(place)
          return place.name ~= nil -- a name in the package
        end)
      end)
    then
      return nil
    end
    return nil,
      ('"%s" is a module: %s'):format(
        at.item,
        group == 'python' and 'rename it where it is imported'
          or 'modules cannot be renamed in this language'
      )
  end
  local places = at.imp and locate(idx, from, at.imp) or {}
  for _, place in ipairs(places) do
    if place.name or module_name(place.file) ~= at.item then -- a name in the package
      return nil
    end
  end
  if at.imp and #places == 0 and group ~= 'go' then
    return nil
  elseif at.within == false then
    return nil, ('"%s" is a module: modules cannot be renamed in this language'):format(at.item)
  end
  pos = at.pos

  local move = require('nvim-treesitter-locals.move')
  local by_file = move.DIR_FILE[group] == '' -- C, C++, Zig: the path has the extension
  local written = path:match((by_file or group == 'ecma') and '[^/<]*$' or '[^./]*$')
  local col = at.last - #written
  local file = move.target(idx, from, path)
  if pos[2] < col then
    return nil, ('Only the last part of "%s" can be renamed'):format(path)
  elseif not file then
    return nil, ('It is not certain which file of the project "%s" is; not renaming'):format(path)
  end
  local name = vim.fs.basename(file):gsub('%.d(%.[cm]?ts)$', '%1'):gsub('%.[^.]*$', '')
  if name == move.DIR_FILE[group] or not vim.startswith(written, name) then
    return nil, ('"%s" stands for a folder; not renaming'):format(path)
  end
  return { file = file, name = name, row = pos[1], col = col, end_col = col + #name }
end

--- The module whose name is under `pos` in an import, or the reason it cannot be renamed. Neither when
--- there is something else, or no project.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(target?: tsl.Module, err?: string)
function M.module_at(bufnr, pos, cb)
  if not import_at(bufnr, pos) or not index.root(bufnr) then -- no need to wait for the index
    return cb(nil)
  end
  with_index(bufnr, locals.get(bufnr) --[[@as tsl.Analysis]], function(idx)
    local target, err = module_of(idx, bufnr, pos)
    local use = target and M.prepare_rename(bufnr, pos)
    if target and use then -- where the name is used, not where it is imported
      target.row, target.col, target.end_col = use.row, use.col, use.end_col
    end
    cb(target, err)
  end, true)
end

-- What the name of a module file may look like, where it need not be a name of the language.
local MODULE_NAME =
  { lua = '^[%w_\128-\255][%w_\128-\255-]*$', ecma = '^[%w_$@\128-\255][%w_$@.\128-\255-]*$' }
MODULE_NAME.c, MODULE_NAME.zig =
  '^[%w_\128-\255][%w_+.\128-\255-]*$', '^[%w_\128-\255][%w_.\128-\255-]*$'

--- Whether a file was changed by another program since its buffer was read or written, and that until
--- one of these is done again. An unmodified buffer may be read now ('autoread').
--- See `note_version` in init.lua.
---@param path string
---@return boolean
local function outdated(path)
  if vim.fn.bufloaded(path) == 0 then
    return false
  end
  local buf, changed = vim.fn.bufadd(path), false
  local tick = api.nvim_buf_get_changedtick(buf)
  local id = api.nvim_create_autocmd('FileChangedShell', {
    buffer = buf,
    callback = function()
      changed = true
    end,
  })
  vim.cmd.checktime(buf) -- (finds a change once)
  api.nvim_del_autocmd(id)
  local version, saves = index.stamp(path), vim.fn.undotree(buf).save_last
  if changed then
    vim.b[buf].ts_locals_version = { '', saves }
  end
  local noted = vim.b[buf].ts_locals_version or { version }
  -- saved since then without BufWritePost, by an autocommand say: the file is ours, unless a handler of
  -- the user kept a later change from us
  local ours = noted[1] == version
    or noted[2] ~= saves and #api.nvim_get_autocmds({ event = 'FileChangedShell' }) == 0
  return not ours or api.nvim_buf_get_changedtick(buf) ~= tick
end

--- What to edit when the module under `pos` and its file get another name, or the reason they cannot.
--- Nothing is changed yet.
---@param bufnr integer
---@param pos integer[]
---@param new_name string
---@param cb fun(err?: string, move?: tsl.Move, old?: string, new?: string) paths of the file
function M.rename_module(bufnr, pos, new_name, cb)
  local analysis = api.nvim_buf_is_valid(bufnr) and locals.get(bufnr)
  if not analysis then
    return cb('No module under the cursor')
  end
  with_index(bufnr, analysis, function(idx)
    local target, err = module_of(idx, bufnr, pos)
    if not target then
      return cb(err or 'No module under the cursor')
    end
    local move, old, name = require('nvim-treesitter-locals.move'), target.file, target.name
    local group, pack = langs.group(analysis.lang), langs.get(analysis.lang)
    local new = vim.fs.dirname(old) .. '/' .. new_name .. vim.fs.basename(old):sub(#name + 1)
    if new_name == name then
      return cb('That is already its name')
    elseif
      not (
        MODULE_NAME[group] and new_name:find(MODULE_NAME[group])
        or not MODULE_NAME[group] and langs.is_name(pack, new_name)
      )
      or group == 'ecma' and (new_name:find('%.$') or new_name:find('%.[cm]?[jt]sx?$'))
      or move.DIR_FILE[group] == ''
        and (new_name:find('%.$') or vim.endswith(new_name, old:match('%.[^.]*$')))
    then
      return cb(('"%s" is not a valid module name'):format(new_name))
    elseif group == 'python' and langs.is_keyword(pack, new_name) then
      return cb(('"%s" is a reserved word'):format(new_name))
    elseif new_name == move.DIR_FILE[group] then
      return cb(('"%s" stands for a folder; not renaming'):format(new_name))
    elseif vim.fn.tolower(new_name) == vim.fn.tolower(name) then
      return cb('Only the case of the letters changes; not renaming')
    elseif (vim.uv.fs_lstat(old) or {}).type ~= 'file' then
      return cb(('%s is a symbolic link or not on disk; not renaming'):format(short(old)))
    elseif vim.uv.fs_lstat(new) or vim.fn.bufloaded(new) == 1 then
      return cb(('%s already exists'):format(short(new)))
    elseif outdated(old) then -- the rename saves the buffer
      return cb(
        ('%s may have been changed on disk by another program: keep your text with :w!, or read the file again with :e!, then try again'):format(
          short(old)
        )
      )
    end

    local res = move.edits(idx, { [old] = new })
    if #res.captured > 0 then
      return cb(
        ('"%s" is already imported, as something else, in %s'):format(
          new_name,
          short(res.captured[1])
        )
      )
    elseif
      not vim.iter(res.edits[index.path(bufnr)] or {}):any(function(e)
        return e.row == target.row and e.col <= target.col and e.end_col >= target.end_col
      end)
    then -- another module would be found first, say
      return cb(('This import cannot follow to "%s"; not renaming'):format(new_name))
    end
    res.unread = unread_of(idx, analysis.lang)
    cb(nil, res, old, new)
  end, true)
end

--- Where types are declared.
---@param idx tsl.Index
---@param types table<tsl.Type, true>
---@param file string listed first
---@return tsl.Location[]
local function declared(idx, types, file)
  local out = {}
  for type in pairs(types) do
    local defs, decls = split_defs(vim.tbl_filter(function(loc) -- not its constructor
      return not (loc.vis == 'member' and (is_function(loc.kind) or loc.kind == 'field'))
    end, (defs_at(idx, { { file = type.file, name = type.name, loose = true } })))) -- (or a class in a class)
    defs = #defs > 0 and defs or decls
    if #defs == 0 and type.at then
      defs = {
        {
          file = type.file,
          row = type.at[1],
          col = type.at[2],
          end_col = type.at[3],
          name = type.name,
          kind = 'class',
          vis = 'file',
          def = true,
        },
      }
    end
    vim.list_extend(out, defs)
  end
  return sorted(out, file)
end

--- The `impl` blocks of traits (Rust).
---@param idx tsl.Index
---@param traits table<tsl.Type, true>
---@param file string listed first
---@return tsl.Location[]
local function impls_of(idx, traits, file)
  local out, _, resolve = {}, types_of(idx)
  for path, entry in pairs(idx.files) do
    for name, bases in pairs(entry.bases) do
      for _, impl in ipairs(bases.impls or {}) do
        local row, col = impl.scope[1], impl.scope[2]
        out[#out + 1] = vim.iter(resolve(path, impl.trait)):any(function(trait)
          return traits[trait]
        end) and {
          file = path,
          row = row,
          col = col,
          end_col = col + #'impl',
          name = name,
          kind = 'class',
          vis = 'file',
          def = true,
        } or nil
      end
    end
  end
  return sorted(out, file)
end

--- The types the name under `pos` stands for.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(types: table<tsl.Type, true>, idx?: tsl.Index)
local function types_at(bufnr, pos, cb)
  M.definition(bufnr, pos, function(defs)
    local analysis = locals.get(bufnr)
    if not analysis then
      return cb({})
    end
    with_index(bufnr, analysis, function(idx)
      local find, resolve = types_of(idx)
      local occ, out = origin(bufnr, pos), {}
      for _, def in ipairs(defs) do
        local type = def.kind ~= 'field' and def.kind ~= 'parameter' and find(def.file, def.name)
        out[type or 0] = type and true or nil
      end
      if #defs == 0 then -- `String` in `impl Trait for String`
        local type = occ and find(index.path(bufnr), occ.sym.name)
        out[type or 0] = type and true or nil
      end
      if next(out, next(out)) and occ and occ.sym.vis ~= 'member' then
        -- C++ has a definition in every file with a class of that name: the one this file sees
        local seen = {}
        for _, type in ipairs(resolve(index.path(bufnr), occ.sym.name)) do
          seen[type] = out[type]
        end
        out = next(seen) and seen or out
      end
      cb(out, idx)
    end)
  end, true)
end

--- The types under `pos`, or with `field` those they are directly linked to.
---@param bufnr integer
---@param pos integer[]
---@param field? 'supers'|'subs'
---@param cb fun(locs: tsl.Location[])
local function hierarchy(bufnr, pos, field, cb)
  types_at(bufnr, pos, function(types, idx)
    local out = field and {} or types
    for type in pairs(field and types or {}) do
      out = vim.tbl_extend('force', out, type[field])
    end
    cb(idx and declared(idx, out, index.path(bufnr)) or {})
  end)
end

--- The class, interface, trait or the like the name under `pos` stands for.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.types(bufnr, pos, cb)
  hierarchy(bufnr, pos, nil, cb)
end

--- The types of the project that the one under `pos` is directly based on.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.supertypes(bufnr, pos, cb)
  hierarchy(bufnr, pos, 'supers', cb)
end

--- The types that are directly based on the one under `pos`.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.subtypes(bufnr, pos, cb)
  hierarchy(bufnr, pos, 'subs', cb)
end

--- How many parameters and results a method of Go has, as `2 1`, when `text` starts with the list of its
--- parameters.
---@param text string
---@return string?
local function arity(text)
  local function size(list)
    list = list:sub(2, -2):gsub('%b()', ''):gsub('%b{}', ''):gsub('%b[]', ''):gsub(',%s*$', '')
    return list:find('%S') and select(2, list:gsub(',', '')) + 1 or 0
  end
  local params, rest = text:gsub('/%*.-%*/', ''):gsub('//[^\n]*', ''):match('^%s*(%b())[ \t]*(.*)')
  if params then
    local results = rest:match('^%b()')
    return size(params) .. ' ' .. (results and size(results) or rest:find('^[^%s{;}]') and 1 or 0)
  end
end

--- Add the methods of the interface at `place`, and of those it embeds, to `out`.
---@param idx tsl.Index
---@param place tsl.Place
---@param out table<string, { home: string, count?: string }>
---@param seen table<string, true>
---@return boolean? whole false: it embeds something else than interfaces of the project; nil: it is no interface
local function interface_methods(idx, place, out, seen)
  local key = place.file .. '\0' .. place.name
  if seen[key] then
    return true
  end
  seen[key] = true
  local text = table.concat(M.read_lines(place.file, nil, 0, 1e7), '\n')
  local root = vim.treesitter.get_string_parser(text, idx.files[place.file].lang):parse()[1]:root()
  local methods, embeds = pack_of(idx, place.file).interface(root, place.name, text)
  if not methods then
    return nil
  end
  for name, params in pairs(methods) do
    out[name] = { home = home(idx, place.file), count = arity(params) }
  end
  for _, base in ipairs(embeds) do
    local places = type_places(idx, place.file, base, {}) -- (one twice when a field there has its name)
    if
      #places == 0
      or not vim.iter(places):all(function(at)
        return interface_methods(idx, at, out, seen)
      end)
    then
      return false
    end
  end
  return true
end

---@class tsl.Holder a type and the definitions of one of its methods, none when that does not fit
---@field file string
---@field name string
---@field abstract? boolean it is an interface
---@field [integer] tsl.Location

--- The types of Go that have the method `name`, their own or that of a type they embed.
---@param idx tsl.Index
---@param name string
---@param want { home: string, count?: string }
---@return table<string, tsl.Holder>
local function holders(idx, name, want)
  local links, id =
    idx.links, table.concat({ name, want.count or '', is_exported(name) and '' or want.home }, '\0')
  links.holders = links.holders or {}
  if links.holders[id] then
    return links.holders[id]
  end
  local out, list = {}, {}
  links.holders[id] = out
  local function add(file, owner)
    local key = home(idx, file) .. '\0' .. owner
    if not out[key] then
      out[key] = { file = file, name = owner }
      list[#list + 1] = out[key]
      return out[key], true
    end
    return out[key], false
  end
  for path, syms in index.each(idx, name, true) do
    local visible = pack_of(idx, path).interface
      and (is_exported(name) or home(idx, path) == want.home)
    local lines = visible and M.read_lines(path, nil, 0, 1e7)
    for _, def in ipairs(lines and collect({}, path, nil, syms, is_def) or {}) do
      if def.vis == 'member' and def.recv then
        local type = add(path, def.recv) -- (a field hides the method of an embedded type)
        type.abstract = type.abstract or def.decl
        local head = vim.list_slice(lines, def.row + 1, (def.range and def.range[2] or def.row) + 1)
        local count = arity(table.concat(head, '\n'):sub(def.end_col + 1))
        if is_function(def.kind) and (not count or not want.count or count == want.count) then
          type[#type + 1] = def
        end
      end
    end
  end
  for _, type in ipairs(list) do -- (it grows meanwhile)
    for path, syms in index.each(idx, #type > 0 and type.name or '') do
      for _, ref in
        ipairs(collect({}, path, nil, syms, function(occ)
          return occ.embed ~= nil
        end))
      do
        local as = ref.vis ~= 'member' and ref.name or ref.recv and ref.recv .. '.' .. ref.name -- (none in `a /* b */ .C`)
        if
          as
          and vim.iter(type_places(idx, path, as, {})):any(function(place)
            return home(idx, place.file) == home(idx, type.file)
          end)
        then
          local outer, new = add(path, ref.occ.embed)
          outer.abstract = outer.abstract or ref.decl
          vim.list_extend(outer, new and type or {})
        end
      end
    end
  end
  return out
end

--- What implements the interfaces at `places`, in a language whose types do not say so (Go): the types that
--- have methods of all their names, or with `method` those methods.
-- ponytail: names and numbers of parameters and results are compared, not their types, which nothing here knows.
---@param idx tsl.Index
---@param places tsl.Place[]
---@param method string?
---@param file string listed first
---@return tsl.Location[]? locs nil: there is no interface at `places`
local function implicit(idx, places, method, file)
  local types, methods, any = {}, {}, false
  for _, place in ipairs(places) do
    local wanted, common = {}, nil
    local whole = interface_methods(idx, place, wanted, {})
    any = any or whole ~= nil
    for name, want in pairs(whole and wanted or {}) do
      local has = holders(idx, name, want)
      common = common or vim.tbl_extend('force', {}, has)
      for key in pairs(common) do
        common[key] = has[key] and #has[key] > 0 and (name == method and has or common)[key] or nil
      end
    end
    for _, type in pairs(common or {}) do
      types[type] = not type.abstract or nil
      for _, def in ipairs(type) do
        methods[#methods + 1] = not def.decl and def or nil
      end
    end
  end
  return any and (method and sorted(methods, file) or declared(idx, types, file)) or nil
end

--- C++ methods without the prototypes of those that have a body too.
-- ponytail: overloads are told apart by the number of parameters; of two with as many, one without a
-- body goes missing.
---@param locs tsl.Location[]
---@return tsl.Location[]
local function without_prototypes(locs)
  local bodies = {}
  local function key(loc)
    local takes = require('nvim-treesitter-locals.signature').count_of(loc)
    return root_of(loc.group).key .. (takes and takes.total .. tostring(takes.variadic) or '')
  end
  for _, loc in ipairs(locs) do
    bodies[not loc.decl and key(loc) or 0] = true
  end
  return vim.tbl_filter(function(loc)
    return not (loc.decl and bodies[key(loc)])
  end, locs)
end

--- What implements the symbol under `pos`: the `impl` blocks of a trait, every subtype of another type, or
--- the methods of that name in the subtypes of the one a method belongs to. Without any, the symbol itself where it has a body.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.implementation(bufnr, pos, cb)
  linked(bufnr, pos, function(occ, analysis, locs, idx, links)
    local file = index.path(bufnr)
    local rust = analysis and analysis.lang == 'rust'
    local function reply(found, all)
      if #found > 0 then
        return cb(found)
      end
      M.definition(bufnr, pos, function(defs)
        local out = {}
        for _, loc in ipairs(defs) do
          if loc.occ and not loc.occ.imp and not loc.decl then -- (a module has no `occ`)
            local bodies = all and all.files[loc.file] and body_of(all, loc, file) or {}
            vim.list_extend(out, #bodies > 0 and bodies or { loc })
          end
        end
        cb(sorted(out, file))
      end, nil, true)
    end
    local function by_type()
      types_at(bufnr, pos, function(types, all)
        local out = {}
        for type in pairs(types) do
          reach(type, 'subs', out)
        end
        local impls = all and impls_of(all, types, file) or {}
        reply(#impls > 0 and impls or all and declared(all, out, file) or {}, all)
      end)
    end
    local function is_method(loc) -- Rust: or a type or constant
      return real_def(loc)
        and loc.vis == 'member'
        and (rust or is_function(loc.kind))
        and loc.recv ~= nil
    end
    local methods = vim.tbl_filter(is_method, locs or {})
    if idx and pack_of(idx, file).interface then
      local places = {}
      for _, loc in ipairs(vim.tbl_filter(real_def, locs or {})) do
        if loc.vis == 'member' and not (loc.decl and is_method(loc)) then
          places = {} -- a field, or `x.name()` that may mean the method of any type
          break
        end
        places[#places + 1] =
          { file = loc.file, name = loc.vis == 'member' and loc.recv or loc.name }
      end
      local found = implicit(idx, places, #methods > 0 and occ.sym.name or nil, file)
      if found then
        return cb(found)
      end
    end
    if not occ or not idx or not links or #methods == 0 then
      return by_type()
    end

    local _, resolve = types_of(idx)
    local targets, out = {}, {}
    for _, loc in ipairs(methods) do
      for _, type in ipairs(resolve(loc.file, loc.recv)) do
        targets[type] = true
      end
    end
    for _, group in pairs(links.groups) do
      for _, loc in ipairs(group.member and not group.private and group.defs or {}) do
        local supers = {}
        if is_method(loc) and rust then
          -- the traits of a type may have methods of one name: only the `impl` around it tells
          supers = traits_around(idx, resolve, loc)
        elseif is_method(loc) then
          for _, type in ipairs(resolve(loc.file, loc.recv)) do
            reach(type, 'supers', supers)
          end
        end
        out[#out + 1] = meet(supers, targets) and loc or nil
      end
    end
    if rust and #out == 0 then -- a trait in an inline module is a member of that
      return by_type()
    end
    reply(sorted(links.pack.merge_exports and without_prototypes(out) or out, file))
  end, true)
end

---@class tsl.Call
---@field item tsl.Location the calling function (incoming) or the called one (outgoing)
---@field ranges tsl.Location[] where the calls are

--- Innermost function whose declaration covers `loc`, or a stand-in for the file itself.
---@param funcs tsl.Location[]
---@param loc tsl.Location
---@return tsl.Location
local function enclosing(funcs, loc)
  local best, behind
  for _, f in ipairs(funcs) do
    local inside = f.range and f.range[1] <= loc.row and loc.row <= f.range[2]
    if inside and f.row == loc.row and f.col > loc.col then
      behind = (not behind or f.col < behind.col) and f or behind
    elseif
      inside
      and not (f.row == loc.row and f.col == loc.col)
      and (not best or f.range[1] >= best.range[1])
    then
      best = f
    end
  end
  -- in front of the name (`Foo make()`, `A::A()`), or of a function handed over: `wrap(function f() {})`
  -- ponytail: ranges are whole rows, so the second `Foo` in `Foo a() {} Foo b() {}` counts for `a`
  best = best or behind
  best = best
    or {
      name = vim.fs.basename(loc.file),
      kind = 'file',
      row = 0,
      col = 0,
      end_col = 0,
      range = { 0, 0 },
    }
  return vim.tbl_extend('force', best, { file = loc.file, bufnr = loc.bufnr })
end

--- Functions that use the symbol under `pos`, or make an object of that class, each with the places they do.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(calls: tsl.Call[])
function M.incoming_calls(bufnr, pos, cb)
  linked(bufnr, pos, function(_, analysis, locs, idx, links)
    local calls, by_key, funcs, texts = {}, {}, {}, {}
    local kinds = {}
    for _, loc in ipairs(locs or {}) do
      kinds[real_def(loc) and loc.kind or ''] = true
    end
    -- (`type A = ..; function A() {}`, `struct stat` and `stat()`: any use may be a call)
    local class = (kinds.class or kinds.type) and not (kinds['function'] or kinds.method)
    for _, loc in ipairs((with_aliases(locs or {}, idx, links, true))) do
      if not loc.def and not loc.occ.imp and not loc.occ.range then
        local entry = idx and idx.files[loc.file]
        funcs[loc.file] = funcs[loc.file]
          or entry and index.funcs_of(entry)
          or index.funcs(analysis)
        local from = enclosing(funcs[loc.file], loc)
        local key = from.file .. ':' .. from.row .. ':' .. from.col
        texts[loc.file] = texts[loc.file]
          or class and M.read_lines(loc.file, loc.bufnr, 0, 1e7)
          or {}
        local lang = (entry or analysis).lang
        local called = not class
          or not (CREATES[lang] or CREATES[langs.group(lang)])
          or creates(loc, texts[loc.file][loc.row + 1] or '', lang, from)
        if called and not by_key[key] then
          by_key[key] = { item = from, ranges = {} }
          calls[#calls + 1] = by_key[key]
        end
        table.insert(called and by_key[key].ranges or {}, loc)
      end
    end
    cb(calls)
  end)
end

--- The classes the one defined at `loc` is based on.
---@param bufnr integer buffer that selects the workspace
---@param loc tsl.Location
---@param cb fun(locs: tsl.Location[])
---@param analysis tsl.Analysis that of the buffer
function M.bases(bufnr, loc, cb, analysis)
  with_index(bufnr, analysis, function(idx)
    local out, entry = {}, idx.files[loc.file]
    for _, base in ipairs(entry and entry.bases[loc.name] or {}) do
      for _, def in ipairs((defs_at(idx, (entity(idx, loc.file, base))))) do
        out[#out + 1] = source_of(idx, def)
      end
    end
    cb(out)
  end)
end

--- The functions the symbol under `pos` stands for: the constructor that starts there, else its definitions, or
--- the class an object is made of there.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(locs: tsl.Location[])
function M.functions(bufnr, pos, cb)
  local occ, analysis = origin(bufnr, pos)
  if occ and occ.range and not occ.def then
    local loc = assert(M.prepare_rename(bufnr, pos))
    loc.kind = 'method'
    return cb({ loc })
  end
  local new = false
  if occ and analysis and not occ.def then
    local at = { file = '', row = occ.row, col = occ.col, end_col = occ.end_col }
    new = creates(
      at,
      M.read_lines('', bufnr, occ.row, occ.row)[1] or '',
      analysis.lang,
      enclosing(index.funcs(analysis), at)
    )
  end
  M.definition(bufnr, pos, function(locs)
    cb(vim.tbl_filter(function(loc)
      return is_function(loc.kind) or new and is_class(loc.kind)
    end, locs))
  end, true, true)
end

--- Functions used inside the function under `pos`, each with the places it is used.
---@param bufnr integer
---@param pos integer[]
---@param cb fun(calls: tsl.Call[])
function M.outgoing_calls(bufnr, pos, cb)
  M.functions(bufnr, pos, function(defs)
    local fn = vim.iter(defs):find(function(loc)
      return loc.range ~= nil and is_function(loc.kind)
    end)
    if not fn then
      return cb({})
    end
    -- the body has to be analysed in full, so the defining file is loaded
    local buf = fn.bufnr or vim.fn.bufadd(fn.file)
    vim.fn.bufload(buf)
    local analysis = locals.get(buf)
    if not analysis then
      return cb({})
    end

    -- uses that are reached the same way have the same target
    local by_way, order = {}, {}
    for _, occ in ipairs(analysis.occs) do
      local sym = occ.sym
      local inside = occ.row >= fn.range[1] and occ.row <= fn.range[2]
      if
        inside
        and not occ.def
        and not occ.imp
        and not occ.range
        and (
          is_function(sym.kind)
          or is_class(sym.kind)
          or sym.imports
          or sym.vis == 'extern'
          or sym.vis == 'member'
        )
      then
        local way = table.concat({
          sym.name,
          sym.vis,
          sym.ns or '',
          occ.at or '',
          occ.own or '',
          occ.recv or '',
          occ.deep and (analysis.lang == 'zig' and occ.row .. ':' .. occ.col or 'd') or '',
          table.concat(occ.via or {}, ','),
        }, '\0')
        by_way[sym] = by_way[sym] or {}
        if not by_way[sym][way] then
          by_way[sym][way] = {}
          order[#order + 1] = by_way[sym][way]
        end
        table.insert(
          by_way[sym][way],
          collect({}, fn.file, buf, { sym }, function(o)
            return o == occ
          end)[1]
        )
      end
    end

    local calls, by_target, pending = {}, {}, #order
    if pending == 0 then
      return cb(calls)
    end
    for _, uses in ipairs(order) do
      M.definition(buf, { uses[1].row, uses[1].col }, function(targets)
        local target = vim.iter(targets):find(function(loc)
          return is_function(loc.kind) and not loc.weak -- one of several is no answer
        end)
        if not target and targets[1] and is_class(targets[1].kind) and not targets[1].weak then
          uses = vim.tbl_filter(function(use)
            return creates(
              use,
              M.read_lines(use.file, buf, use.row, use.row)[1] or '',
              analysis.lang,
              fn
            )
          end, uses)
          target = uses[1] and targets[1]
        end
        if target then
          local key = target.file .. ':' .. target.row .. ':' .. target.col
          if not by_target[key] then
            by_target[key] = { item = target, ranges = {} }
            calls[#calls + 1] = by_target[key]
          end
          vim.list_extend(by_target[key].ranges, uses)
        end
        pending = pending - 1
        if pending == 0 then
          cb(calls)
        end
      end, true, true)
    end
  end)
end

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
