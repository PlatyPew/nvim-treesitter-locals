-- What an editor asks about the symbol under the cursor: its definition, references, a rename,
-- its documentation, and symbol outlines. Answers combine the buffer's symbol table with the
-- workspace index. Functions taking `cb` may answer later (the index builds in the background).

local api = vim.api
local locals = require('nvim-treesitter-locals.locals')
local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')
local spaces = require('nvim-treesitter-locals.spaces')

local M = {}

local MAX_FAST = 20 -- `highlights` looks at other files when no more than these define the name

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
---@field builtin? true `weak` only as something that comes with the language has a method of that name, see Links:builtin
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

local function is_class(kind)
  return kind == 'class' or kind == 'type'
end

local function is_def(occ)
  return occ.def == true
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
function M.cursor(bufnr)
  local win = vim.fn.bufwinid(bufnr)
  local cur = api.nvim_win_get_cursor(win ~= -1 and win or 0)
  return { cur[1] - 1, cur[2] }
end

local module_name = index.module_name

-- Linking ----------------------------------------------------------------------------------------
--
-- Same-named definitions form groups: the top-level definitions of a file (of a directory for Go, of
-- the workspace for C), and the members of one owner in a file (`M` in `function M.get`). Groups
-- that define one thing in several files (a method declared in a header) are joined. A reference is
--   bound   the code says which group it means: it is used where that is visible, or it, or the
--           name it is reached through, was imported from there
--   weak    reached through a value of unknown type: any group of members may be meant
--   doubt   the same, but with a hint that it is none of them
--   none    something else: an external library, a module, a name nothing in the project defines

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
  return table.concat(
    {
      place.file,
      place.name or '',
      place.owner or '',
      place.mod or '',
      tostring(place.loose),
      tostring(place.star),
    },
    '\0'
  )
end

--- Memoize `fn(idx, a, b)` until a file of the index changes. Barrel files that export their own importers
--- again make cycles: the lookups of one are repeated, each going by what the others found so far, until
--- none finds more. Only then is a name known to be missing (`settled`), and what that means looked at.
---@return fun(idx: tsl.Index, a: string, b: string|integer): tsl.Place[], boolean? external
local function cached(kind, fn)
  return function(idx, a, b)
    idx.links = idx.links or {}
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
---@param all? boolean|'named' go on behind the files that have the name, whatever has members of it; `static` in a header
---  counts, and with 'named' every use
---@return tsl.Place[]?
local function included(idx, file, name, all)
  idx.links = idx.links or {}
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
              return sym.vis == 'file' or all == 'named'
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
      local line = M.read_lines(place.file, nil, def.row, def.row)[1] or ''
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

---@class tsl.Group
---@field key string
---@field member boolean
---@field file? string nil: of the whole workspace
---@field owner? string members: name of the owner
---@field joined? tsl.Group the group this one is part of
---@field family? tsl.Group[] the groups `join_overrides` made one of, this one among them
---@field defs tsl.Location[]
---@field shared? boolean another type has a field of the name of this method, or the other way round (Rust)
---@field decl boolean nothing but declarations
---@field path? string how any file reaches its owner through a global (Lua): `vim.fn`
---@field private? boolean
---@field space? string C++: path of the namespace it is in, see `spaces.around`
---@field foreign? boolean set in a module from outside the project: `warnings.showwarning = f`
---@field apart? boolean see `Links:apart`
---@field cpp_only? boolean in a namespace: see `Links:spaceless`
---@field split? boolean top-level names: an import that leads elsewhere binds the name too
---@field loose? boolean it may well be the same thing as another group: set through a variable of unknown
---  type, or declared for one of several definitions
---@field mixed? 'static'|'instance' JavaScript: which of the two this is, when a base class has the other one
---@field set? boolean its owner is a variable of unknown type and no module: references list it with every
---  other member of the name but methods
---@field setter? boolean a property with a setter (Python)

---@class tsl.Links the groups of one name, and what its references are bound to
---@field groups table<string, tsl.Group>
---@field by_home table<string, tsl.Group[]> groups of members by the file or directory they are in
---@field spaced? boolean some of them are in a namespace (C++)
---@field embedded table<tsl.Group, true> types that are also members (see tsl.RefRule.embed)
---@field methods? boolean whether one of them is a method (see `Links:builtin`)
---@field read? string the file that `lines` are of
---@field lines? string[]
local Links = {}
Links.__index = Links

local function root_of(group)
  while group.joined do
    group = group.joined
  end
  return group
end

---@param idx tsl.Index
---@param loc tsl.Location
---@param pack tsl.Pack
---@param apart boolean see `Links:apart`
local function group_key(idx, loc, pack, apart)
  if loc.vis == 'member' then
    local key = home(idx, loc.file) .. '\0' .. (loc.occ.own or loc.recv or '')
    local path, hidden = nil, nil
    if loc.def then
      path, hidden = spaces.around(idx, loc.file, loc.name, loc.occ, loc.kind)
    end
    return path and key .. '\2' .. path .. ((loc.occ.private or hidden) and '\3' or '') or key
  end
  return (pack.merge_exports and loc.vis ~= 'file' and not apart and '' or home(idx, loc.file))
    .. '\1'
end

--- Whether a definition is more than an import that binds the name.
local function real(def)
  return not def.imp
end

local function real_def(loc)
  return loc.def and loc.vis ~= 'extern' and not loc.occ.imp -- an import defines nothing
end

local text_of

-- What a source file of C or C++ has for itself: nothing links it to one of the same name in another
local OWN = { macro = true, type = true, constant = true }

--- Whether the macro, type or enumerator of `loc` is one of its source file alone (C, C++): no other file includes
--- that one, and it includes none that uses the name.
---@param loc tsl.Location
---@return boolean
function Links:apart(loc)
  local idx, file = self.idx, loc.file
  if not self.pack.merge_exports or loc.vis ~= 'export' or not file:find('%.[cC][%w+]*$') then
    return false
  end
  local key = 'apart\0' .. file
  if self.memo[key] == nil then
    idx.links = idx.links or {}
    local sources = idx.links.sources
    if not sources then
      sources = {}
      for _, entry in pairs(idx.files) do
        for _, import in ipairs(entry.imports) do
          sources[import.path:match('[^/]*$')] = true
        end
      end
      idx.links.sources = sources
    end
    local users = included(idx, file, self.name, 'named')
    self.memo[key] = not self.forward
      and not sources[vim.fs.basename(file)]
      and users ~= nil
      and #users == 0
      and vim.iter(loc.sym.defs):all(function(def)
        return OWN[def.kind or loc.sym.kind]
      end)
      and not (idx.files[file].lang == 'cpp' and text_of(file, 'export module')) -- which `import` leads to
  end
  return self.memo[key]
end

--- How any file reaches the owner of the member at `loc` through a global (Lua): `vim.fn` for `vim.fn.name`.
local function path_of(idx, loc)
  local occ = loc.occ
  return occ.at == 'free'
      and idx.files[loc.file].lang == 'lua'
      and not (occ.own or ''):find('^%.')
      and (occ.own or occ.recv)
    or nil
end

