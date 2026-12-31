-- Where a name leads: from an import, a class or a module that a file mentions to the files of the project
-- that have it, through whatever exports it again on the way. Also what is defined there, and the types of
-- the project with what they are based on.

local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')
local spaces = require('nvim-treesitter-locals.spaces')
local locations = require('nvim-treesitter-locals.locations')

local module_name = index.module_name

local collect = locations.collect
local in_scope = locations.in_scope
local is_def = locations.is_def
local is_value = locations.is_value
local read_lines = locations.read_lines
local sorted = locations.sorted

---@class tsl.Place where a name leads: a thing called `name` in `file`, or without `name` the file
---@field file string
---@field name? string
---@field owner? string the class or table `name` is a member of
---@field mod? string last name of the import path that led to the file
---@field loose? true `file` has no such top-level name, only members of something called that
---@field range? integer[] {start_row, end_row}: only the members in there
---@field enum? boolean only what a value of this enum has, which are not the other values
---@field star? true without `name`: the module itself, not what it exports by default

---@param idx tsl.Index
---@param file string
local function pack_of(idx, file)
  return langs.get(idx.files[file].lang)
end

--- What top-level names of `file` are shared by: the file, or its directory.
local function home(idx, file)
  return pack_of(idx, file).dir_package and vim.fs.dirname(file) .. '/' or file
end

--- Whether the member `name` that `occ` defines may be meant by who imports that: a key `default` of any
--- object in a script is not its default export, but `exports.default = x` is.
---@param occ tsl.Occ
local function is_offered(idx, file, name, occ)
  return name ~= 'default' or occ.recv == 'exports' or langs.group(idx.files[file].lang) ~= 'ecma'
end

--- The symbol that defines `name` at the top level of (the home of) `file`, or as a member there.
---@return tsl.Symbol?, string? path
local function defined(idx, file, name)
  local paths = { [file] = index.at(idx, file, name) }
  if pack_of(idx, file).dir_package then
    local at = home(idx, file)
    for path in pairs(idx.names[name] or {}) do
      paths[path] = home(idx, path) == at and index.at(idx, path, name) or nil
    end
  end
  local member, member_path
  for path, syms in pairs(paths) do
    for _, sym in ipairs(syms) do
      if #sym.defs > 0 and sym.vis == 'export' and not sym.defs[1].imp then
        return sym, path
      elseif
        #sym.defs > 0
        and sym.vis == 'member'
        and vim.iter(sym.defs):any(function(def)
          return is_offered(idx, file, name, def)
        end)
      then
        member, member_path = sym, path
      end
    end
  end
  return member, member_path
end

--- Whether importing `file` as a whole gives its top-level `name`: `export default class A`.
local function is_whole(idx, file, name)
  local sym = (idx.files[file].exports or {})[name] and defined(idx, file, name)
  return sym and sym.vis == 'export' or false
end

--- Whether a place is a top-level name other files see.
---@param place tsl.Place
local function is_top(idx, place)
  local sym = place.name and not place.loose and defined(idx, place.file, place.name)
  return sym and sym.vis == 'export' or false
end

--- Whether `name` in `file` is a class, function or the like: its members are its own, while those of a
--- variable are the ones of its type.
local function is_type(idx, file, name)
  local sym = defined(idx, file, name)
  return sym ~= nil and sym.kind ~= 'var' and sym.kind ~= 'constant' and sym.kind ~= 'field'
end

--- Whether `name` is a namespace declared in `file`, and no class or interface as well (TypeScript).
local function is_namespace(idx, file, name)
  local sym = defined(idx, file, name)
  return sym ~= nil
    and vim.iter(sym.defs):all(function(def)
      return (def.kind or sym.kind) == 'namespace'
    end)
end

--- Whether members of something called `name` are defined in `file`.
local function owns(idx, file, name)
  local paths = idx.owners[name] or {}
  return paths[file]
    or pack_of(idx, file).dir_package and vim.iter(paths):any(function(path)
      return home(idx, path) == home(idx, file)
    end)
    or false
end

local locate

---@class tsl.Lookup an answer of `cached`, or one being worked out
---@field places tsl.Place[]
---@field external? boolean
---@field at? integer its number among the lookups under way, while it is one
---@field low number the outermost lookup under way that it rests on (a cycle); huge: none, it is final
---@field fresh? true done in the current round of its cycle

local function place_id(place)
  return table.concat({
    place.file,
    place.name or '',
    place.owner or '',
    place.mod or '',
    tostring(place.loose),
    tostring(place.star),
  }, '\0')
end

