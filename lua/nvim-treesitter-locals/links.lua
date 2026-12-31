-- Which definition each occurrence of a name is bound to.
--
-- Same-named definitions form groups: the top-level definitions of a file (of a directory for Go, of
-- the workspace for C), and the members of one owner in a file (`M` in `function M.get`). Groups
-- that define one thing in several files (a method declared in a header) are joined. A reference is
--   bound   the code says which group it means: it is used where that is visible, or it, or the
--           name it is reached through, was imported from there
--   weak    reached through a value of unknown type: any group of members may be meant
--   doubt   the same, but with a hint that it is none of them
--   none    something else: an external library, a module, a name nothing in the project defines

local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')
local spaces = require('nvim-treesitter-locals.spaces')
local locations = require('nvim-treesitter-locals.locations')
local places = require('nvim-treesitter-locals.places')

local module_name = index.module_name

local in_scope = locations.in_scope
local is_function = locations.is_function
local is_value = locations.is_value
local read_lines = locations.read_lines
local real = locations.real
local real_def = locations.real_def
local same_ns = locations.same_ns
local text_of = locations.text_of

local defined = places.defined
local entity = places.entity
local files_before = places.files_before
local find = places.find
local has_globals = places.has_globals
local home = places.home
local in_crate = places.in_crate
local included = places.included
local is_namespace = places.is_namespace
local is_type = places.is_type
local is_whole = places.is_whole
local lineage = places.lineage
local locate = places.locate
local named_before = places.named_before
local owner_places = places.owner_places
local owns = places.owns
local pack_of = places.pack_of
local passed_in = places.passed_in
local reach = places.reach
local required = places.required
local traits_around = places.traits_around
local types_of = places.types_of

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
Links.owner_places = owner_places

local function root_of(group)
  while group.joined do
    group = group.joined
  end
  return group
end

--- Make `a` part of `b`: they are only declared when both are.
local function join(a, b)
  a, b = root_of(a), root_of(b)
  if a ~= b then
    b.decl = a.decl and b.decl
    a.joined = b
  end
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
    local by_path = idx.names[self.name] or {}
    self.memo[key] = not self.forward
      and not sources[vim.fs.basename(file)]
      and not spaces.includes(idx, file).using[self.name]
      and not vim.iter(pairs(spaces.seen(idx, file))):any(function(path)
        return path ~= file and by_path[path] ~= nil
      end)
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
          if target and (not path or target.decl or group.decl) then
            join(group, target)
          end
        end
      end
    end
  end
  for key, group in pairs(self.groups) do -- a stub of Python, and the module next to it
    local file = group.file and group.file:match('^(.*%.py)i$')
    local target = file and self.groups[file .. key:sub(#group.file + 1)]
    if target then
      join(group, target)
    end
  end
  if self.spaced then
    self:join_spaces()
  end
  local shared = pack.merge_exports and self.groups['\1']
  for _, loc in ipairs(shared and shared.defs or {}) do
    for group in pairs(self:spaceless(loc.file)) do
      join(group, shared)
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
            if target then
              join(group, target)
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
      join(group, target)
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
  for _, line in ipairs(read_lines(loc.file, loc.bufnr, 0, loc.row)) do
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
    self.read, self.lines = loc.file, read_lines(loc.file, loc.bufnr, 0, 1e7)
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
  local definition = require('nvim-treesitter-locals.definition') -- (here: that file needs this one)
  definition.type_definition(-1, { loc.row, loc.col }, function(places)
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
          .iter((lineage(idx, place.file, place.name, idx.files[place.file].bases)))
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

--- How many methods of the targets stand in the `impl` of a trait from outside of the project (Rust), or have an
--- `@Override` though no class or interface in it has the method (Java).
---@return integer
function Links:foreign()
  local count, idx = 0, self.idx
  local function overrides(loc)
    local text = loc.range
        and table.concat(read_lines(loc.file, loc.bufnr, loc.range[1], loc.row), '\n')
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
          idx.files[loc.file].lang == 'java' and (loc.recv or '') ~= '' and overrides(loc) and 1
          or 0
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

return {
  root_of = root_of,
  delegates = delegates,
  meet = meet,
  narrow = narrow,
}