---@param idx tsl.Index
---@param name string
---@param all tsl.Location[] every occurrence of the name; definitions get their `group`
---@param pack tsl.Pack
---@return tsl.Links
function Links.new(idx, name, all, pack)
  local self = setmetatable(
    { idx = idx, name = name, pack = pack, groups = {}, by_home = {}, memo = {}, embedded = {} },
    Links
  )
  self.forward = vim.iter(all):any(function(loc) -- `struct S;`, which any file may define
    return loc.def and loc.decl and loc.vis == 'export'
  end)
  local function define(loc, foreign)
    local apart = self:apart(loc)
    local key = group_key(idx, loc, pack, apart)
    local group = self.groups[key]
    if not group then
      local member = loc.vis == 'member'
      local shared = pack.merge_exports and not member and loc.vis ~= 'file' and not apart
      group = {
        key = key,
        member = member,
        file = not shared and loc.file or nil,
        owner = member and loc.recv or nil,
        own = loc.occ.own,
        path = path_of(idx, loc),
        module = loc.sym.module,
        defs = {},
        decl = true,
        private = true,
        space = key:match('\2([^\3]*)'),
        foreign = foreign,
        apart = apart,
      }
      self.spaced = self.spaced or group.space ~= nil
      self.groups[key] = group
      if member then
        local at = home(idx, loc.file)
        self.by_home[at] = self.by_home[at] or {}
        table.insert(self.by_home[at], group)
      end
    end
    table.insert(group.defs, loc)
    group.private = group.private and (loc.occ.private or key:find('\3', 1, true) ~= nil) or nil
    self.private = self.private or loc.occ.private or group.private
    group.decl = group.decl and loc.decl == true
    group.loose = group.loose
      or loc.occ.loose and not foreign
      or loc.occ.at == 'val' and (loc.occ.own or ''):find('@') ~= nil
    loc.group = group
  end
  local writes, imported = {}, {}
  for _, loc in ipairs(all) do
    if real_def(loc) then
      if loc.occ.at == 'imp' and not pack.merge_exports then
        imported[#imported + 1] = loc
      elseif loc.occ.loose then
        writes[#writes + 1] = loc
      else
        define(loc)
      end
    end
  end
  for _, loc in ipairs(writes) do -- `d.name = v`
    local weak, exports = self:resolve(loc) == 'weak', idx.files[loc.file].exports or {}
    define(loc)
    local group = loc.group
    group.set = group.set ~= false
      and not is_function(loc.kind)
      and not exports[loc.recv or '']
      and (group.set or weak)
  end
  self:join_paths()
  for _, loc in ipairs(imported) do -- `module.name = v` in another file: a use, when the module has the name
    local how = self:resolve(loc)
    if how == 'bound' then
      loc.def = nil
    else
      define(loc, how == 'none')
    end
  end
  -- join members whose owner is declared in another file, and declarations with what they declare
  for _, group in pairs(self.groups) do
    if group.member and group.owner and group.owner ~= '' and not group.own and not group.space then
      local _, path = defined(idx, group.file, group.owner)
      if not path or group.decl or pack.merge_exports then
        for _, other in ipairs(self:owner_places(group)) do
          local target = self.groups[home(idx, other.file) .. '\0' .. (other.name or '')]
          target = target and root_of(target)
          if target and target ~= root_of(group) and (not path or target.decl or group.decl) then
            local all_decl = target.decl and root_of(group).decl
            root_of(group).joined = target
            target.decl = all_decl
          end
        end
      end
    end
  end
  for key, group in pairs(self.groups) do -- a stub of Python, and the module next to it
    local file = group.file and group.file:match('^(.*%.py)i$')
    local target = file and self.groups[file .. key:sub(#group.file + 1)]
    if target and root_of(target) ~= root_of(group) then
      root_of(group).joined = root_of(target)
    end
  end
  if self.spaced then
    self:join_spaces()
  end
  local shared = pack.merge_exports and self.groups['\1']
  for _, loc in ipairs(shared and shared.defs or {}) do
    for group in pairs(self:spaceless(loc.file)) do
      if group ~= root_of(shared) then
        root_of(shared).decl = root_of(shared).decl and group.decl
        group.joined = root_of(shared)
      end
    end
  end
  if shared and shared.decl and not shared.joined then
    -- `extern inline int f();` below the include of a header with `static inline int f() {}`, when only one has it
    local bodies = vim.tbl_filter(function(group)
      return not group.member
        and group.file
        and not group.decl
        and vim.iter(shared.defs):all(function(loc)
          return self:sees(loc.file)[group.file]
        end)
    end, vim.tbl_values(self.groups))
    shared.joined = #bodies == 1 and bodies[1] or nil
  end
  for _, group in pairs(self.groups) do
    if not group.member then
      -- `try: from fast import f / except ImportError: f = None`: both are the `f` of this file
      for _, loc in ipairs(group.defs) do
        for _, i in ipairs(loc.sym.imports or {}) do
          local met = pack.merge_exports or false
          for _, place in ipairs((locate(idx, loc.file, i))) do
            local target = place.name and self:at(place)
            met = met or target ~= nil
            if target and target ~= root_of(group) then
              root_of(group).joined = target
            end
          end
          group.split = group.split or not met
        end
      end
    end
  end
  for _, loc in ipairs(all) do
    local owned = loc.vis == 'member'
      and loc.occ.lex
      and self.groups[group_key(idx, loc, pack, false)]
    for _, def in ipairs(owned and owned.defs or {}) do -- `@name.setter` in front of `def name`
      owned.setter = owned.setter or def.range and def.range[1] <= loc.row and loc.row < def.row
    end
    local how, res = nil, nil
    if loc.occ.embed and not loc.decl then
      how, res = self:resolve(loc)
    end
    local group = how == 'bound' and next(res --[[@as table]])
    if group then
      local key = home(idx, loc.file) .. '\0' .. loc.occ.embed
      self.groups[key] = self.groups[key] or group
      self.embedded[group] = true
    end
  end
  return self
end

--- Join what is set at one path from a global in several files, `vim.ui.pick = f`, and with what the module of that
--- path defines (Lua).
function Links:join_paths()
  local paths = {} ---@type table<string, tsl.Group[]>
  for _, group in vim.spairs(self.groups) do
    if group.path then
      paths[group.path] = paths[group.path] or {}
      table.insert(paths[group.path], group)
    end
  end
  for path, groups in pairs(paths) do
    local modules = self:called(path:match('[^.]*$'), nil, path)
    local target = next(modules, next(modules)) == nil and next(modules) or root_of(groups[1])
    for _, group in ipairs(groups) do
      if root_of(group) ~= target then
        root_of(group).joined = target
      end
    end
  end
end

--- The groups that a module file called `recv` gives, for `recv.name` in `file` where nothing is called `recv`: `x.get` -> x.lua
---@param path? string of a global the project does not define: that of the file has to end like it
---@return table<tsl.Group, true>
function Links:called(recv, file, path)
  local out = {}
  local root = path and path:match('^[^.]*')
  local tail = path and not self:named(root, 'export') and '/' .. path:gsub('%.', '/')
  for key, group in pairs(self.groups) do
    local module = group.file
      and module_name(group.file) == recv
      and (group.file ~= file or path and path:find('.', 1, true))
      and group.file
    if module and tail and not vim.endswith(module:gsub('%.lua$', ''):gsub('/init$', ''), tail) then
      module = nil
    end
    if
      module
      and not group.path
      and (not group.member or self:in_module(module)[root_of(group)])
      and self.groups[key] == group
    then
      out[root_of(group)] = true
    end
  end
  return out
end

--- Whether the preprocessor leaves out the place of `loc` in C: `#ifdef __cplusplus` around it.
local function cpp_only(loc)
  local open = {} ---@type ('c'|'cpp'|'')[] the language each `#if` around the line asks for
  for _, line in ipairs(M.read_lines(loc.file, loc.bufnr, 0, loc.row)) do
    local word, rest = line:match('^%s*#%s*(%l+)(.*)')
    if word == 'endif' then
      open[#open] = nil
    elseif word == 'else' or word == 'elif' then
      open[math.max(#open, 1)] = open[#open] == 'c' and 'cpp' or ''
    elseif word and word:find('^if') then
      local c = word == 'ifndef' or rest:find('!', 1, true)
      open[#open + 1] = rest:find('__cplusplus', 1, true) and (c and 'c' or 'cpp') or ''
    end
  end
  return vim.list_contains(open, 'cpp')
end

--- The groups in a namespace that are none to `file`, in C: a header it includes has the namespace for C++ only
--- (`#ifdef __cplusplus`), not the name.
---@return table<tsl.Group, true>
function Links:spaceless(file)
  local out = {}
  if self.idx.files[file].lang ~= 'c' then
    return out
  end
  self.memo.spaces = self.memo.spaces
    or vim.tbl_filter(function(group)
      return group.member and is_namespace(self.idx, group.file, group.owner or '')
    end, vim.tbl_values(self.groups))
  for _, group in ipairs(self.memo.spaces) do
    if self:sees(file)[group.file] then
      if group.cpp_only == nil then
        group.cpp_only = vim.iter(group.defs):all(cpp_only)
      end
      out[root_of(group)] = not group.cpp_only or out[root_of(group)] or nil
    end
  end
  return out
end

--- The files with the name that `file` includes (C, C++).
---@return table<string, true>
function Links:sees(file)
  local key = 'sees\0' .. file
  if not self.memo[key] then
    self.memo[key] = {}
    for _, place in ipairs(included(self.idx, file, self.name, true) or {}) do
      self.memo[key][place.file] = true
    end
  end
  return self.memo[key]
end

--- Join what is defined in the same namespace, in files of which one includes the other. A declaration no file with
--- a definition includes (`namespace app { class Logger; }`) is that of the only one there is.
function Links:join_spaces()
  local by_path = {} ---@type table<string, tsl.Group[]>
  local function join(a, b)
    a, b = root_of(a), root_of(b)
    if a ~= b then
      b.decl = a.decl and b.decl
      a.joined = b
    end
  end
  for key, group in pairs(self.groups) do
    local public = group.private and group.decl and self.groups[(key:gsub('\3$', ''))]
    if public and public ~= group then
      join(group, public) -- `static int f();` in front of `int f() {}`
    elseif group.space and not group.private then
      by_path[group.space] = by_path[group.space] or {}
      table.insert(by_path[group.space], group)
    end
  end
  for _, groups in pairs(by_path) do
    local inner = groups[2]
      and vim.iter(groups):all(function(group) -- a namespace, which every file may open again
        return group.defs[1].kind == 'namespace'
      end)
    for _, group in ipairs(groups[2] and groups or {}) do
      local sees = not inner and spaces.seen(self.idx, group.file)
      for _, other in ipairs(groups) do
        if not sees or sees[other.file] then
          join(group, other)
        end
      end
    end
    local target, several = nil, false
    for _, group in ipairs(groups) do
      group = root_of(group)
      several = several or target ~= nil and not group.decl and group ~= target
      target = not group.decl and group or target
    end
    for _, group in ipairs(target and groups or {}) do
      if root_of(group).decl then
        if several then
          group.loose = true -- of one of them
        else
          join(group, target)
        end
      end
    end
  end
end

--- Whether the name may be in the namespace `path`, which does not have it: when a macro in front of a definition
--- opens a namespace, the path of that is too short.
---@param path string
function Links:unseen(path)
  return not (path .. '::'):find('^std::')
    and vim.iter(self.groups):any(function(_, group)
      local at = group.space or not group.member and ''
      return at and (vim.startswith(path, at) or at:match('[^:]*$') == path:match('[^:]*$'))
    end)
end

--- What there is of the name in the namespace `path` for `file`, for `spaces.look`.
---@param own? boolean leave out what a `using` declaration brings there
---@return tsl.Hit[]
function Links:held(file, path, own)
  if not self.memo.held then
    self.memo.held = {}
    for _, group in pairs(self.groups) do
      local at = group.space or not group.member and ''
      if at then
        self.memo.held[at] = self.memo.held[at] or {}
        table.insert(self.memo.held[at], group)
      end
    end
  end
  local out, has = {}, {}
  for _, group in ipairs(self.memo.held[path] or {}) do
    local files = {}
    for _, loc in ipairs(group.defs) do
      files[loc.file], has[loc.file] = true, true
    end
    if
      group.file == nil
      or not (group.private or path == '')
      or group.file == file
      or spaces.seen(self.idx, file)[group.file]
    then
      out[#out + 1] = { to = root_of(group), files = files }
    end
  end
  for _, using in ipairs(not own and spaces.of(self.idx).usings[self.name] or {}) do
    if using.space == path then
      local to, why = spaces.target(self.idx, using)
      local held = to and self:held(using.file, to, true) or {}
      for _, hit in ipairs(held) do
        out[#out + 1] = { to = hit.to, files = { [using.file] = true }, using = using }
      end
      if #held == 0 then -- `using std::f;`, or something the parser did not see
        local either = has[using.file] or nil -- `#if A`, `using std::f;`, `#else`, `int f() {}`, unless it is in a function
        local missing = to and self:unseen(to) or why == 'doubt'
        out[#out + 1] = {
          why = missing and 'doubt' or 'other',
          at = to,
          files = { [using.file] = true },
          using = using,
          either = either,
        }
      end
    end
  end
  return out
end

--- What a use in C++ is bound to, as `resolve` says it, when that is in a namespace. nil: nothing that has to do
--- with one.
---@return 'bound'|'doubt'|'none'|nil, table<tsl.Group, true>|string|nil
function Links:in_space(loc)
  local idx, file, occ = self.idx, loc.file, loc.occ
  local way = spaces.way(idx, file, self.name, occ, loc.vis)
  if way.how == 'other' or way.how == 'doubt' then
    return way.how == 'doubt' and 'doubt' or nil
  end
  local function has(path)
    return self:held(file, path)
  end
  local hits, unclear
  if way.names then
    local path, why = spaces.resolve(idx, file, occ.row, way.space, way.names, way.top)
    if not path then
      return why == 'doubt' and why or nil
    end
    hits = spaces.within(idx, file, path, has)
    if #hits == 0 then
      if self:unseen(path) then
        return 'doubt'
      end
      return 'none', 'free\0' .. path
    end
  else
    for owner in (occ.self or ''):gmatch('%S+') do
      if not way.inside[owner] and self:member(file, owner) then
        return nil -- of the class around it
      end
    end
    hits, unclear = spaces.look(idx, file, occ.row, way.top and '' or way.space, has)
    if #hits == 0 then
      return unclear and 'doubt' or nil
    end
  end
  local found, other, outside = {}, false, nil
  for _, hit in ipairs(hits) do
    if hit.to then
      found[hit.to] = true
    elseif hit.near or not hit.either then
      if hit.why == 'doubt' then
        return 'doubt'
      end
      other, outside = true, hit.at
    end
  end
  if next(found) then
    return other and 'doubt' or 'bound', found
  elseif outside or loc.vis ~= 'extern' then
    return 'none', 'free' .. (outside and '\0' .. outside or '')
  end
end

--- Where else the owner of `group` is declared.
---@param group { file: string, owner: string }
---@return tsl.Place[]
function Links:owner_places(group)
  local places = vim.list_extend({}, (entity(self.idx, group.file, group.owner)))
  if self.pack.merge_exports then -- reopened namespaces, the class of out-of-line methods
    for _, import in ipairs(self.idx.files[group.file].imports) do
      for path in pairs(not import.name and index.resolve(self.idx, group.file, import.path) or {}) do
        vim.list_extend(places, (find(self.idx, path, group.owner)))
      end
    end
  end
  return places
end

--- The group of the members of `owner`, or of a class it is based on.
---@param seen? table<string, true> owners asked already
---@return tsl.Group?
function Links:member(file, owner, seen)
  seen = seen or {}
  local at = home(self.idx, file)
  local group = self.groups[at .. '\0' .. owner] or self.groups[at .. '\0.' .. owner]
  if group or seen[at .. '\0' .. owner] then
    return group and root_of(group)
  end
  seen[at .. '\0' .. owner] = true
  local function through(places)
    for _, place in ipairs(places) do
      if place.name and not (place.file == file and place.name == owner) then
        group = self:member(place.file, place.name, seen)
      end
      -- a default import is the class the module exports
      for name in pairs(not place.name and self.idx.files[place.file].exports or {}) do
        group = group or self:member(place.file, name, seen)
      end
      if group then
        return group
      end
    end
  end
  local entry = self.idx.files[file]
  local class, path = defined(self.idx, file, owner)
  for _, def in ipairs(class and self.groups['\1'] and class.defs or {}) do
    -- an enumerator C++ declares in the scope around its enum
    for _, loc in ipairs(def.range and self.groups['\1'].defs or {}) do
      if
        loc.file == path
        and def.range[1] <= loc.row
        and loc.row <= def.range[2]
        and loc.kind == 'constant'
      then
        return root_of(self.groups['\1'])
      end
    end
  end
  group = (not class or self.pack.merge_exports)
    and through(self:owner_places({ file = file, owner = owner }))
  for _, base in ipairs(not group and entry.bases and entry.bases[owner] or {}) do
    group = group or through(entity(self.idx, file, base))
  end
  return group or nil
end

--- The groups of the top-level name in the module `file`, or of the member of the table it exports: several when it
--- may have the name from more than one other module.
---@return table<tsl.Group, true>
function Links:in_module(file, mod)
  local group = self.pack.merge_exports and mod and self.groups[home(self.idx, file) .. '\0' .. mod]
    or self:exported(file)
  if group then
    return { [root_of(group)] = true }
  end
  local out = {}
  for _, place in ipairs((find(self.idx, file, self.name))) do
    group = self:at(place)
    if group then
      out[group] = true
    end
  end
  return out
end

--- The group of the top-level name in `file`, or of the member of the table it exports.
---@return tsl.Group?
function Links:exported(file)
  local at = home(self.idx, file)
  local group = self.groups[at .. '\1']
  for _, owner in
    ipairs(
      vim.list_extend({ 'exports', '.exports' }, vim.tbl_keys(self.idx.files[file].exports or {}))
    )
  do
    group = group or self.groups[at .. '\0' .. owner]
  end
  group = group or self.pack.merge_exports and self.groups['\1'] or nil
  if not group and not self.idx.files[file].exports then
    -- the module does not say which table it is: one that has no public name of its own
    local tables = {}
    for _, other in ipairs(self.by_home[at] or {}) do
      if not defined(self.idx, file, other.owner or '') then
        tables[#tables + 1] = other
      end
    end
    group = #tables == 1 and tables[1] or nil
  end
  return group
end

--- The group of the name itself at a place an import leads to.
---@return tsl.Group?
function Links:at(place)
  if place.name ~= self.name then
    return nil -- exported under another name: `from ._version import version as __version__`
  end
  local group = place.owner and self:member(place.file, place.owner)
  -- `mod prelude { pub use a::Name; }`
  -- ponytail: any name the file has will do, not only those of the inline module
  for _, other in
    ipairs(
      not group
          and place.owner
          and is_namespace(self.idx, place.file, place.owner)
          and find(self.idx, place.file, self.name)
        or {}
    )
  do
    if not (other.file == place.file and other.owner == place.owner) then
      group = group or self:at(other)
    end
  end
  group = group or self:exported(place.file)
  return group and root_of(group) or nil
end

--- The group of the name itself when it is what importing the file at `place` as a whole gives.
---@return tsl.Group?
function Links:default(place)
  local group = not place.star
    and is_whole(self.idx, place.file, self.name)
    and self.groups[home(self.idx, place.file) .. '\1']
  return group and root_of(group) or nil
end

--- Whether import number `i` of `file` leads to one of the targets, under whatever names it is exported
--- again on the way.
---@param seen? table<string, true> imports asked already
function Links:leads(file, i, seen)
  seen = seen or {}
  local key = file .. '\0' .. i
  if seen[key] then
    return false
  end
  seen[key] = true
  return vim.iter((locate(self.idx, file, i))):any(function(place)
    local group = place.name and self:at(place) or not place.name and self:default(place)
    if group and self.targets[group] then
      return true
    end
    for n, other in ipairs(place.name and self.idx.files[place.file].imports or {}) do
      if other.as == place.name and self:leads(place.file, n, seen) then
        return true
      end
    end
    return false
  end)
end

--- Groups by unknown receiver: those a reference from `file` may mean.
---@param loc tsl.Location
---@param how? string see `resolve`
---@return table<tsl.Group, true>, integer count methods that override each other are several, though one group
---@return boolean? unlikely one is a function of a namespace, here used on a value
function Links:candidates(loc, how)
  local member = loc.vis == 'member'
  local value = member and (loc.occ.at == 'val' or loc.occ.dot)
  -- Zig: a file is a type like any other, but only its methods are members
  -- ponytail: not looked at for any other name of unknown type (`T.name`): most of those are types of the standard library
  local file = member
    and how == 'weak'
    and self.pack.this
    and (loc.occ.at == 'imp' or loc.recv == 'Self')
  local key = (file and 't' or '')
    .. (value and 'v' or member and 'm' or loc.occ.self and 'b' or 'f')
    .. '\0'
    .. (self.private and loc.file or '')
  local hit = self.memo[key]
  if hit then
    return hit[1], hit[2], hit[3]
  end
  local out, count, unlikely = {}, 0, false
  for _, group in pairs(self.groups) do
    local fits = group.member == member
      or (loc.occ.self or self.pack.merge_exports) and group.member
      or member and self.embedded[group]
      or file and not group.private
    local space = value
      and group.member
      and (group.space ~= nil or is_namespace(self.idx, group.file, group.owner or ''))
    -- `text.compare(x)`: never one of a namespace, but in TypeScript a value can be one (`const d = ns`)
    fits = fits and not (space and langs.group(self.idx.files[loc.file].lang) ~= 'ecma')
    if fits and not (group.private and group.file ~= loc.file) then
      unlikely = unlikely or space or file and not group.member
      group = root_of(group)
      count = count + (out[group] and 0 or #(group.family or { group }))
      out[group] = true
    end
  end
  self.memo[key] = { out, count, unlikely }
  return out, count, unlikely
end

--- Keep the lines of the file of `loc`.
function Links:read_file(loc)
  if self.read ~= loc.file then
    self.read, self.lines = loc.file, M.read_lines(loc.file, loc.bufnr, 0, 1e7)
  end
end

--- Whether the member at `loc` is written as `x.name`.
---@param loc tsl.Location
---@return boolean
function Links:behind_dot(loc)
  self:read_file(loc)
  return (self.lines[loc.row + 1] or ''):sub(loc.col, loc.col) == '.'
end

--- Whether what the code says about the type of `x` in `x.name` makes it one of the targets.
---@param loc tsl.Location
---@return boolean
function Links:typed(loc)
  if not self:behind_dot(loc) then
    return false
  end
  if not (self.known and self.known.file == loc.file) then
    local idx, file = self.idx, loc.file
    -- ponytail: a variable in a file that neither names the class nor imports its file (`const s = make()`) is not
    -- looked at: that takes the analysis of the whole file, a tenth of a second for a large one
    self.known = {
      file = file,
      sources = {},
      whole = vim.iter(self.targets):any(function(target)
        return target.file == file
          or (idx.names[target.owner or ''] or {})[file] ~= nil
          or vim.iter(idx.files[file].imports):any(function(import)
            return index.resolve(idx, file, import.path)[target.file] ~= nil
          end)
      end),
    }
  end
  local group ---@type tsl.Group?
  M.type_definition(-1, { loc.row, loc.col }, function(places)
    for _, place in ipairs(places) do
      group = group or place.name and self:member(place.file, place.name) or nil
    end
  end, self.known, self.idx)
  return group ~= nil and self.targets[group] ~= nil
end

--- Whether `loc` is `self.0.len()` in the body of the method `len`, which nearly always means that of another type (Rust).
---@param loc tsl.Location
---@param def tsl.Location
---@return boolean
local function delegates(loc, def)
  return def.file == loc.file
    and def.vis == 'member'
    and is_function(def.kind)
    and def.range ~= nil
    and def.range[1] <= loc.row
    and loc.row <= def.range[2]
end

--- What `candidates` finds, without what a reference in Rust cannot mean: `Type::name` is a member of that type or of a
--- trait, not of another type.
---@param loc tsl.Location
---@param how? string see `resolve`
---@param start? boolean the origin: nothing rather than a guess
---@return table<tsl.Group, true>, integer, boolean?
function Links:fitting(loc, how, start)
  local fits, count, unlikely = self:candidates(loc, how)
  local idx, occ, recv = self.idx, loc.occ, loc.recv
  if idx.files[loc.file].lang ~= 'rust' or loc.vis ~= 'member' or not next(fits) then
    return fits, count, unlikely
  elseif not occ.dot and recv and recv:find('^%u') and recv:find('%l') then
    local key = table.concat({ 'fits', loc.file, recv, tostring(start), how or '' }, '\0')
    if self.memo[key] then
      return unpack(self.memo[key], 1, 3)
    end
    self.memo[key] = { fits, count, unlikely }
    -- (`type Al = Type;`)
    local places, known = entity(idx, loc.file, recv), false
    for _, place in ipairs(places) do
      local sym = place.name and defined(idx, place.file, place.name)
      if sym and sym.kind == 'type' and not owns(idx, place.file, place.name) then
        return fits, count, unlikely
      end
      known = known or sym ~= nil or start and place.name and owns(idx, place.file, place.name)
    end
    local out, left = {}, 0
    for group in pairs(fits) do
      if
        vim.iter(group.family or { group }):any(function(one)
          local owner = one.member and one.owner and defined(idx, one.file, one.owner)
          return one.member and one.owner == recv or owner and owner.kind == 'interface'
        end)
      then
        out[group], left = true, left + #(group.family or { group })
      end
    end
    if left < count and not known and not start then
      unlikely, out, left = true, fits, count -- a type that a macro makes: it may have the method from the same macro
    end
    fits, count, unlikely = out, left, unlikely or start and not known -- (or another type of that name)
    self.memo[key] = { fits, count, unlikely }
  elseif how == 'weak' and count == 1 then
    local only = next(fits)
    if only.shared == nil then -- a method, and another type has a field of that name, or the other way round
      only.shared = vim.iter(index.each(idx, self.name)):any(function(path, syms)
        return idx.files[path].lang == 'rust'
          and vim.iter(syms):any(function(sym)
            return sym.vis == 'member'
              and sym.ns ~= loc.sym.ns
              and vim.iter(sym.defs):any(function(def)
                return def.recv ~= only.owner
              end)
          end)
      end)
    end
    unlikely = unlikely
      or only.shared
      or vim.iter(only.defs):any(function(def)
        return delegates(loc, def)
      end)
  end
  return fits, count, unlikely
end

--- Whether `loc`, a member of something of unknown type, is most likely a method that comes with the language.
---@param loc tsl.Location
---@return boolean
function Links:builtin(loc)
  local pack, occ = pack_of(self.idx, loc.file), loc.occ
  local method = loc.sym.ns == 'method' -- (Java, where nothing else is one)
  local kind = loc.vis == 'member'
    and (method or not loc.sym.ns)
    and (pack.builtin_methods or {})[self.name]
  if not kind or pack.merge_exports and not (occ.dot or occ.at == 'val') then -- (`A::size` in C++)
    return false
  elseif pack.group == 'ecma' and self.name ~= 'length' and not self:behind_dot(loc) then
    return false -- (nobody writes `const { size } = map`)
  elseif kind == 'field' or method or self.idx.files[loc.file].lang == 'rust' then -- (a field has an `ns` in Rust)
    return true
  elseif pack.colon_methods then
    self:read_file(loc)
    return (self.lines[loc.row + 1] or ''):sub(loc.col, loc.col) == ':'
  elseif self.methods == nil then
    self.methods = vim.iter(pairs(self.groups)):any(function(_, group)
      return group.member
        and vim.iter(group.defs):any(function(def)
          return is_function(def.kind)
        end)
    end)
  end
  -- when the project has it as a field only, like `title`, `x.title` is that field and `x.title()` is not
  if not self.methods then
    self:read_file(loc)
  end
  return self.methods or (self.lines[loc.row + 1] or ''):find('^%s*%(', loc.end_col + 1) ~= nil
end

--- What a reference is bound to: 'bound' and the groups, 'weak', 'doubt', or 'none' and an id that
--- uses of the same foreign thing have in common.
---@param loc tsl.Location
---@return 'bound'|'weak'|'doubt'|'none', table<tsl.Group, true>|string|nil
function Links:resolve(loc)
  local idx, file, occ, sym, name = self.idx, loc.file, loc.occ, loc.sym, self.name
  local found = {} ---@type table<tsl.Group, true>
  local foreign ---@type string?
  local function add(group)
    if group and self:other_ns(loc, group) then
      foreign = foreign or 'ns\0' .. group.key
      return false
    elseif group then
      found[group] = true
    end
    return group ~= nil
  end
  local function import_id(i, what)
    local import = idx.files[file].imports[i]
    return import.path .. '\0' .. what
  end

  --- The name is the one import `i` brings in.
  local function imported(i)
    local import = idx.files[file].imports[i]
    if import.alias and not import.item and import.name == name then
      for _, place in ipairs((locate(idx, file, i))) do
        add(self:default(place)) -- `import A from './a'`: nearly always called what it is there
      end
      if next(found) then
        return
      end
    end
    if
      (import.item or import.name or ''):match('[^.]*$') ~= name
      or import.alias and not import.item
    then
      foreign = foreign or file .. '\0' .. i -- made up in this file
      return
    end
    local places, external = locate(idx, file, i)
    for _, place in ipairs(places) do
      if not place.name then -- a module, or what a barrel file imported from it by default
        foreign = not add(self:default(place)) and (foreign or place.file) or nil
      elseif place.name ~= name then
        foreign = foreign or place.file .. '\0' .. place.name
      else
        foreign = not add(self:at(place)) and foreign or nil
      end
    end
    if external then
      foreign = import_id(i, import.item or import.name)
    end
  end

  if self.spaced and idx.files[file].lang == 'cpp' then
    local how, res = self:in_space(loc)
    if how then
      return how, res
    end
  end
  if occ.imp and not (sym.imports and #sym.imports > 1) then
    imported(occ.imp)
  elseif sym.imports and (loc.vis == 'extern' or not vim.iter(sym.defs):any(real)) then
    vim.iter(sym.imports):each(imported)
  elseif loc.vis == 'export' or loc.vis == 'file' then -- a top-level name used in its own file
    add(root_of(self.groups[group_key(idx, loc, self.pack, self:apart(loc))]))
  elseif loc.vis == 'extern' then
    local how, res = self:free(loc)
    if how ~= 'bound' then
      return how, res
    end
    vim.iter(pairs(res)):each(add)
    foreign = foreign or 'free'
  else
    return self:reached(loc, add, found, import_id)
  end
  if next(found) then
    return 'bound', found
  elseif foreign then
    return 'none', foreign
  end
  return 'doubt'
end

--- Whether a name is nothing that can stand before `::` in Rust or be called by a constructor in C++.
local function is_value(kind, ns)
  return kind == 'function' or kind == 'var' or kind == 'namespace' and ns ~= 'mod'
end

--- Whether `group` is a function or value where `loc` stands before `::` (Rust), or the other way round:
--- one `use` brings in a module and a function of the same name.
function Links:other_ns(loc, group)
  local ns = loc.occ.ns or loc.sym.ns
  return not loc.occ.imp
    and (not ns or ns == 'mod')
    and vim.iter(group.defs):all(function(def)
      if ns then
        return is_value(def.kind, def.sym.ns)
      end
      return def.sym.ns == 'mod'
    end)
end

--- Whether a member of `group` is written in the body of `owner`: `use Enum::*` brings the variants, not
--- what an `impl` adds.
local function in_body(idx, group, owner)
  return vim.iter(group.defs):any(function(loc)
    local sym = defined(idx, loc.file, owner)
    return not sym
      or vim.iter(sym.defs):any(function(def)
        return not def.range or def.range[1] <= loc.row and loc.row <= def.range[2]
      end)
  end)
end

--- A bare name that nothing in its file binds.
function Links:free(loc)
  local idx, occ, pack = self.idx, loc.occ, self.pack
  for owner in (occ.self or ''):gmatch('%S+') do
    local group = self:member(loc.file, owner)
    if group then
      return 'bound', { [group] = true }
    end
  end
  local found, unknown = {}, false
  local macro = loc.sym.ns == 'macro' and idx.files[loc.file].lang == 'rust'
  for i, import in ipairs(macro and idx.files[loc.file].imports or {}) do
    if import.name == self.name then
      for _, place in ipairs((locate(idx, loc.file, i))) do
        found[self:at(place) or 0] = true
      end
      found[0] = nil
      return next(found) and 'bound' or 'doubt', found -- (`use std::pin;` is not the macro)
    end
  end
  local shared = self.groups['\1']
  if shared and next(self.groups, next(self.groups)) == nil and not shared.module then -- C: whatever leads there
    return 'bound', { [root_of(shared)] = true }
  end
  local own = self.groups[home(idx, loc.file) .. '\1']
  if own then
    return 'bound', { [root_of(own)] = true }
  end
  local spaceless = self:spaceless(loc.file)
  if next(spaceless) then
    return 'bound', spaceless
  end
  -- (`import './a'` and `use(require('./a'))` bring no names in, whatever the module exports)
  for _, import in ipairs(pack.group ~= 'ecma' and idx.files[loc.file].imports or {}) do
    if not import.name then
      local space = pack.merge_exports and import.path:match('[%w_]+$') -- `using namespace ns;`
      if
        space
        and vim.iter((find(idx, loc.file, space))):any(function(place)
          return is_namespace(idx, place.file, space)
        end)
      then
        local group = self:member(loc.file, space)
        found[group or 0] = group and true or nil
      end
      local files, rest = index.resolve_path(idx, loc.file, import.path)
      unknown = unknown or not next(files) and not pack.merge_exports -- `import java.util.*`
      for path in pairs(files) do
        -- `use Enum::*`, `import static p.Class.*`, but not the `h` of `#include "a.h"`
        local owner = rest[#rest]
          or not (pack.merge_exports and import.path:find('.', 1, true))
            and import.path:match('[%w_$]+$')
        local group = owner and self:member(path, owner)
        group = group and in_body(idx, group, owner) and group
          or not rest[1] and self.groups[home(idx, path) .. '\1']
        if not group and (not rest[1] or is_namespace(idx, path, owner)) then
          for _, place in ipairs((find(idx, path, self.name))) do
            group = group or self:at(place)
          end
        end
        if group then
          found[root_of(group)] = true
        end
      end
    end
  end
  if next(found) then
    return 'bound', found
  end
  local count, members = 0, false
  for _, group in pairs(self.groups) do
    if
      not group.member
      and has_globals(pack)
      and not group.module
      and not (group.apart and loc.sym.ns ~= 'tag')
    then
      found[root_of(group)], count = true, count + 1
      -- a macro of the same crate comes before what `use ext::*` may bring in
      unknown = unknown
        and not (macro and in_crate(idx, group.file)[next(in_crate(idx, loc.file)) or ''])
    elseif group.member and occ.self or group.member and pack.merge_exports then
      members = members or occ.self ~= nil or is_namespace(idx, group.file, group.owner or '')
    end
  end
  if count > 0 then
    return count == 1 and not unknown and 'bound' or 'weak', found
  end
  return members and 'doubt' or 'none', not members and 'free' or nil
end

--- Whether the project defines something called `name`.
---@param vis? string only of this visibility
function Links:named(name, vis)
  for _, syms in index.each(self.idx, name) do
    for _, sym in ipairs(syms) do
      if #sym.defs > 0 and sym.vis ~= 'extern' and (not vis or sym.vis == vis) then
        return true
      end
    end
  end
  return false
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

--- A member reached through something.
function Links:reached(loc, add, found, import_id)
  local idx, file, occ, recv = self.idx, loc.file, loc.occ, loc.recv
  local at = home(idx, file)
  local sure = false
  --- Add what the name is at `place`: a member of the type there, or a name of the module.
  local function lead(place)
    if place.name then
      add(self:member(place.file, place.name))
      sure = sure or is_type(idx, place.file, place.name)
    else
      vim.iter(pairs(self:in_module(place.file, place.mod))):each(add)
      sure = true
    end
  end
  if (occ.ns or loc.sym.ns) == 'mod' and recv and idx.files[file].lang == 'rust' then -- the `b` of `crate::b::c`
    local via = idx.files[file].imports[(occ.via or {})[1]]
    local path = via and (via.path == via.name or not via.name) and via.path or recv
    local files, rest = index.resolve_path(idx, file, path .. '::' .. self.name)
    if #rest == 0 and next(files) and not next(files, next(files)) then
      return 'none', next(files) -- as for the import `mod b;`
    elseif index.STD[path:match('^[%w_]+')] and not defined(idx, file, 'std') then
      return 'none', 'free\0' .. path
    end
  end
  if occ.at == 'lit' then
    return 'none', 'literal'
  elseif
    recv == 'std'
    and idx.files[file].lang == 'cpp'
    and not vim.iter(pairs(self.groups)):any(function(_, group)
      return group.owner == recv
    end)
  then
    return 'none', 'free\0' .. recv -- whoever else has one of that name, and what else the project adds to `std`
  end
  local around ---@type string[]? Zig: the files that `root.net` of `root.net.Timer.name` is
  if occ.deep and occ.at == 'imp' and idx.files[file].lang == 'zig' then
    local inside, external = files_before(idx, file, occ)
    if external and not inside[1] then
      return 'none', 'free\0' .. recv -- `root.std.name`
    end
    local before = named_before(idx, file, occ)
    around = before and files_before(idx, file, before)
    around = around and around[1] and around or nil
  end
  for _, i in ipairs(occ.via or {}) do
    local places, ext = locate(idx, file, i)
    local first = ext and occ.at == 'free' and idx.files[file].imports[i].path:match('^[%w_]+')
    -- (what a path in Rust starts with may come from `use super::*`)
    if
      ext
      and (
        not first
        or index.STD[first]
        or not self:named(first)
        or not vim.iter(idx.files[file].imports):any(function(import)
          return not import.name
        end)
      )
    then
      return 'none', import_id(i, recv or '')
    end
    for _, place in ipairs((occ.at == 'imp' or occ.at == 'free') and places or {}) do
      local names = { place }
      if around then
        names = {}
        for _, path in ipairs(around) do
          vim.list_extend(names, (find(idx, path, recv)))
        end
      elseif occ.deep and occ.at == 'imp' then -- `mod.Class.name`
        names = not place.name and find(idx, place.file, recv)
          or { { file = place.file, name = recv } }
        if not place.name and #names == 0 then
          local inner = index.resolve(idx, file, idx.files[file].imports[i].path .. '/' .. recv)
          for path in pairs(inner) do
            names[#names + 1] = { file = path }
          end
        end
      end
      for _, target in ipairs(names) do
        lead(target)
      end
      for _, n in ipairs(occ.deep and not next(found) and passed_in(idx, place, recv) or {}) do
        vim.iter((locate(idx, place.file, n))):each(lead)
      end
    end
  end
  if next(found) then
    return 'bound', found
  elseif sure then
    return 'doubt'
  elseif occ.at == 'imp' then
    return 'weak'
  end

  if recv and occ.at ~= 'free' then
    local own = self.groups[at .. '\0' .. (occ.own or recv)]
    if own then
      return 'bound', { [root_of(own)] = true }
    end
  end
  if occ.at == 'own' or occ.at == 'name' then
    if not recv then -- bound in the file, in a body without a name
      add(self.groups[at .. '\0'] and root_of(self.groups[at .. '\0']))
    else
      local direct = not occ.own or occ.deep
      add(direct and self:member(file, recv) or nil)
      for owner in (not next(found) and occ.self or ''):gmatch('%S+') do
        add(self:member(file, owner))
      end
    end
    if next(found) then
      return 'bound', found
    end
    if recv and not occ.own then
      local places, ext = entity(idx, file, recv)
      if
        ext
        or #places == 0
          and occ.at == 'own'
          and not defined(idx, file, recv)
          and not owns(idx, file, recv)
          and not occ.self
      then
        -- (`local conf = config.form`: `form` is a field, of something unknown)
        if self:named((recv:gsub('^%.', '')), 'member') then -- (`.form`: see `keyed` in lang/lua.lua)
          return 'weak'
        end
        return 'none', 'free\0' .. recv
      end
    end
    return 'doubt'
  elseif occ.at == 'free' then
    local path = path_of(idx, loc)
    for _, group in pairs(path and self.groups or {}) do
      add(group.path == path and root_of(group) or nil)
    end
    local root = path and path:match('^[^.]*')
    if path and occ.deep then -- a global, an import, or `M.fn` in this file is not `vim.fn`
      local sym, before = defined(idx, file, recv), path:match('([^.]*)%.[^.]*$')
      if
        sym
        and sym.vis == 'member'
        and (
          self:named(root, 'export')
          or vim.iter(sym.defs):any(function(def)
            return def.recv == before
          end)
        )
      then
        lead({ file = file, name = recv })
      end
    else
      local places, ext = entity(idx, file, recv)
      if ext and idx.files[file].lang == 'java' then
        return 'none', 'free\0' .. recv
      end
      vim.iter(places):each(lead)
    end
    for _, place in ipairs(path and not occ.deep and required(idx, path, '') or {}) do
      lead(place)
    end
    -- `other_crate::name` without a `use`
    for path in
      pairs(not sure and idx.files[file].lang == 'rust' and index.resolve(idx, file, recv) or {})
    do
      vim.iter(pairs(self:in_module(path))):each(add)
      sure = true
    end
    -- (Rust: only `use a::*` brings in a module that is not found by now)
    local none = self.pack.dir_package
      or idx.files[file].lang == 'rust'
        and (loc.sym.ns == 'macro' or not vim.iter(idx.files[file].imports):any(function(import)
          return not import.name
        end))
    if not next(found) and not none then
      vim.iter(pairs(self:called(recv, file, path))):each(add)
    end
    if next(found) then
      return 'bound', found
    elseif sure then
      return 'doubt'
    end
    -- defined nowhere in the project: a standard library, or in C a variable that a macro declares
    if
      self:named(recv) and (not root or self:named(root, 'export'))
      or idx.files[file].lang == 'c'
      or occ.dot and idx.files[file].lang == 'cpp'
    then
      return 'weak'
    elseif root and idx.owners[root] then
      return 'doubt' -- `vim.a.name`, and the project sets something on `vim`
    end
    return 'none', 'free\0' .. (path or recv)
  elseif occ.self then -- `name()`, a method of the classes around it or an imported one (Java)
    local kind, res = self:free(loc)
    if kind == 'bound' then
      return kind, res
    end
    for i, import in ipairs(idx.files[file].imports) do
      if import.name == self.name then
        local places, ext = locate(idx, file, i)
        if ext then
          return 'none', import_id(i, self.name)
        end
        for _, place in ipairs(places) do
          add(self:at(place))
        end
      end
    end
    if next(found) then
      return 'bound', found
    end
    return 'doubt'
  end
  return 'weak'
end

--- Like `resolve`, asked once per file and way of reaching the name.
function Links:bind(loc)
  local occ = loc.occ
  local key = table.concat({
    loc.file,
    loc.vis,
    occ.at or '',
    occ.own or '',
    loc.recv or '',
    occ.self or '',
    occ.imp or '',
    occ.lex and 'x' or '',
    occ.ns or loc.sym.ns or '',
    occ.deep and (self.pack.this and occ.row .. ':' .. occ.col or 'd') or '',
    table.concat(occ.via or {}, ','),
    table.concat(loc.vis ~= 'member' and loc.sym.imports or {}, ','),
    self.spaced
        and self.idx.files[loc.file].lang == 'cpp'
        and spaces.way(self.idx, loc.file, loc.name, occ, loc.vis).key
      or '',
  }, '\0')
  local hit = self.memo[key]
  if not hit then
    hit = { self:resolve(loc) }
    self.memo[key] = hit
  end
  return hit[1], hit[2]
end

--- Whether two sets have something in common.
local function meet(a, b)
  for key in pairs(a) do
    if b[key] then
      return true
    end
  end
  return false
end

--- Whether a group is a plain method, which nobody sets, however often it is defined.
local function is_method(group)
  return not group.setter
    and vim.iter(group.defs):all(function(def)
      return is_function(def.kind)
    end)
end

--- Whether one of `groups` may be the same member as one of `targets`: either is set through a variable of
--- unknown type.
local function maybe_same(groups, targets)
  for group in pairs(groups) do
    for target in pairs(group.member and targets or {}) do
      if
        target.member
        and (group.set and not is_method(target) or target.set and not is_method(group))
      then
        return true
      end
    end
  end
  return false
end

--- Whether a use bound to `groups` may be the method a base class has: in JavaScript `B.m()` is the static one,
--- `this.m()` and `super.m()` can be either.
local function is_mixed(loc, groups)
  local mixed = next(groups).mixed
  return mixed == 'instance' or mixed == 'static' and loc.occ.at == 'own'
end

--- Whether `loc` is a keyword argument for the constructor of a class, `x` in `C(x=1)`: a parameter there, whatever
--- the attribute is called (Python).
---@param loc tsl.Location
---@return boolean
function Links:sets_parameter(loc)
  if loc.def or loc.kind ~= 'argument' then
    return false
  end
  local idx, key = self.idx, 'argument\0' .. loc.file .. '\0' .. loc.recv
  if self.memo[key] == nil then
    local places = entity(idx, loc.file, loc.recv)
    if #places == 0 then -- `mod.C(x=1)`: any class of that name
      places = vim.tbl_map(function(path)
        return { file = path, name = loc.recv }
      end, vim.tbl_keys(idx.names[loc.recv] or {}))
    end
    self.memo[key] = vim.iter(places):any(function(place)
      return place.name
        and vim
          .iter((M.lineage(idx, place.file, place.name, idx.files[place.file].bases)))
          :any(function(class)
            return vim.iter({ '__init__', '__new__' }):any(function(name)
              return vim.iter(index.at(idx, class.file, name) or {}):any(function(sym)
                return vim.iter(sym.defs):any(function(def)
                  return def.recv == class.name
                end)
              end)
            end)
          end)
    end)
  end
  return self.memo[key]
end

--- Narrow same-named candidates down to the ones that are the origin's symbol.
---@param all tsl.Location[] every occurrence of the name
---@param start tsl.Location the origin, an element of `all`
---@param idx tsl.Index
---@param pack tsl.Pack
---@param overrides? boolean take methods that override each other for one
---@return tsl.Location[], tsl.Links
local function narrow(all, start, idx, pack, overrides)
  local links = Links.new(idx, start.name, all, pack)
  if overrides then
    links:join_overrides()
  end
  local id ---@type string? the origin is foreign: what it is
  if real_def(start) then
    links.targets = { [root_of(start.group)] = true }
  else
    local how, res = links:bind(start)
    if how == 'none' then
      links.targets, id = {}, res --[[@as string]]
    elseif how == 'bound' then
      links.targets, links.unsure = res, is_mixed(start, res) and 'doubt' or nil
    elseif start.occ.loose then
      links.targets, id = {}, '' -- `x['name']` of an unknown `x`: any string at all
    else
      local fits, count, unlikely = links:fitting(start, how, true)
      links.library = how == 'weak'
        and idx.files[start.file].lang == 'rust'
        and links:builtin(start)
      unlikely = unlikely or how == 'weak' and links:builtin(start)
      links.targets, links.possible, links.unsure = fits, count, unlikely and 'doubt' or how
    end
    links.unsure = links:sets_parameter(start) and 'doubt' or links.unsure
  end
  local nothing = next(links.targets) == nil and not id -- no definition anywhere: all there is

  local out = {}
  for _, loc in ipairs(all) do
    local keep
    if real_def(loc) then
      local group = root_of(loc.group)
      keep = links.targets[group]
      loc.weak = links.unsure and next(links.targets, next(links.targets)) ~= nil or nil
      if not keep and maybe_same({ [group] = true }, links.targets) then
        keep, loc.weak = true, 'set'
      end
    else
      local how, res = links:bind(loc)
      if how == 'none' then
        keep = id == res
      elseif how == 'bound' then
        keep = meet(res, links.targets)
        loc.weak = (next(res, next(res)) ~= nil or is_mixed(loc, res)) or nil
        if not keep and maybe_same(res, links.targets) then
          keep, loc.weak = true, 'set'
        end
      else
        local fits, count, unlikely = links:fitting(loc, how)
        if count == 0 and how == 'doubt' and pack.dir_package then
          -- Go `M{Name: 1}` where nothing has a field `Name`: the constant, if M is a map
          local top = links.groups[home(idx, loc.file) .. '\1']
          fits = top and { [top] = true } or fits
        end
        keep = nothing
          or meet(fits, links.targets)
          or start.occ.loose
            and loc.file == start.file
            and loc.occ.own ~= nil
            and loc.occ.own == start.occ.own
        loc.weak = (how == 'doubt' or res or count > 1 or unlikely or loc.occ.loose) and true or nil
        loc.builtin = not loc.weak and links:builtin(loc) or nil
        loc.weak = loc.weak or loc.builtin
      end
      loc.weak = loc.weak or keep and links:sets_parameter(loc) or nil
    end
    if keep then
      out[#out + 1] = loc
    end
  end
  return out, links
end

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

--- Namespaces of two symbols: `module` and `import` hold the plain names of a file as others see them,
--- and C has struct tags where C++ has none.
local function same_ns(a, b, same_lang)
  a, b = a ~= 'module' and a ~= 'import' and a or nil, b ~= 'module' and b ~= 'import' and b or nil
  return a == b or not same_lang and (a == nil or b == nil)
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
---@param overrides? boolean see `narrow`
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
          return (pack.qualified or (s.vis == 'member') == member or lang == 'cpp') -- (see `Links:spaceless`)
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
        and collect({}, pos.file, nil, index.at(idx, pos.file, pos.name) or {}, function(o)
          return o.row == pos[1] and o.col == pos[2]
        end)[1]
      local locs, links = nil, nil
      if from then
        locs, links = link(idx, from, entry.lang, defs_only)
      end
      if not locs then
        return cb(nil)
      end
      cb(
        setmetatable({ sym = from.sym }, { __index = from.occ }),
        entry,
        sorted(locs, pos.file),
        idx,
        links
      )
    end)
  end
  if index.undecided(bufnr) then
    return index.update(index.root(bufnr) --[[@as string]], function()
      linked(bufnr, pos, cb, defs_only, rename, pos.name and known or nil)
    end)
  end
  local occ, analysis = nil, known
  if pos.name then -- (`analysis:at` knows only what stands in the function that is typed in)
    local from = collect(
      {},
      '',
      bufnr,
      vim.tbl_filter(function(sym)
        return sym.name == pos.name
      end, assert(known).symbols),
      function(o)
        return o.row == pos[1] and o.col == pos[2]
      end
    )[1]
    occ = from and setmetatable({ sym = from.sym }, { __index = from.occ }) or nil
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
---@param all? boolean see `M.definition`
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
    ipairs(langs.group(idx.files[file].lang) == 'ecma' and M.read_lines(file, nil, 0, 1e7) or {})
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
        M.read_lines(at.file, at.bufnr, at.row, math.min(at.row + 2, at.range[2])),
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
    local line = exported and own and M.read_lines(at.file, at.bufnr, at.row, at.row)[1] or ''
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

--- The text of a file as it is in the editor, when the word `needle` occurs in it at all.
---@param file string
---@param needle string
---@param bufnr? integer
---@return string?
function text_of(file, needle, bufnr)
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
    text = table.concat(M.read_lines(file, bufnr, 0, 1e7), '\n')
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

--- The function of the same file that a field of Lua is set to by its name: `{ get = get }`, `M.get = get`.
---@param idx tsl.Index
---@param loc tsl.Location the field
---@return tsl.Location?
local function set_to(idx, loc)
  if idx.files[loc.file].lang ~= 'lua' or loc.vis ~= 'member' or loc.kind ~= 'field' then
    return nil
  end
  local lines = M.read_lines(loc.file, loc.bufnr, loc.row, loc.row + 1)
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
    local line = M.read_lines(loc.file, loc.bufnr, loc.row, loc.row)[1] or ''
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
    and collect({}, loc.file, loc.bufnr, index.at(idx, loc.file, tag) or {}, function(occ)
      return occ.row == loc.row and occ.col == col
    end)[1]
  local defs = vim.tbl_filter(function(def)
    return not tag_of(idx, def) -- C++ has both under one name
  end, (split_defs(from and link(idx, from, idx.files[loc.file].lang, true))))
  defs = from and nearest(idx, loc.file, from.sym, defs, defs) or {}
  return nearest(idx, file, from and from.sym, defs, defs)
end

--- The name node of a location, in a syntax tree of the text up to there or to the end of the declaration.
---@param loc tsl.Location
---@param lang string
---@return TSNode? name
---@return string text
local function name_node(loc, lang)
  local lines = M.read_lines(loc.file, loc.bufnr, 0, loc.range and loc.range[2] or loc.row)
  local text = table.concat(lines, '\n') .. '\n'
  local root = locals.parse(text, lang)
  return root:named_descendant_for_range(loc.row, loc.col, loc.row, loc.end_col), text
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
  while node and node:type() ~= 'call' do
    node = node:parent()
  end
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
        for _, class in ipairs((M.lineage(idx, loc.file, loc.name, idx.files[loc.file].bases))) do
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
  local lines = M.read_lines(def.file, def.bufnr, 0, 1e7)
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

--- Whether a symbol has no name of its own: an operator of C++, `self` in Rust, `constructor` in JavaScript.
---@param sym tsl.Symbol
---@param lang string
local function is_fixed(sym, lang)
  return langs.is_operator(sym.name)
    or lang == 'rust' and sym.vis == 'local' and sym.name == 'self'
    or langs.group(lang) == 'ecma' and sym.vis == 'member' and sym.name == 'constructor'
end

--- The name under `pos`, if it is something rename can handle.
---@param bufnr integer
---@param pos integer[]
---@return tsl.Location?
function M.prepare_rename(bufnr, pos)
  local occ, analysis = origin(bufnr, pos)
  return occ
      and analysis
      and not is_fixed(occ.sym, analysis.lang)
      and collect({}, index.path(bufnr), bufnr, { occ.sym }, function(o)
        return o == occ
      end)[1]
    or nil
end

--- Whether position `row`, `col` lies in the scope of `sym`; names of the whole file are everywhere.
local function in_scope(sym, row, col)
  local s = sym.scope
  return not s
    or (row > s[1] or row == s[1] and col >= s[2]) and (row < s[3] or row == s[3] and col <= s[4])
end

--- Whether giving the occurrences at `locs` (of `sym`) the name `new_name` makes one of them, or a use
--- of that name, mean something else.
---@param analysis tsl.Analysis of the file `locs` are in
---@param locs tsl.Location[]
---@param sym tsl.Symbol?
---@param new_name string
---@param of_class? boolean whether `locs` are a member of a class, which hides what a namespace has (C++)
---@return boolean
local function captures(analysis, locs, sym, new_name, of_class)
  local scope = sym and sym.scope
  for _, occ in ipairs(analysis.occs) do
    for _, loc in ipairs(occ.given and occ.given[new_name] and locs or {}) do
      if loc.row == occ.row and loc.col == occ.col then
        return true -- `println!("{x} {y}", y = 1)`: `{x}` would become the argument
      end
    end
  end
  local bare = analysis.lang == 'zig' or analysis.lang == 'cpp' -- a container's names hide or clash with those around it
  for _, other in ipairs(analysis.symbols) do
    for _, def in
      ipairs(
        bare and other.name == new_name and other.vis == 'member' and not scope and other.defs or {}
      )
    do
      for _, owner in
        ipairs(
          (analysis.lang ~= 'zig' or (def.kind or other.kind) ~= 'field') and analysis.symbols or {}
        )
      do
        for _, at in ipairs(owner.name == def.recv and owner.defs or {}) do
          local body = at.range
            and at.cols
            and { scope = { at.range[1], at.cols[1], at.range[2], at.cols[2] } }
          local hides = analysis.lang == 'cpp'
            and (
              of_class and (at.kind or owner.kind) == 'namespace'
              or body
                and vim.iter(locs):any(function(loc)
                  return loc.def
                    and in_scope(body, loc.row, loc.col)
                    and not (loc.row == at.row and loc.col == at.col)
                end)
            )
          if
            body
            and not hides
            and in_scope(body, def.row, def.col)
            and vim.iter(locs):any(function(loc)
              return not loc.def and in_scope(body, loc.row, loc.col)
            end)
          then
            return true
          end
        end
      end
    end
    if other.name == new_name and (not other.ns or other.ns == (sym and sym.ns)) then
      local inner = other.scope
        and not (scope and scope[1] == other.scope[1] and scope[2] == other.scope[2])
        and in_scope(sym or {}, other.scope[1], other.scope[2])
      for _, list in ipairs({ other.defs, other.refs }) do
        for _, occ in ipairs(list) do
          -- the new name takes over uses of the old holder of that name
          if
            not inner
            and (other.vis ~= 'member' or occ.lex)
            and in_scope(sym or {}, occ.row, occ.col)
          then
            return true
          end
        end
      end
      for _, loc in ipairs(locs) do
        if
          inner
          and other.vis ~= 'member'
          and #other.defs > 0
          and in_scope(other, loc.row, loc.col)
        then
          return true
        end
      end
    end
  end
  return false
end

-- C code, with a space for each string, character and comment.
local CODE
do
  local P, S = vim.lpeg.P, vim.lpeg.S
  local function quoted(q)
    return P(q) * (P('\\') * 1 + (1 - S(q .. '\\\n'))) ^ 0 * q
  end
  local comment = P('//') * (1 - P('\n')) ^ 0 + P('/*') * (1 - P('*/')) ^ 0 * '*/'
  CODE = vim.lpeg.Cs(((quoted('"') + quoted("'") + comment) / ' ' + 1) ^ 0)
end

--- How many words in the bodies of macros may mean `sym`: the parser does not read those.
-- ponytail: reads every C and C++ file of the project, on the main loop
---@param idx tsl.Index?
---@param file string the file `sym` is in
---@param bufnr integer
---@param sym tsl.Symbol
---@return integer
local function in_macros(idx, file, bufnr, sym)
  local count, word = 0, '%f[%w_]' .. vim.pesc(sym.name) .. '%f[^%w_]'
  local function look(text, own)
    text = text:gsub('\\\r?\n', ' ')
    if not text:find('#[ \t]*define[^\n]*' .. word) then
      return
    end
    for def in CODE:match(text):gmatch('#[ \t]*define[ \t]+([^\n]*)') do
      local params = def:match('^[%w_]+(%b())') or ''
      local body = def:gsub('^[%w_]+', ''):sub(#params + 1)
      for at in (own or not params:find(word)) and body:gmatch('()' .. word) or function() end do
        local before = body:sub(math.max(at - 9, 1), at - 1)
        -- (behind a dot or arrow stands a member)
        local other = sym.vis ~= 'member' and (before:find('%->%s*$') or before:find('%.%s*$'))
        count = count + (other and 0 or 1)
      end
    end
  end
  local scope = sym.kind == 'parameter' and sym.scope
  local lines = scope
      and M.read_lines(file, bufnr, scope[1], scope[4] == 0 and scope[3] - 1 or scope[3])
    or {}
  if (lines[1] or ''):find('^%s*#') then -- the parameter of a macro
    look(table.concat(lines, '\n'), true)
    return count
  end
  for path in pairs(idx and idx.files or { [file] = true }) do
    local text = (path == file or langs.group(idx.files[path].lang) == 'c')
      and text_of(path, sym.name, path == file and bufnr or nil)
    if text then
      look(text)
    end
  end
  return count
end

--- How many words may mean `sym` in what C files include that is no file of the index: `#include "table.def"`.
---@param idx tsl.Index
---@param sym tsl.Symbol
---@return integer
local function in_fragments(idx, sym)
  local seen, count = {}, 0
  for file, entry in pairs(langs.is_operator(sym.name) and {} or idx.files) do
    for _, import in ipairs(langs.group(entry.lang) == 'c' and entry.imports or {}) do
      local path = import.path
      if
        not import.angled
        and path:find('%.%w+$')
        and not path:find('%.[hH][%w+]*$')
        and not next((index.resolve(idx, file, path)))
      then
        for _, dir in ipairs({ vim.fs.dirname(file), idx.root or '' }) do
          local at = vim.fs.normalize(dir .. '/' .. path)
          if seen[at] == nil then
            seen[at] = vim.uv.fs_stat(at) ~= nil
            local text = seen[at] and text_of(at, sym.name)
            count = count
              + (
                text and select(2, CODE:match(text):gsub('%f[%w_]' .. sym.name .. '%f[^%w_]', ''))
                or 0
              )
          end
          if seen[at] then
            break
          end
        end
      end
    end
  end
  return count
end

--- Definitions a rename leaves behind that may have to change with it: overridden and overriding
--- methods, members of tables nobody named and, when uses were left alone, what those may mean.
---@param links tsl.Links
---@param weak boolean
---@return integer count, integer overrides how many of them override what is renamed, or the other way round
local function left_behind(links, weak)
  local idx = links.idx
  --- What the base class `base` may be. A path that leads nowhere (`pkg.mod.B`, `f().B`, or `ns::B` with
  --- a macro that opens `ns`) counts as every class of its last name: good enough to warn, not to edit.
  local function base_places(file, base)
    local places, external = entity(idx, file, base)
    local last = base:match('%.([^.]*)$')
    if #places == 0 and not external and last then
      return vim.tbl_map(function(path)
        return { file = path, name = last }
      end, vim.tbl_keys(vim.tbl_extend('keep', idx.names[last] or {}, idx.owners[last] or {})))
    end
    return places
  end
  --- The owner, the classes it is based on, and those they are based on.
  local function ancestors(file, owner, seen)
    local key = home(idx, file) .. '\0' .. owner
    if not seen[key] then
      seen[key] = true
      for _, base in ipairs(idx.files[file].bases and idx.files[file].bases[owner] or {}) do
        for _, place in ipairs(base_places(file, base)) do
          if place.name then
            ancestors(place.file, place.name, seen)
          end
          -- a default import is the class the module exports
          for name in pairs(not place.name and idx.files[place.file].exports or {}) do
            ancestors(place.file, name, seen)
          end
        end
      end
    end
    return seen
  end
  local function anonymous(group)
    return not group.owner
      or group.owner == ''
      or group.owner:find('^@') ~= nil and not idx.files[group.file].bases[group.owner]
  end
  local function has_bases(group)
    return idx.files[group.file].bases[group.owner] ~= nil
  end
  --- Whether both are tables under the same key of tables without a name: `{ env = { PATH = 1 } }` in two files (Lua).
  local function same_key(a, b)
    if a.owner ~= b.owner or a.file == b.file or idx.files[a.file].lang ~= 'lua' then
      return false
    end
    local key, other = defined(idx, a.file, a.owner), defined(idx, b.file, b.owner)
    return key ~= nil and other ~= nil and key.vis == 'member' and other.vis == 'member'
  end
  local above = {}
  local function related(a, b)
    if (a.decl or b.decl) and not has_bases(a) and not has_bases(b) then
      return true -- interfaces are implemented without a word about it (Go)
    end
    for _, group in ipairs({ a, b }) do
      above[group] = above[group] or ancestors(group.file, group.owner, {})
    end
    for key in pairs(above[a]) do
      if above[b][key] and links.groups[key] then
        return true
      end
    end
    return false
  end

  local count, overrides, targets = 0, 0, {}
  for target in pairs(links.targets) do
    vim.list_extend(targets, target.member and (target.family or { target }) or {})
  end
  for _, group in pairs(links.groups) do
    local left, kin = false, false
    for _, target in ipairs(group.member and not links.targets[root_of(group)] and targets or {}) do
      -- (`e.name = v` on a local `e` of unknown type)
      local open = anonymous(group)
        or anonymous(target)
        or group.loose
        or target.loose
        or same_key(group, target)
      -- (`int NS::d::f() {}`, with a macro for the namespace)
      left = left
        or target.space and not group.space and target.space:match('[^:]*$') == group.owner
      if target.space == group.space then -- (what is in another namespace is something else)
        kin = not open and related(target, group)
        left = left or weak or open or kin
      end
      if kin then
        break
      end
    end
    count = count + (left and #group.defs or 0)
    overrides = overrides + (kin and #group.defs or 0)
  end
  local foreign = links:foreign()
  return count + foreign, overrides + foreign
end

--- Whether `locs` have their name from `export { a as name } from './m'`.
---@param idx tsl.Index
---@param locs tsl.Location[]
local function renamed_export(idx, locs)
  return vim.iter(locs):any(function(loc)
    return loc.sym.ns == 'module'
      and vim.iter(idx.files[loc.file].imports):any(function(import)
        return import.as == loc.name and import.item ~= loc.name
      end)
  end)
end

--- Whether other packages see a name (Go).
local function is_exported(name)
  local first = vim.fn.strcharpart(name, 0, 1)
  return vim.fn.tolower(first) ~= first
end

--- How many files of related languages have no usable parser.
---@param idx tsl.Index
---@param lang string
local function unread_of(idx, lang)
  local unread = 0
  for other, count in pairs(idx.unread or {}) do
    unread = unread + (langs.group(other) == langs.group(lang) and count or 0)
  end
  return unread
end

--- How many keyword arguments (`f(size=1)` in Python) may mean the parameter `sym` though nothing links
--- them to it: those in calls that name its function or, for a constructor, its class.
---@param idx tsl.Index
---@param analysis tsl.Analysis of the file `sym` is in
---@param sym tsl.Symbol
---@return integer
local function keyword_arguments(idx, analysis, sym)
  local at, count = sym.scope or { 0, 0 }, 0
  local fn = vim.iter(analysis.occs):find(function(occ) -- the first name in `def f(size)`
    return occ.row == at[1] and occ.col >= at[2]
  end)
  local name = fn and fn.def and fn.sym.kind ~= 'parameter' and fn.sym.name
  local new = name == '__init__' or name == '__new__'
  name = new and (fn.recv or ''):match('[^.]*$') or name
  for path, syms in index.each(idx, name and sym.name or '') do
    for _, other in ipairs(idx.files[path].lang == analysis.lang and syms or {}) do
      for _, ref in
        ipairs(
          (other.ns == 'argument' or new and other.vis == 'member' and not other.ns) and other.refs
            or {}
        )
      do
        count = count + (ref.recv == name and ref.at ~= 'own' and 1 or 0) -- ('own': `self.size`)
      end
    end
  end
  return count
end

--- How often the parameter `sym` stands in the other overloads of its function, and in those that the stub of the
--- module, or the module of the stub, has of it (Python).
---@param idx tsl.Index
---@param file string the file `sym` is in
---@param analysis tsl.Analysis of that file
---@param sym tsl.Symbol
---@return integer
local function overload_parameters(idx, file, analysis, sym)
  --- The function that has the parameter `param`.
  local function owner(from, param)
    local at = param.scope
    return at
      and vim.iter(from.occs):find(function(occ)
        return occ.row == at[1] and occ.col >= at[2]
      end)
  end
  local fn, count = owner(analysis, sym), 0
  local twin = file:match('^(.*%.py)i$') or file .. 'i'
  for _, other in
    ipairs(
      fn
          and fn.def
          and fn.sym.kind ~= 'parameter'
          and { analysis, idx.files[twin] and analysis_of(idx, twin, sym.name) }
        or {}
    )
  do
    for _, param in ipairs(other.symbols) do
      local of = param ~= sym
        and param.name == sym.name
        and param.kind == 'parameter'
        and owner(other, param)
      if
        of
        and of.def
        and of.sym.name == fn.sym.name
        and of.recv == fn.recv
        and of.sym.kind == fn.sym.kind
      then
        count = count + #param.defs + #param.refs
      end
    end
  end
  return count
end

--- Whether pytest gives what a function returns to every parameter called like it (`@pytest.fixture`).
---@param loc tsl.Location its definition
---@return boolean
local function is_fixture(loc)
  local name, text = name_node(loc, 'python')
  local decorated = name and name:parent() and name:parent():parent()
  return decorated ~= nil
    and decorated:type() == 'decorated_definition'
    and vim.iter(decorated:iter_children()):any(function(child)
      return child:type() == 'decorator'
        and vim.treesitter.get_node_text(child, text):find('^@[%w_.]*fixture%f[^%w_]') ~= nil
    end)
end

--- How many uses pytest links to `sym` though nothing in the code does: the parameters that get a fixture, or the
--- fixture that a parameter gets.
---@param idx tsl.Index
---@param file string the file `sym` is in
---@param bufnr integer
---@param analysis tsl.Analysis of that file
---@param sym tsl.Symbol
---@return integer
local function fixture_uses(idx, file, bufnr, analysis, sym)
  local count = 0
  if sym.kind == 'parameter' then
    for path, syms in index.each(idx, sym.name, true) do
      local seen = path == file
        or vim.fs.basename(path) == 'conftest.py'
          and vim.startswith(file, vim.fs.dirname(path) .. '/')
      count = count
        + #vim.tbl_filter(
          is_fixture,
          seen and collect({}, path, path == file and bufnr or nil, syms, is_def) or {}
        )
    end
  elseif
    (sym.kind == 'function' or sym.kind == 'method')
    and vim.iter(collect({}, file, bufnr, { sym }, is_def)):any(is_fixture)
  then
    local folder = vim.fs.basename(file) == 'conftest.py' and vim.fs.dirname(file) .. '/'
    for path, entry in pairs(idx.files) do
      local near = path == file
        or folder and entry.lang == 'python' and vim.startswith(path, folder)
      local other = near and (path == file and analysis or analysis_of(idx, path, sym.name))
      for _, s in ipairs(other and other.symbols or {}) do
        count = count + (s.name == sym.name and s.kind == 'parameter' and #s.defs + #s.refs or 0)
      end
    end
  end
  return count
end

--- Where the comment above the function has a parameter: `---@param name string` right above it in Lua, JSDoc.
---@param file string
---@param bufnr integer
---@param sym tsl.Symbol
---@param lang string
---@return tsl.Location[]
local function documented(file, bufnr, sym, lang)
  local out, row = {}, sym.scope[1] - 1
  local function add(at, col)
    out[#out + 1] = {
      file = file,
      bufnr = bufnr,
      row = at,
      col = col,
      end_col = col + #sym.name,
      name = sym.name,
      kind = sym.kind,
      vis = sym.vis,
      sym = sym,
    }
  end
  local pack, def = langs.get(lang), sym.defs[1]
  if pack.documented and def then
    local range = { def.row, def.col, def.row, def.end_col }
    local tree = locals.parser(bufnr):language_for_range(range):tree_for_range(range)
    local node = tree and tree:root():named_descendant_for_range(unpack(range))
    for _, at in ipairs(node and pack.documented(node, bufnr) or {}) do
      add(at[1], at[2])
    end
    return out
  end
  if
    M.read_lines(file, bufnr, row + 1, row + 1)[1]
      :sub(1, sym.scope[2])
      :find('%f[%w_]function%f[^%w_]')
  then
    return out -- the comment is about the function around this one
  end
  local line = row >= 0 and M.read_lines(file, bufnr, row, row)[1] or ''
  while line:find('^%s*%-%-') do
    local col = line:match('^%s*%-%-%-%s?@param%s+()' .. sym.name .. '%f[^%w_]')
    if col then
      add(row, col - 1)
    end
    row = row - 1
    line = row >= 0 and M.read_lines(file, bufnr, row, row)[1] or ''
  end
  return out
end

--- How often the global `name` of Lua is reached through the table of all globals (`_G.name`) where that is not known
--- to be the same, as the file has a local of that name, and in files that set it as well.
---@param links tsl.Links
---@param member boolean the other way round: how often without
---@return integer
local function through_globals(links, member)
  local idx, count = links.idx, 0
  for path, syms in index.each(idx, links.name) do
    local own = links.groups[path .. '\1']
    local other = not member and own and not links.targets[root_of(own)]
    for _, s in ipairs(idx.files[path].lang == 'lua' and syms or {}) do
      for _, occ in
        ipairs(
          (s.vis == 'member') ~= member and vim.list_extend(vim.list_slice(s.defs), s.refs) or {}
        )
      do
        count = count + ((member or occ.recv == '_G') and 1 or 0)
      end
      count = count + (other and s.vis == 'export' and #s.defs + #s.refs or 0)
    end
  end
  return count
end

-- The old and new name of each rename that left overrides behind: these may get the new name as well, though
-- the class they are based on has it by then.
local half_renamed = {} ---@type table<string, true>

--- The places to edit to rename the symbol under `pos`, or the reason it cannot be renamed.
--- `skipped` counts occurrences left alone because they might belong to another definition, and
--- other definitions that may have to be renamed as well,
--- `unread` the files that may use the symbol but have no usable parser, `overrides` how many of the
--- skipped are methods that may override the symbol or be overridden by it, `macros` how many stand in
--- the body of a `#define`.
---@param bufnr integer
---@param pos integer[]
---@param new_name string
---@param cb fun(err: string?, locs: tsl.Location[]?, skipped: integer?, unread: integer?, overrides: integer?, file: string?, macros: integer?)
---  `file`: the file that has to get the new name as well, that of a public Java class
function M.rename(bufnr, pos, new_name, cb)
  local tick = api.nvim_buf_get_changedtick(bufnr)
  linked(bufnr, pos, function(occ, analysis, locs, idx, links)
    if not api.nvim_buf_is_valid(bufnr) or api.nvim_buf_get_changedtick(bufnr) ~= tick then
      return cb('the buffer changed, rename cancelled')
    end
    if not occ or not analysis or not locs or is_fixed(occ.sym, analysis.lang) then
      return cb('No symbol under the cursor')
    end
    local sym, pack = occ.sym, langs.get(analysis.lang)
    local by_type = pack.group == 'ecma' or analysis.lang == 'rust'
    if new_name == sym.name then
      return cb('That is already its name')
    end
    if
      not langs.is_name(pack, new_name)
      or (new_name:sub(1, 1) == '#') ~= (sym.name:sub(1, 1) == '#')
    then
      return cb(('"%s" is not a valid name'):format(new_name))
    end
    if langs.is_keyword(pack, new_name) then
      return cb(('"%s" is a reserved word'):format(new_name))
    end

    -- `declare global { interface Window { mine: string } }` adds to a type of the browser
    -- (one at the top of a module is its own)
    -- ponytail: by name; `interface Element` counts only in a `.d.ts`, since a namespace may well have one of its own
    local page = langs.group(analysis.lang) == 'ecma'
        and (sym.name == 'Window' or sym.name:find('^HTML%w*Element'))
        and '%.tsx?$'
      or langs.group(analysis.lang) == 'ecma'
        and vim.tbl_contains({ 'Document', 'Element', 'Event', 'Node' }, sym.name)
        and '%.d%.ts$'
    if
      page
      and vim.iter(locs):any(function(loc)
        return loc.occ.def
          and (loc.occ.kind or loc.sym.kind) == 'interface'
          and loc.vis ~= 'file'
          and not loc.sym.module
          and loc.file:find(page) ~= nil
      end)
    then
      return cb(('"%s" is a type of the browser; not renaming'):format(sym.name))
    end

    local file = index.path(bufnr)
    local made_up = sym.imports ~= nil
      and (sym.vis == 'extern' or not vim.iter(sym.defs):any(real))
      and vim.iter(sym.imports):all(function(i)
        return analysis.imports[i].alias == true
      end)
    local outside, home_file, home_sym = {}, file, sym
    local passed = analysis.lang == 'zig'
        and links
        and next(links.targets) == nil
        and passed_on(idx, file, occ, sym.name)
      or {}
    if #passed == 1 then -- one given to an import in another file
      made_up, home_file, home_sym = true, passed[1].file, passed[1].sym
    end
    if made_up then -- a name given to an import in this file
      locs, links =
        sorted(collect({}, home_file, home_file == file and bufnr or nil, { home_sym }), file), nil
    end
    if made_up and analysis.lang == 'zig' then -- what others see is `root.name` only
      for path, syms in index.each(idx or { names = {} }, sym.name) do
        collect(locs, path, path == file and bufnr or nil, syms, function(o)
          return not o.def
            and vim.iter(passed_on(idx, path, o, sym.name)):any(function(loc)
              return loc.file == home_file
                and loc.row == home_sym.defs[1].row
                and loc.col == home_sym.defs[1].col
            end)
        end)
      end
    elseif made_up then
      for path, syms in index.each(idx or { names = {} }, sym.name) do -- files that import it from here
        collect(outside, path, nil, path ~= file and syms or {}, function(o)
          return vim
            .iter(o.imp and { o.imp } or o.at == 'imp' and o.via or {})
            :any(function(i) -- (`root.name`)
              return index.resolve(idx, path, idx.files[path].imports[i].path)[file] ~= nil
            end)
        end)
      end
    elseif
      links and next(links.targets) == nil and not renamed_export(idx, locs)
      or #sym.defs == 0 and not links
      or vim.iter(links and links.targets or {}):any(function(group)
        return group.foreign
      end)
    then
      return cb(('No definition of "%s" found; not renaming'):format(sym.name))
    elseif links and (links.possible or vim.tbl_count(links.targets)) > 1 then
      return cb(
        ('"%s" has %d possible definitions; rename it from its definition'):format(
          sym.name,
          links.possible or vim.tbl_count(links.targets)
        )
      )
    elseif
      links
      and links.unsure == 'doubt'
      and not vim.iter(locs):any(function(loc)
        return loc.file == index.path(bufnr)
          and loc.row == occ.row
          and loc.col == occ.col
          and loc.builtin
          and by_type
          and links:typed(loc)
      end)
    then
      return cb(
        ('It is not certain what "%s" is here; rename it from its definition'):format(sym.name)
      )
    end
    for _, group in pairs(links and links.groups or {}) do
      if group.split and links.targets[root_of(group)] then -- `try: import a / except ImportError: a = None`
        return cb(('"%s" is also the name of something imported; not renaming'):format(sym.name))
      end
      local class
      for _, loc in
        ipairs(
          group.member and not group.space and links.targets[root_of(group)] and group.defs or {}
        )
      do
        local path = spaces.class_of(idx, loc)
        if class and path and path ~= class then -- `a::O::m` and `b::O::m`, one group so far
          return cb(
            ('"%s" is in more than one class called "%s"; not renaming'):format(
              sym.name,
              group.owner
            )
          )
        end
        class = class or path
      end
    end

    local edits, skipped, by_file, counted, set = {}, #outside, {}, {}, 0
    local foreign = links ~= nil and links:foreign() > 0
    for _, loc in ipairs(locs) do
      counted[loc.occ] = true
      -- `x.m()` on something of unknown type: more likely what is outside of the project
      loc.weak = loc.weak or foreign and not real_def(loc) and links:bind(loc) ~= 'bound' or nil
      if loc.builtin and links and by_type and links:typed(loc) then
        loc.weak = nil
      end
      if loc.weak == 'set' then
        set = set + (loc.def and 0 or 1) -- the definitions: see left_behind
      elseif loc.weak then
        skipped = skipped + 1
      else
        edits[#edits + 1] = loc
        if loc.occ.short == 'key' then
          loc.text = ('%s: %s'):format(new_name, sym.name)
        elseif loc.occ.short then
          loc.text = ('%s: %s'):format(sym.name, new_name)
        end
        if loc.vis ~= 'member' or loc.occ.lex or loc.def then
          by_file[loc.file] = by_file[loc.file] or {}
          table.insert(by_file[loc.file], loc)
        end
      end
    end
    for _, loc in ipairs(links and edits or {}) do
      for _, ref in ipairs(loc.occ.imp and loc.sym.refs or {}) do
        if not counted[ref] and not ref.imp then -- `use a::x` of a function and a module: one lost its import
          counted[ref], skipped = true, skipped + 1
        end
      end
    end
    skipped = skipped + select(2, with_aliases(vim.list_slice(edits), idx, links))
    local left, overrides = 0, 0
    if links then
      left, overrides = left_behind(links, skipped > 0)
    end
    skipped = skipped + set + left
    if links and analysis.lang == 'lua' and (sym.vis ~= 'member' or occ.recv == '_G') then
      skipped = skipped + through_globals(links, sym.vis == 'member')
    end

    local owners = {} -- of the members that are renamed
    for key, group in pairs(links and links.groups or {}) do
      key = key:gsub('\3$', '')
      owners[key] = owners[key] or group.member and links.targets[root_of(group)]
    end
    for group in pairs(links and links.targets or {}) do
      for path, syms in index.each(idx, group.member and new_name or '') do
        for _, s in ipairs(syms) do
          for _, def in ipairs(s.vis == 'member' and same_ns(s.ns, sym.ns, true) and s.defs or {}) do
            local owner = def.own or def.recv or ''
            local space = links.spaced
              and idx.files[path].lang == 'cpp'
              and spaces.around(idx, path, new_name, def, def.kind or s.kind)
            if
              owner ~= ''
              and not (owner:find('^@') and analysis.lang == 'lua')
              and owners[home(idx, path) .. '\0' .. owner .. (space and '\2' .. space or '')]
            then -- (both: tables without a name)
              return cb(('"%s" already exists in %s'):format(new_name, def.recv))
            end
          end
        end
      end
      local kin = group.member
        and not half_renamed[sym.name .. '\0' .. new_name]
        and links:taken(new_name, sym.ns)
      if kin then
        return cb(('"%s" already exists in %s'):format(new_name, kin))
      end
      if not group.member then
        local shared = has_globals(pack) and not group.module
        for path, syms in index.each(idx, new_name) do
          for _, s in ipairs(syms) do
            local near = shared or home(idx, path) == home(idx, group.file or path)
            if
              s.vis == 'export'
              and near
              and langs.group(idx.files[path].lang) == langs.group(analysis.lang)
              and same_ns(s.ns, sym.ns, true)
            then
              return cb(
                ('"%s" already exists in %s'):format(new_name, vim.fn.fnamemodify(path, ':~:.'))
              )
            end
          end
        end
      end
    end
    local hidden = idx and pack.dir_package and is_exported(sym.name) and not is_exported(new_name)
    local def = hidden and vim.iter(edits):find(real_def)
    for _, loc in ipairs(def and edits or {}) do
      -- (a test may be a package of its own in the same directory)
      if loc.occ.at == 'imp' or home(idx, loc.file) ~= home(idx, def.file) then
        return cb(
          ('"%s" is not visible in %s, which uses it'):format(
            new_name,
            vim.fn.fnamemodify(loc.file, ':~:.')
          )
        )
      end
    end
    for _, loc in ipairs(idx and edits or {}) do -- another program may write while the index is brought up to date
      local e = idx.files[loc.file]
      if e.sec and index.stamp(loc.file) ~= ('%d.%d.%d'):format(e.sec, e.nsec, e.size) then
        return cb(
          ('%s has changed, rename cancelled: try again'):format(
            vim.fn.fnamemodify(loc.file, ':~:.')
          )
        )
      end
    end
    local of_class = analysis.lang == 'cpp'
      and vim.iter(links and links.targets or {}):any(function(group)
        return group.member
          and (group.owner or '') ~= ''
          and not group.space
          and not is_namespace(idx, group.file, group.owner)
      end)
    for path, list in pairs(by_file) do
      local here = path == file
      -- ponytail: each edited file with the new name in it is parsed once more, on the main loop
      local other = here and analysis or idx and analysis_of(idx, path, new_name)
      if other and captures(other, list, here and sym or nil, new_name, of_class) then
        return cb(
          ('"%s" is already used in the same scope%s'):format(
            new_name,
            here and '' or ' in ' .. vim.fn.fnamemodify(path, ':~:.')
          )
        )
      end
    end

    if analysis.lang == 'python' and sym.vis == 'local' and sym.kind == 'parameter' then
      return with_index(bufnr, analysis, function(all)
        cb(
          nil,
          edits,
          skipped
            + keyword_arguments(all, analysis, sym)
            + overload_parameters(all, file, analysis, sym)
            + fixture_uses(all, file, bufnr, analysis, sym),
          0
        )
      end, true)
    end
    skipped = skipped
      + (idx and analysis.lang == 'python' and fixture_uses(idx, file, bufnr, analysis, sym) or 0)
    if
      (analysis.lang == 'lua' or pack.documented)
      and sym.vis == 'local'
      and sym.kind == 'parameter'
    then
      vim.list_extend(edits, documented(file, bufnr, sym, analysis.lang))
    end
    local member = sym.vis == 'member'
      and not vim.iter(links and links.targets or {}):any(function(group)
        return not group.member -- (`m.Tree`, a class at the top of a module)
      end)
    local docs = {} ---@type table<string, tsl.Location> an edit of the name in each file that knows it
    for _, loc in ipairs(pack.in_docs and edits or {}) do
      local bare = loc.vis ~= 'member'
      if loc.vis ~= 'local' and not loc.sym.ns and (bare or member and not docs[loc.file]) then
        docs[loc.file] = loc
      end
    end
    for path, loc in pairs(docs) do
      local text = table.concat(M.read_lines(path, loc.bufnr, 0, 1e7), '\n')
      local places, more = pack.in_docs(
        text,
        idx and idx.files[path] and idx.files[path].lang or analysis.lang,
        sym.name,
        loc.vis == 'member'
      )
      skipped = skipped + more
      for _, at in ipairs(places) do
        edits[#edits + 1] = {
          file = path,
          bufnr = loc.bufnr,
          row = at[1],
          col = at[2],
          end_col = at[2] + #sym.name,
          name = sym.name,
          kind = sym.kind,
          vis = sym.vis,
          sym = sym,
        }
      end
    end
    local named = analysis.lang == 'java'
      and vim.iter(edits):find(function(loc)
        local public = loc.def
          and loc.vis == 'export'
          and vim.fs.basename(loc.file) == loc.name .. '.java'
        local name = public and name_node(loc, 'java')
        local modifiers = name and name:parent() and name:parent():child(0)
        return modifiers and modifiers:type() == 'modifiers' and langs.has(modifiers, 'public')
      end)
    local macros = langs.group(analysis.lang) == 'c' and in_macros(idx, file, bufnr, sym) or 0
    if overrides > 0 then
      half_renamed[sym.name .. '\0' .. new_name] = true
    end
    skipped = skipped + (idx and langs.group(analysis.lang) == 'c' and in_fragments(idx, sym) or 0)
    cb(
      nil,
      edits,
      skipped + macros,
      idx and unread_of(idx, analysis.lang) or 0,
      overrides,
      named and named.file,
      macros
    )
  end, false, true)
end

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
      return cb(
        ('%s is a symbolic link or not on disk; not renaming'):format(
          vim.fn.fnamemodify(old, ':~:.')
        )
      )
    elseif vim.uv.fs_lstat(new) or vim.fn.bufloaded(new) == 1 then
      return cb(('%s already exists'):format(vim.fn.fnamemodify(new, ':~:.')))
    elseif outdated(old) then -- the rename saves the buffer
      return cb(
        ('%s may have been changed on disk by another program: keep your text with :w!, or read the file again with :e!, then try again'):format(
          vim.fn.fnamemodify(old, ':~:.')
        )
      )
    end

    local res = move.edits(idx, { [old] = new })
    if #res.captured > 0 then
      return cb(
        ('"%s" is already imported, as something else, in %s'):format(
          new_name,
          vim.fn.fnamemodify(res.captured[1], ':~:.')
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
    pack_of(idx, file).merge_exports and vim.iter(defs):all(function(def)
      return def.decl
    end)
  then -- `class Base;` here, the class itself in an included file
    local places = Links.owner_places(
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
function M.lineage(idx, file, name, bases)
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
  idx.links = idx.links or {}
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

--- How many methods of the targets stand in the `impl` of a trait from outside of the project (Rust), or have an
--- `@Override` though no class or interface in it has the method (Java).
---@return integer
function Links:foreign()
  local count, idx = 0, self.idx
  local function overrides(loc)
    local text = loc.range
        and table.concat(M.read_lines(loc.file, loc.bufnr, loc.range[1], loc.row), '\n')
      or ''
    local types = text:find('@Override%f[^%w_]') and select(2, types_of(idx))(loc.file, loc.recv)
      or {}
    return #types > 0
      and not vim.iter(types):any(function(type)
        return vim.iter(pairs(reach(type, 'supers', {}))):any(function(super)
          return self.groups[home(idx, super.file) .. '\0' .. super.name] ~= nil
        end)
      end)
  end
  for _, group in pairs(self.groups) do
    for _, loc in ipairs(group.member and self.targets[root_of(group)] and group.defs or {}) do
      local own = idx.files[loc.file].bases[loc.recv]
      for _, impl in ipairs(own and own.impls or {}) do
        local here = in_scope(impl, loc.row, loc.col)
        count = count + (here and #select(2, types_of(idx))(loc.file, impl.trait) == 0 and 1 or 0)
      end
      count = count
        + (
          idx.files[loc.file].lang == 'java' and (loc.recv or '') ~= '' and overrides(loc) and 1 or 0
        )
    end
  end
  return count
end

--- The class based on one with a target, or the base of one, that has a member called `name` already: one of the
--- two would override or hide the other.
---@param name string
---@param ns? string see tsl.Occ
---@return string?
function Links:taken(name, ns)
  if self.pack.dir_package or name:find('^__') or name:find('^#') then -- see `join_overrides`
    return nil
  end
  local idx, supers, subs, kinds = self.idx, {}, {}, {}
  local _, resolve = types_of(idx)
  for _, group in pairs(self.groups) do
    local owned = group.member and (group.owner or '') ~= '' and self.targets[root_of(group)]
    for _, loc in ipairs(owned and group.defs or {}) do
      kinds[is_function(loc.kind)] = true
    end
    for _, type in ipairs(owned and resolve(group.file, group.owner) or {}) do
      reach(type, 'supers', supers)
      reach(type, 'subs', subs)
    end
  end
  for path, syms in index.each(idx, name) do
    local lang = idx.files[path].lang
    local apart = lang == 'java' or lang == 'rust' -- a field and a method may share a name
    for _, sym in ipairs(syms) do
      for _, def in ipairs(sym.vis == 'member' and same_ns(sym.ns, ns, true) and sym.defs or {}) do
        local clash = (def.recv or '') ~= ''
          and (not apart or kinds[is_function(def.kind or sym.kind)])
        for _, type in ipairs(clash and resolve(path, def.recv) or {}) do
          if subs[type] or supers[type] and not def.private then
            return def.recv
          end
        end
      end
    end
  end
end

--- Make one group of the methods that override or implement each other, so that a rename takes all of them.
--- None are joined when something outside of the project may define the method too, or a base is unclear.
function Links:join_overrides()
  local idx, pack, name = self.idx, self.pack, self.name
  -- `__init__` is everywhere, `__x` and `#x` belong to one class
  local own = name:find('^__') or name:find('^#')
  if next(self.by_home) == nil or own or (pack.object_members or {})[name] or pack.dir_package then
    return
  end
  local _, resolve = types_of(idx)
  local lang = idx.files[select(2, next(self.groups)).defs[1].file].lang
  local rust = lang == 'rust'
  local at = {} ---@type table<tsl.Type, table<tsl.Group, true>> the types that have the method
  local unclear, declares, virtual, static = {}, {}, {}, {}
  for _, group in pairs(self.groups) do
    local slots = {}
    for _, loc in
      ipairs(group.member and not group.private and (group.owner or '') ~= '' and group.defs or {})
    do
      local traits = rust and traits_around(idx, resolve, loc) or {}
      local method = loc.occ.virtual
      if method == nil then -- in Java and C++ a field overrides nothing
        method = is_function(loc.kind) or lang ~= 'java' and not pack.merge_exports
      end
      -- (one name can be both: `B.m()` and `b.m()` in JavaScript, overloads in C++ and Java)
      for _, type in
        ipairs(loc.occ.virtual == false and lang ~= 'java' and resolve(loc.file, loc.recv) or {})
      do
        static[type] = static[type] or {}
        static[type][root_of(group)] = true
      end
      for _, type in
        ipairs(
          method and (next(traits) and vim.tbl_keys(traits) or resolve(loc.file, loc.recv)) or {}
        )
      do
        slots[type] = true
        declares[type] = declares[type] or not next(traits)
        virtual[type] = virtual[type] or loc.occ.virtual
      end
    end
    for type in pairs(slots) do
      at[type] = at[type] or {}
      at[type][root_of(group)] = true
      unclear[type] = unclear[type] or next(slots, next(slots)) ~= nil
    end
  end
  for what, has in pairs(pack.group == 'ecma' and { static = static, instance = at } or {}) do
    local other = has == static and at or static
    for type, groups in pairs(has) do
      for group in
        pairs(not other[type] and meet(reach(type, 'supers', {}), other) and groups or {})
      do
        group.mixed = what
      end
    end
  end
  for type in pairs(pack.merge_exports and static or {}) do
    at[type] = virtual[type] and at[type] -- C++: `int B::m() {}` does not say that it is static
  end

  local all, families = {}, {}
  for type, groups in pairs(at) do
    unclear[type] = unclear[type]
      or not declares[type]
      or not rust and next(groups, next(groups)) ~= nil
    all[type] = true
    if not rust then -- a trait does not override the methods of its supertraits
      reach(type, 'subs', all)
    end
  end
  for type in pairs(all) do
    local chain = rust and { [type] = true } or reach(type, 'supers', { [type] = true })
    -- C++: two bases of a class have nothing to do with each other, unless it overrides both
    local linked_up = not pack.merge_exports or at[type]
    local whole
    for super in pairs(linked_up and chain or {}) do
      local virtually = not pack.merge_exports
        or meet(reach(super, 'supers', { [super] = true }), virtual)
      for group in pairs(virtually and at[super] or {}) do
        local family = families[group] or { groups = { [group] = true } }
        whole = whole or family
        for other in pairs(family ~= whole and family.groups or { [group] = true }) do
          whole.groups[other], families[other] = true, whole
        end
        whole.unsure = whole.unsure or family.unsure
      end
    end
    for super in pairs(whole and chain or {}) do
      whole.unsure = whole.unsure
        or unclear[super]
        or at[type] and static[super]
        or not rust and (super.open or (super.outer or {})[self.name])
    end
  end
  for group, whole in pairs(families) do
    if not whole.unsure and not whole.first then
      whole.first, group.family = group, vim.tbl_keys(whole.groups)
      for other in pairs(whole.groups) do
        other.joined = other ~= group and group or nil
      end
    end
  end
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
  idx.links = idx.links or {}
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
          local text = table.concat(M.read_lines(path, nil, 0, 1e7), '\n') .. '\n'
          parsed[path] = {
            file = path,
            text = text,
            root = locals.parse(text, entry.lang),
            entry = entry,
            analysis = {
              lang = entry.lang,
              imports = entry.imports,
              at = function(self, row, col)
                local node = self.root:named_descendant_for_range(row, col, row, col)
                for _, loc in
                  ipairs(
                    collect(
                      {},
                      path,
                      nil,
                      index.at(all, path, node and vim.treesitter.get_node_text(node, text)) or {},
                      function(o)
                        return o.row == row and o.col == col
                      end
                    )
                  )
                do
                  return setmetatable({ sym = loc.sym }, { __index = loc.occ })
                end
              end,
            },
          }
          parsed[path].analysis.root = parsed[path].root
        end
        sources[path] = parsed[path]
      elseif not sources[path] then
        local text = table.concat(M.read_lines(path, nil, 0, 1e7), '\n') .. '\n'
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
      local places, open = M.lineage(idx, type.file, type.name, idx.files[type.file].bases)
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
          vim.list_extend(places, (M.lineage(idx, path, name, entry.bases)))
        end
        for param, names in pairs(lang == 'rust' and entry.lang == lang and entry.bases or {}) do
          if names.impls and not names.at then -- `impl<T> Trait for T`
            for _, place in ipairs((M.lineage(idx, path, param, entry.bases))) do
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
        ipairs(known and self and M.lineage(idx, src.file, self, idx.files[src.file].bases) or {})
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
      all.links, all.resolved = all.links or {}, all.resolved or {}
      idx.links, idx.resolved = all.links, all.resolved
    end
    return run(idx)
  end
  with_index(bufnr, analysis, run)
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
---@param analysis? tsl.Analysis that of the buffer, when it is known
function M.bases(bufnr, loc, cb, analysis)
  analysis = analysis or locals.get(bufnr)
  if not analysis then
    return cb({})
  end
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
        local way = table.concat(
          {
            sym.name,
            sym.vis,
            sym.ns or '',
            occ.at or '',
            occ.own or '',
            occ.recv or '',
            occ.deep and (analysis.lang == 'zig' and occ.row .. ':' .. occ.col or 'd') or '',
            table.concat(occ.via or {}, ','),
          },
          '\0'
        )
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

--- Lines `first..last` (0-based, inclusive) of a file, from its buffer when loaded.
---@param file string
---@param bufnr integer?
---@param first integer
---@param last integer
---@return string[]
function M.read_lines(file, bufnr, first, last)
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