--- Memoize `fn(idx, a, b)` until a file of the index changes. Barrel files that export their own importers
--- again make cycles: the lookups of one are repeated, each going by what the others found so far, until
--- none finds more. Only then is a name known to be missing (`settled`), and what that means looked at.
---@return fun(idx: tsl.Index, a: string, b: string|integer): tsl.Place[], boolean? external
local function cached(kind, fn)
  return function(idx, a, b)
    local links = idx.links
    links.open, links.cycle, links.changes = links.open or {}, links.cycle or {}, links.changes or 0
    local open, cycle = links.open, links.cycle
    local key = kind .. '\0' .. a .. '\0' .. b
    local hit = links[key] ---@type tsl.Lookup?
    if not hit or not (hit.at or hit.fresh or hit.low == math.huge) then
      local at, first, settled = #open + 1, #cycle + 1, links.settled
      links.settled = settled and hit ~= nil
      hit = hit or { places = {} }
      links[key], open[at], hit.at = hit, hit, at
      for round = 1, 100 do -- ponytail: no cycle seen took more than 8, the end is there to never hang
        local changes = links.changes
        hit.low = math.huge
        -- a long chain of files needs more stack than one coroutine has
        local places, external = (at % 100 == 0 and coroutine.wrap(fn) or fn)(idx, a, b)
        local seen, unique = {}, {}
        for _, place in ipairs(places) do -- the ways round a cycle lead to the same places
          local id = place_id(place)
          unique[#unique + 1] = not seen[id] and place or nil
          seen[id] = true
        end
        if
          external ~= hit.external
          or #unique ~= #hit.places
          or not vim.iter(hit.places):all(function(place)
            return seen[place_id(place)]
          end)
        then
          links.changes = links.changes + 1
        end
        hit.places, hit.external = unique, external
        local again = round < 100
          and hit.low == at
          and not (links.settled and links.changes == changes)
        links.settled = links.settled or links.changes == changes
        if hit.low >= at then
          for i = #cycle, first, -1 do
            cycle[i].fresh, cycle[i].low = nil, again and at or math.huge
            cycle[i] = nil
          end
        end
        if not again then
          break
        end
      end
      links.settled, open[at], hit.at = settled, nil, nil
      if hit.low < at then
        hit.fresh, cycle[#cycle + 1] = true, hit
      else
        hit.low = math.huge
      end
    end
    local around = open[#open]
    if around then
      around.low = math.min(around.low, hit.at or hit.low)
    end
    return hit.places, hit.external
  end
end

--- Whether what the current lookup did not find may turn up yet, in the next round of its cycle.
local function undecided(idx)
  local links = idx.links
  return not links.settled and links.open[#links.open].low < math.huge
end

--- What `find` finds in C and C++, where headers include each other in circles: one walk through all that
--- `file` includes, instead of the rounds of `cached`. nil when a file on the way has the name from a
--- `using`, or only out-of-line members of it: that depends on what others found.
---@param all? boolean go on behind the files that have the name, whatever has members of it; `static` in a header
---  counts
---@return tsl.Place[]?
local function included(idx, file, name, all)
  local links = idx.links
  links.special = links.special or {}
  if links.special[name] and not all then
    return nil
  end
  local by_path, owners = idx.names[name] or {}, idx.owners[name] or {}
  local places, seen, stack = {}, {}, { file }
  while #stack > 0 do
    local at = table.remove(stack)
    if not seen[at] then
      seen[at] = true
      local has = at ~= file
        and by_path[at]
        and (
          defined(idx, at, name)
          or all
            and vim.iter(index.at(idx, at, name)):any(function(sym)
              return sym.vis == 'file'
            end)
        )
      if has then
        places[#places + 1] = { file = at, name = name }
      end
      if all or not has then
        local paths = spaces.includes(idx, at)
        if paths.using[name] or not all and at ~= file and owners[at] then
          links.special[name] = links.special[name] or not all
          return nil
        end
        for n = #paths, 1, -1 do
          stack[#stack + 1] = paths[n]
        end
      end
    end
  end
  return places
end

--- The files that the crate which `file` is a module of starts with (Rust): none for one of its tests or examples.
---@return table<string, true>
local function in_crate(idx, file)
  local out = {}
  for root in pairs((index.resolve(idx, file, 'crate'))) do
    out[root] = vim.startswith(file, vim.fs.dirname(root) .. '/') or nil
  end
  return out
end

--- Where the module `file` has the name `name` from: itself, or what it imports and exports again.
---@type fun(idx: tsl.Index, file: string, name: string): tsl.Place[]
local find

find = cached('find', function(idx, file, name)
  if defined(idx, file, name) then
    return { { file = file, name = name } }
  end
  local places = pack_of(idx, file).merge_exports and included(idx, file, name)
  if places then
    return #places == 0 and owns(idx, file, name) and { { file = file, name = name, loose = true } }
      or places
  end
  places = {}
  local direct, named = idx.files[file].lang == 'java', false -- its imports are for the file itself, never exported again
  for i, import in ipairs(idx.files[file].imports) do
    if import.name == name then
      vim.list_extend(places, (locate(idx, file, i)))
      named = direct -- `import java.util.List;` comes before `import p.*;`
    end
  end
  for _, import in ipairs(#places == 0 and not named and idx.files[file].imports or {}) do
    if not import.name then
      for path in pairs((index.resolve(idx, file, import.path))) do
        for _, place in
          ipairs(
            not direct and find(idx, path, name)
              or defined(idx, path, name) and { { file = path, name = name } }
              or {}
          )
        do
          -- the `local M` of another module is not this one
          places[#places + 1] = (not place.loose or pack_of(idx, file).merge_exports) and place
            or nil
        end
      end
    end
  end
  if #places == 0 and idx.files[file].lang == 'rust' then -- `#[macro_export]` puts a macro in the root of its crate
    local macros = idx.links.macros or {}
    idx.links.macros = macros
    if not macros[name] then -- (many files ask)
      macros[name] = {}
      for path, syms in index.each(idx, name) do
        macros[name][path] = vim.iter(syms):any(function(sym)
          return sym.ns == 'macro' and sym.vis == 'export'
        end) and in_crate(idx, path) or nil
      end
    end
    for path, roots in pairs(macros[name]) do
      places[#places + 1] = roots[file] and { file = path, name = name } or nil
    end
  end
  -- a table no other file sees (`local M` in Lua), or out-of-line members only
  return #places == 0
      and not undecided(idx)
      and owns(idx, file, name)
      and { { file = file, name = name, loose = true } }
    or places
end)

--- What import number `i` of `file` names. `external`: nothing of the project.
---@type fun(idx: tsl.Index, file: string, i: integer): tsl.Place[], boolean? external
locate = cached('locate', function(idx, file, i)
  local import = idx.files[file].imports[i]
  local want = import.item or not import.alias and import.name or nil
  want = want and want:match('[^.]*$')
  local mod = import.path:match('([%w_$-]+)[^%w_$-]*$')
  local files, rest = index.resolve_path(idx, file, import.path)
  local places = {}

  if want and want ~= mod then -- a module in the module: `from pkg import mod`, `use geo::{shape}`
    local inner, left =
      index.resolve_path(idx, file, import.path .. (import.path:find('::') and '::' or '/') .. want)
    if next(inner) and #left == 0 then
      if
        vim.iter(files):any(function(path)
          return #find(idx, path, want) > 0
        end)
      then -- a name of the module (a barrel file exports it again), or both (Rust): the use tells
        for path in pairs(inner) do
          places[#places + 1] = { file = path, mod = want, star = true }
        end
      elseif not undecided(idx) then
        files, rest, want, mod = inner, {}, nil, want
      end
    end
  end
  if not next(files) then
    -- `using ns::name`: the namespace is found by its name in what the file includes
    -- (`namespace n = ns;`: the namespace itself)
    for _, place in ipairs(mod and pack_of(idx, file).merge_exports and find(idx, file, mod) or {}) do
      places[#places + 1] = { file = place.file, name = want or mod, owner = want and mod }
    end
    return places, #places == 0
  end
  for path in pairs(files) do
    if #rest > 0 then
      local last = rest[#rest]
      if want and want ~= last then
        places[#places + 1] = { file = path, name = want, owner = last }
      elseif #rest > 1 then
        places[#places + 1] = { file = path, name = last, owner = rest[#rest - 1] }
      else
        for _, place in ipairs((find(idx, path, last))) do
          -- `Limits.MAX`: more likely a member of the type the file is named after
          places[#places + 1] = {
            file = place.file,
            name = last,
            owner = place.owner or place.file == path and module_name(path) or nil,
          }
        end
      end
    elseif want and want ~= mod then
      local found = find(idx, path, want)
      -- a name the module does not have is one for the module itself (`local m = require('mod')`)
      vim.list_extend(
        places,
        (#found > 0 or undecided(idx)) and found or { { file = path, mod = mod } }
      )
    else
      -- the module and what is imported from it have the same name: `from approx import approx`, or
      -- `local cache = require('cache')`. When the path ends in the name it is the module (`mod x;`),
      -- ponytail: but for a file named after the type in it (Java), told by the capital letter.
      local named = want and (not import.tail or want:find('^%u')) and find(idx, path, want) or {}
      if
        not (import.item and #named > 0)
        and not vim.iter(named):any(function(place)
          return is_top(idx, place) -- `import { logger } from './logger'`
        end)
      then
        places[#places + 1] = { file = path, mod = mod, star = import.star }
      end
      vim.list_extend(places, named)
      -- a default import, or `* as`: `export { default } from './Card'` leads on
      for n, other in
        ipairs(
          import.alias
              and not import.star
              and langs.group(idx.files[path].lang) == 'ecma'
              and idx.files[path].imports
            or {}
        )
      do
        -- `import Card from './Card'; export default Card`
        if (other.as or other.name) == 'default' or (idx.files[path].exports or {})[other.name] then
          vim.list_extend(places, (locate(idx, path, n)))
        end
      end
    end
  end
  return places
end)

--- Whether top-level names reach files that import nothing.
local function has_globals(pack)
  return pack.globals ~= false
end

--- The files that give every file of a language, whatever it imports, something called `name`.
---@type fun(idx: tsl.Index, lang: string, name: string): tsl.Place[]
local globals = cached('globals', function(idx, lang, name)
  local group, out = langs.group(lang), {}
  for path, syms in index.each(idx, name) do
    if
      langs.group(idx.files[path].lang) == group
      and vim.iter(syms):any(function(sym)
        return sym.vis == 'export' and #sym.defs > 0 and not sym.module
      end)
    then
      out[#out + 1] = { file = path, name = name }
    end
  end
  for path in pairs(#out == 0 and langs.get(lang).merge_exports and idx.owners[name] or {}) do
    if langs.group(idx.files[path].lang) == group then
      out[#out + 1] = { file = path, name = name }
    end
  end
  return out
end)

--- The modules that a global of Lua is set to: `_G.App = require('app')`.
-- ponytail: read from the text, when it is all on one line
---@type fun(idx: tsl.Index, name: string, _: string): tsl.Place[]
local required = cached('required', function(idx, name)
  local out = {}
  for _, place in ipairs((globals(idx, 'lua', name))) do
    for _, def in ipairs(defined(idx, place.file, name).defs) do
      local line = read_lines(place.file, nil, def.row, def.row)[1] or ''
      local path =
        line:sub(def.end_col + 1):match('^%s*=%s*require%s*%(?%s*["\']([^"\']+)["\']%s*%)?%s*$')
      for module in pairs(path and index.resolve(idx, place.file, path) or {}) do
        out[#out + 1] = { file = module }
      end
    end
  end
  return out
end)

--- Java: whether the types of `path` have to be imported in `file`, and are not: it is in the folder of another package.
local function unseen(idx, file, path)
  local own = idx.files[path].imports[1] -- `package p;`
  return own ~= nil
    and not own.name
    and vim.endswith(vim.fs.dirname(path), '/' .. own.path:gsub('%.', '/'))
    and not vim.iter(idx.files[file].imports):any(function(import)
      return not import.name and import.path == own.path -- (in another source folder)
    end)
end

--- What a class, table or module called `name` is in `file`, as seen from its top level.
---@type fun(idx: tsl.Index, file: string, name: string): tsl.Place[], boolean? external
local entity

entity = cached('entity', function(idx, file, name)
  local first, rest = name:match('^([^.]+)%.(.+)$')
  if first and not owns(idx, file, name) then -- `mod.Base`
    local path = name:match('^(.+)%.'):gsub('%.', '::') -- `crate::mod::Base`: listed as an import of `crate::mod`
    first = vim.iter(idx.files[file].imports):any(function(import)
      return import.name == path
    end) and path or first
    local places, external = entity(idx, file, first)
    local out = {}
    local inner = first ~= path and not pack_of(idx, file).merge_exports and path:match('[^:]*$')
    for _, place in ipairs(places) do
      for _, at in ipairs(inner and find(idx, place.file, inner) or { place }) do -- not the `Base` of `pkg`
        vim.list_extend(out, (find(idx, at.file, rest:match('[^.]*$'))))
      end
    end
    if #places == 0 and not external and idx.files[file].lang == 'java' then -- `pkg.Base`, without an import
      local last = rest:match('[^.]*$')
      for path in pairs((index.resolve_path(idx, file, name))) do
        out[#out + 1] = defined(idx, path, last) and { file = path, name = last } or nil -- not what it imports
      end
    end
    return out, external
  end
  local places, external = find(idx, file, name), nil
  if #places > 0 then
    return places
  end
  for i, import in ipairs(idx.files[file].imports) do
    if import.name == name then
      external = select(2, locate(idx, file, i)) or external
    end
  end
  if not external and has_globals(pack_of(idx, file)) then
    places = globals(idx, idx.files[file].lang, name)
    if idx.files[file].lang == 'java' and #places > 0 then
      places = vim
        .iter(places)
        :filter(function(place)
          return not unseen(idx, file, place.file)
        end)
        :totable()
      external = #places == 0 or nil -- `List` is that of `import java.util.*;`
    end
    return places, external
  end
  return {}, external
end)

--- Where else the owner of `group` is declared.
---@param self { idx: tsl.Index, pack: tsl.Pack }
---@param group { file: string, owner: string }
---@return tsl.Place[]
local function owner_places(self, group)
  local places = vim.list_extend({}, (entity(self.idx, group.file, group.owner)))
  if self.pack.merge_exports then -- reopened namespaces, the class of out-of-line methods
    for _, path in ipairs(spaces.includes(self.idx, group.file)) do
      vim.list_extend(places, (find(self.idx, path, group.owner)))
    end
  end
  return places
end

--- The imports that the key `name` stands for in what `place` is: that of `users` in `export const api = { users }`.
---@param place tsl.Place
---@return integer[]
local function passed_in(idx, place, name)
  local owners = place.name and { [place.name] = true } or idx.files[place.file].exports or {}
  local sym = defined(idx, place.file, name)
  local key = sym and sym.vis == 'member' and #sym.defs == 1 and sym.defs[1]
  local inside = key
    and key.short
    and vim.iter(owners):any(function(owner)
      local of = defined(idx, place.file, owner)
      local range = of and #of.defs == 1 and of.defs[1].range
      return range and range[1] <= key.row and key.row <= range[2]
    end)
  for _, other in ipairs(inside and index.at(idx, place.file, name) or {}) do
    if
      other.imports
      and vim.iter(other.refs):any(function(ref)
        return ref.row == key.row and ref.col == key.col
      end)
    then
      return other.imports
    end
  end
  return {}
end

local ordered = setmetatable({}, { __mode = 'k' }) ---@type table<tsl.Symbol[], tsl.Occ[]> see `named_before`

--- The use of the name in front of `occ`, `net` for `Timer` in `root.net.Timer`: the last one before it, which may
--- stand in a line above.
---@return tsl.Occ?
local function named_before(idx, file, occ)
  local syms = index.at(idx, file, occ.recv)
  local occs = syms and ordered[syms]
  if syms and not occs then
    occs = {}
    for _, sym in ipairs(syms) do
      vim.list_extend(vim.list_extend(occs, sym.defs), sym.refs)
    end
    table.sort(occs, function(a, b)
      return a.row < b.row or a.row == b.row and a.col < b.col
    end)
    ordered[syms] = occs
  end
  return occs
    and occs[
      vim.list.bisect(occs, occ, {
        key = function(o)
          return o.row * 2 ^ 21 + o.col -- (no file of the index is larger than 2 ^ 20 bytes)
        end,
      }) - 1
    ]
end

local passed_on

--- Zig: the files whose top level what stands before `occ` is: net.zig for `Timer` in `root.net.Timer`, after
--- `pub const net = @import("net.zig");` in the file `root`.
---@param idx tsl.Index
---@param file string
---@param occ tsl.Occ
---@return string[]
---@return boolean external whether it is something outside of the project: `root.std`
local function files_before(idx, file, occ)
  local files, external = {}, false
  if idx.files[file].lang ~= 'zig' or occ.at ~= 'imp' then
    return files, false
  end
  local function add(from, i)
    local places, ext = locate(idx, from, i)
    external = external or ext == true
    for _, place in ipairs(places) do
      files[#files + 1] = not place.name and place.file or nil
    end
  end
  if occ.deep then -- `root.net.Timer`
    local before = named_before(idx, file, occ)
    local imports = {}
    if before then
      imports, external = passed_on(idx, file, before, occ.recv)
    end
    for _, from in ipairs(imports) do
      add(from.file, from.occ.imp)
    end
  else
    for _, i in ipairs(occ.via or {}) do
      local import = idx.files[file].imports[i]
      if occ.imp == i and import.item == occ.sym.name then -- `const T = @import("root.zig").Timer;`
        vim.list_extend(files, vim.tbl_keys((index.resolve(idx, file, import.path))))
      else
        add(file, i)
      end
    end
  end
  return vim.fn.uniq(vim.fn.sort(files)), external
end

--- Zig: the import that `occ` names in another file, `pub const Timer = @import("Timer.zig");` for
--- `root.Timer`. An import defines nothing, so no reference is linked to one.
---@param idx tsl.Index
---@param file string
---@param occ tsl.Occ
---@param name string that of `occ`
---@return tsl.Location[]
---@return boolean external see `files_before`
function passed_on(idx, file, occ, name)
  local out = {}
  local files, external = files_before(idx, file, occ)
  for _, path in ipairs(files) do
    collect(out, path, nil, index.at(idx, path, name) or {}, function(o)
      return o.def and o.imp ~= nil
    end)
  end
  return out, external
end

--- The definitions at `places`.
---@param idx tsl.Index
---@param places tsl.Place[]
---@param ns? string see tsl.Occ
---@return tsl.Location[] defs, string[] modules files that `places` name as a whole
local function defs_at(idx, places, ns)
  local out, modules, named = {}, {}, {}
  for _, place in ipairs(places) do
    for name in pairs(not place.name and not place.star and idx.files[place.file].exports or {}) do
      if is_whole(idx, place.file, name) then
        named[#named + 1] = { file = place.file, name = name }
      end
    end
  end
  for _, place in ipairs(vim.list_extend(named, places)) do
    if place.name then
      local at = home(idx, place.file)
      local pack, sym =
        pack_of(idx, place.file),
        not place.owner and not place.loose and defined(idx, place.file, place.name)
      -- the fields of its name are others; but `M.f` is what a Lua module exports, not a global `f`
      local top = sym
        and sym.vis == 'export'
        and not pack.merge_exports
        and idx.files[place.file].lang ~= 'lua'
      for path, syms in index.each(idx, place.name) do
        if home(idx, path) == at then
          collect(
            out,
            path,
            nil,
            vim.tbl_filter(function(sym)
              return (sym.vis == 'export' or sym.vis == 'member' and not top)
                and not (ns and is_value(sym.kind, sym.ns))
            end, syms),
            function(occ)
              return occ.def
                and (
                  place.owner and occ.recv == place.owner
                  or not place.owner and is_offered(idx, path, place.name, occ)
                )
            end
          )
        end
      end
    else
      modules[#modules + 1] = place.file
    end
  end
  return out, modules
end

--- Row of the `export default` in a script.
-- ponytail: read from the text, a line of a comment or string may look the same
---@param idx tsl.Index
---@param file string
---@return integer?
local function default_row(idx, file)
  for i, line in
    ipairs(langs.group(idx.files[file].lang) == 'ecma' and read_lines(file, nil, 0, 1e7) or {})
  do
    if line:find('^export%s+default%f[^%w_$]') then
      return i - 1
    end
  end
end

--- Definitions an import leads to: of the name it brings in, or the start of the module.
---@param idx tsl.Index
---@param file string importing file
---@param i integer|string number of the import, or the path of a module
---@param module? boolean the module only, unless the path itself ends in a name of it
---@param ns? string see tsl.Occ
---@return tsl.Location[]
local function follow(idx, file, i, module, ns)
  local written = type(i) == 'string'
  local places = written and {} or locate(idx, file, i)
  local files, rest =
    index.resolve_path(idx, file, written and i or idx.files[file].imports[i].path)
  if module and #rest == 0 then
    places = vim.tbl_map(function(path)
      return { file = path, star = true }
    end, vim.tbl_keys(files))
  end
  local import = not module and not written and idx.files[file].imports[i] or { star = true }
  local want = not import.star and (import.item or not import.alias and import.name or 'default')
  if want and want ~= 'default' and langs.group(idx.files[file].lang) == 'ecma' then
    places = vim.tbl_map(
      function(place) -- a name the module does not have is not its default export either
        return (place.name or place.mod == want or not files[place.file]) and place
          or { file = place.file, star = true }
      end,
      places
    )
  end
  local out, modules = defs_at(idx, places, ns)
  if #out == 0 and want and idx.files[file].lang == 'rust' then -- `pub use other_crate::Name;` there
    for _, path in ipairs(modules) do
      collect(
        out,
        path,
        nil,
        module_name(path) ~= want and index.at(idx, path, want) or {},
        function(o)
          return o.imp ~= nil
        end
      )
    end
  end
  local rows = {}
  if #out == 0 and want == 'default' then
    out = defs_at(
      idx,
      vim.tbl_map(function(path) -- `export { a as default }`
        return { file = path, name = 'default' }
      end, modules),
      ns
    )
    local passing = {} -- rows of `export default M` for an imported `M`, whose module is there as well
    for _, path in ipairs(modules) do
      local entry = idx.files[path]
      local passes = vim.iter(entry.imports):any(function(other)
        return (entry.exports or {})[other.name or ''] == true
      end)
      local to = passes and passing or rows
      to[path] = default_row(idx, path)
    end
    rows = next(rows) and rows or passing
    modules = next(rows) and vim.tbl_keys(rows) or modules
  end
  if #out == 0 and #modules > 0 then
    table.sort(modules)
    if pack_of(idx, file).dir_package then
      modules = { modules[1] }
    end
    for _, path in ipairs(modules) do
      out[#out + 1] = {
        file = path,
        row = rows[path] or 0,
        col = 0,
        end_col = 0,
        name = module_name(path),
        kind = 'file',
        vis = 'export',
        def = true,
      }
    end
  end
  return sorted(out, file)
end

--- What a definition stands for: `export { a as b }`, with or without `from './m'`, defines `b`, for what `a` is, as
--- does `exports.b = a`. A getter that returns a module stands for what that exports.
---@param idx tsl.Index
---@param loc tsl.Location
---@return tsl.Location
---@return tsl.Location[] way all it leads through, `loc` first
---@return tsl.Location[] all with the other overloads, when it is a function without a body
local function source_of(idx, loc)
  local at, seen, way, all = nil, {}, {}, { loc }
  --- Go on to the first with a body.
  local function step(locs)
    local whole = vim.tbl_filter(function(found)
      return not found.decl
    end, locs)
    all = #whole > 0 and { whole[1] } or #locs > 0 and locs or all
    return all[1]
  end
  while loc ~= at and not seen[loc.file .. '\0' .. loc.name] do
    at, way[#way + 1] = loc, loc
    seen[at.file .. '\0' .. at.name] = true
    local exported, own = at.sym and at.sym.ns == 'module', true
    for i, other in ipairs(exported and idx.files[at.file].imports or {}) do
      own = own and other.as ~= at.name
      loc = other.as == at.name and step(follow(idx, at.file, i)) or loc
    end
    -- `get b() { return require('./b'); }`
    local getter = at.kind == 'method'
      and at.range
      and langs.group(idx.files[at.file].lang) == 'ecma'
      and table.concat(
        read_lines(at.file, at.bufnr, at.row, math.min(at.row + 2, at.range[2])),
        '\n'
      )
    if
      getter
      and getter:sub(1, at.col):find('%f[%w]get%s+$')
      and getter:sub(at.end_col + 1):find('^%(%)%s*{%s*return%s+require(%b());?%s*}')
    then
      for i, import in ipairs(idx.files[at.file].imports) do
        local row, col = unpack(import.path_pos or { -1 })
        if row > at.row or row == at.row and col > at.col then -- the first one behind the name
          loc = step(follow(idx, at.file, i)) or loc
          break
        end
      end
    end
    -- ponytail: read from the text, when both names are on one line
    local line = exported and own and read_lines(at.file, at.bufnr, at.row, at.row)[1] or ''
    local name, after =
      line:sub(1, at.col):match('([%w_$\128-\255]+)%s+as%s+$'), line:sub(at.end_col + 1)
    -- `module.exports = { b: a }`, `exports.b = a`
    name = name
      or after:match('^%s*:%s*([%w_$\128-\255]+)')
      or after:match('^[%w_$.%s=\128-\255]*=%s*([%w_$\128-\255]+)')
    for _, sym in ipairs(name and index.at(idx, at.file, name) or {}) do
      if sym.ns ~= 'module' and sym.vis ~= 'member' and sym.defs[1] then
        local i = sym.defs[1].imp
        loc = step(i and follow(idx, at.file, i) or collect({}, at.file, at.bufnr, { sym }, is_def))
      end
    end
  end
  return loc, way, all
end

-- Type hierarchy ---------------------------------------------------------------------------------

---@class tsl.Type a class, interface, trait or the like
---@field file string
---@field name string
---@field at? integer[] see tsl.Bases
---@field supers table<tsl.Type, true> what it is directly based on
---@field subs table<tsl.Type, true>
---@field known? true a declaration of it was read
---@field outer? table<string, true> the methods of what it is based on outside of the project, as far as known
---@field open? true it may be based on more than `supers`: something outside of the project, or unclear

--- Where the type that `name` means in `file` is.
---@param idx tsl.Index
---@param file string
---@param name string
---@param bases table<string, tsl.Bases> of `file`
---@return tsl.Place[]
local function type_places(idx, file, name, bases)
  local own = bases[name]
  if own and not own.impls then -- declared here, other files may not see it
    return { { file = file, name = name } }
  end
  local out, defs = {}, defs_at(idx, (entity(idx, file, name)))
  if
    pack_of(idx, file).merge_exports
    and vim.iter(defs):all(function(def)
      return def.decl
    end)
  then -- `class Base;` here, the class itself in an included file
    local places = owner_places(
      { idx = idx, pack = pack_of(idx, file) },
      { file = file, owner = name:match('[^.]*$') }
    )
    defs = vim.tbl_filter(function(def)
      return not def.decl
    end, (defs_at(idx, places)))
  end
  for _, def in ipairs(defs) do
    def = source_of(idx, def)
    out[#out + 1] = { file = def.file, name = def.name }
  end
  return #out == 0 and own and { { file = file, name = name } } or out -- (`impl Trait for String`)
end

--- Where the type `name` of `file` and everything it is based on are, however far, nearest first.
---@param idx tsl.Index
---@param file string
---@param name string
---@param bases table<string, tsl.Bases> of `file` as it is now
---@return tsl.Place[]
---@return boolean open whether some base is outside of the project
local function lineage(idx, file, name, bases)
  local out, seen, open = { { file = file, name = name } }, { [file .. '\0' .. name] = true }, false
  local function add(from, type)
    local places = type_places(idx, from, type, from == file and bases or idx.files[from].bases)
    open = open or #places == 0 and not (pack_of(idx, from).empty_bases or {})[type:match('[^.]*$')]
    for _, place in ipairs(places) do
      local key = place.file .. '\0' .. place.name
      out[#out + 1] = not seen[key] and place or nil
      seen[key] = true
    end
  end
  add(file, name) -- a method outside of its class
  local i = 1
  while out[i] do
    local from = out[i].file
    for _, base in ipairs((from == file and bases or idx.files[from].bases)[out[i].name] or {}) do
      add(from, base)
    end
    i = i + 1
  end
  return out, open
end

--- The types of the project by file and name, linked to each other.
-- ponytail: types of one name in one file are one (`A.In` and `B.In`), telling them apart takes
-- qualified owners all through the index.
---@param idx tsl.Index
---@return fun(file: string, name: string): tsl.Type? find
---@return fun(file: string, name: string): tsl.Type[] resolve what `name` means in `file`
local function types_of(idx)
  local hit = idx.links.types
  if hit then
    return hit[1], hit[2]
  end
  local types = {} ---@type table<string, tsl.Type>
  local function key_of(file, name)
    return file .. '\0' .. name:match('[^.]*$')
  end
  local function get(file, name)
    local key = key_of(file, name)
    types[key] = types[key] or { file = file, name = name:match('[^.]*$'), supers = {}, subs = {} }
    return types[key]
  end
  local function resolve(file, name)
    return vim.tbl_map(function(place)
      return get(place.file, place.name)
    end, type_places(idx, file, name, idx.files[file].bases))
  end
  for file, entry in pairs(idx.files) do
    for owner, names in pairs(entry.bases) do
      local subs = resolve(file, owner)
      for _, sub in ipairs(subs) do
        sub.at = sub.file == file and names.at or sub.at
        sub.open = sub.open or names.several or sub.known and not names.impls -- (`A.In` and `B.In`)
        sub.known = true
      end
      for _, base in ipairs(names) do
        local supers = resolve(file, base)
        local pack, last = pack_of(idx, file), base:match('[^.]*$')
        local outer = #supers == 0
          and ((pack.empty_bases or {})[last] and {} or (pack.known_bases or {})[last])
        for _, sub in ipairs(#supers ~= 1 and subs or {}) do
          sub.open = sub.open or not outer or nil
          sub.outer = vim.tbl_extend('force', sub.outer or {}, outer or {})
        end
        for _, super in ipairs(supers) do
          for _, sub in ipairs(subs) do
            if sub ~= super then
              sub.supers[super], super.subs[sub] = true, true
            end
          end
        end
      end
    end
  end
  for _, type in pairs(types) do
    type.open = type.open or not type.known -- (`type Al = Base`)
  end
  local function find(file, name)
    return types[key_of(file, name)]
  end
  idx.links.types = { find, resolve }
  return find, resolve
end

--- Add everything `field` leads to from `from`, however far, to `seen`.
---@param from tsl.Type
---@param field 'supers'|'subs'
---@param seen table<tsl.Type, true>
local function reach(from, field, seen)
  for type in pairs(from[field]) do
    if not seen[type] then
      seen[type] = true
      reach(type, field, seen)
    end
  end
  return seen
end

--- The traits whose `impl` a method stands in (Rust): those of one type may have methods of one name.
---@param idx tsl.Index
---@param resolve fun(file: string, name: string): tsl.Type[]
---@param loc tsl.Location
---@return table<tsl.Type, true>
local function traits_around(idx, resolve, loc)
  local own, out = idx.files[loc.file].bases[loc.recv], {}
  for _, impl in ipairs(own and own.impls or {}) do
    for _, trait in ipairs(in_scope(impl, loc.row, loc.col) and resolve(loc.file, impl.trait) or {}) do
      out[trait] = true
    end
  end
  return out
end

return {
  pack_of = pack_of,
  home = home,
  defined = defined,
  is_whole = is_whole,
  is_type = is_type,
  is_namespace = is_namespace,
  owns = owns,
  locate = locate,
  included = included,
  in_crate = in_crate,
  find = find,
  has_globals = has_globals,
  required = required,
  entity = entity,
  owner_places = owner_places,
  passed_in = passed_in,
  named_before = named_before,
  passed_on = passed_on,
  files_before = files_before,
  defs_at = defs_at,
  follow = follow,
  source_of = source_of,
  type_places = type_places,
  lineage = lineage,
  types_of = types_of,
  reach = reach,
  traits_around = traits_around,
}
