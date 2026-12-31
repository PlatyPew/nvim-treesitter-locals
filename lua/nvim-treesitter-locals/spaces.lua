-- The namespaces of a C++ project: which one a place in a file is in, and which one a name leads to from there.
-- A namespace is told by its whole path, `a::b`, without what is inline or has no name; '' is the global one.
-- What cannot be told is said to be in doubt, never guessed.

local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')

local M = {}

---@class tsl.SpaceAt a tsl.Space as it is looked up
---@field range tsl.Space
---@field up? tsl.SpaceAt the one around it
---@field raw string its path, with what is inline (see tsl.Spaces.path)
---@field space string that of the namespace it is, or is in
---@field name string the last one
---@field class? true
---@field hidden? boolean it, or one around it, has no name: no other file sees what is in there

---@class tsl.Using `using namespace a;`, `using a::f;`, `namespace b = a;`
---@field file string
---@field row integer
---@field col integer of the name it brings in
---@field raw string where it stands
---@field space string the same without what is inline
---@field text? string what stands there for the namespace
---@field name? string
---@field to? string|false see `target`
---@field why? string

---@class tsl.Spaces
---@field files table<string, tsl.SpacesIn> of C and C++
---@field path fun(raw: string): string a path without what is inline, in one file or another
---@field names table<string, { path: string, files: table<string, true> }> by the path of the one around it and its name
---@field classes table<string, table<string, true>> files with a class, by its path
---@field last table<string, true> the last names of all namespaces
---@field directives table<string, tsl.Using[]> by where they stand
---@field aliases table<string, tsl.Using[]> by name
---@field usings table<string, tsl.Using[]> by name
---@field funcs table<string, tsl.Location[]> see index.funcs_of
---@field includes table<string, tsl.Includes> see M.includes
---@field seen table<string, table<string, true>> see M.seen

---@alias tsl.Includes { [integer]: string, using: table<string, true> }

---@class tsl.Hit
---@field to? string|tsl.Group what the name is: the path of a namespace, or for the name itself its definitions
---@field why? string see `resolve`, in place of `to`
---@field files table<string, true> those that say so
---@field using? tsl.Using the one that brings it in
---@field at? string the namespace it was found in
---@field near? true from the function around the place
---@field either? true what brings it in stands next to a definition there: one of two branches for the preprocessor

local function join(path, name)
  return path == '' and name or path .. '::' .. name
end

--- The innermost namespace or class around a position.
---@param list tsl.SpaceAt[]
---@return tsl.SpaceAt?
local function innermost(list, row, col)
  local lo, hi = 1, #list
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local r = list[mid].range
    if r[1] < row or r[1] == row and r[2] <= col then
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  local at = list[hi]
  while at and (at.range[3] < row or at.range[3] == row and at.range[4] <= col) do
    at = at.up
  end
  return at
end

---@class tsl.SpacesIn what one file says
---@field list tsl.SpaceAt[]
---@field names string[][] each namespace in there: the path of the one around it, its name, whether it is inline
---@field classes string[][] the same for each class
---@field usings { [1]: 'directives'|'aliases'|'usings', [2]: tsl.Using }[]
---@field rows integer[]
---@field imports string what it imports: the same after nearly all changes
---@field id string what all but the list says: the same after most changes of the file

local read = setmetatable({}, { __mode = 'k' }) ---@type table<tsl.FileEntry, tsl.SpacesIn>

---@param file string
---@param entry tsl.FileEntry
---@return tsl.SpacesIn
local function read_entry(file, entry)
  local own = { list = {}, names = {}, classes = {}, usings = {}, rows = {} } ---@type tsl.SpacesIn
  local up, known = nil, {}
  for i, range in ipairs(entry.spaces or {}) do
    while up and (up.range[3] < range[1] or up.range[3] == range[1] and up.range[4] <= range[2]) do
      up = up.up
    end
    local at = {
      range = range,
      up = up,
      raw = up and up.raw or '',
      name = '',
      class = range[6],
      hidden = up and up.hidden or range[5] == '',
    }
    for mark, name in range[5]:gmatch('(=?)([%w_]+)') do
      local outer = at.raw
      at.raw, at.name = join(outer, name), name
      if not known[mark .. at.raw] then
        known[mark .. at.raw] = true
        table.insert(at.class and own.classes or own.names, { outer, name, mark ~= '' })
      end
    end
    at.space = at.class and (up and up.space or '') or at.raw
    own.list[i], up = at, at
  end
  local id, imports = {}, {}
  for _, import in ipairs(entry.imports) do
    imports[#imports + 1] = import.path .. ' ' .. (import.name or '')
    local by = import.alias and 'aliases'
      or import.name and 'usings'
      or import.star and 'directives'
    local pos = import.pos or import.path_pos
    if by and pos then
      local around = innermost(own.list, pos[1], pos[2])
      own.usings[#own.usings + 1] = {
        by,
        {
          file = file,
          row = pos[1],
          col = pos[2],
          raw = around and around.space or '',
          name = import.name,
          text = by ~= 'usings' and import.path or nil,
        },
      }
      own.rows[#own.rows + 1] = pos[1]
      id[#id + 1] =
        table.concat({ pos[1], pos[2], around and around.space or '', by, import.name }, ' ')
    end
  end
  for _, name in ipairs(vim.list_extend(vim.list_extend({}, own.names), own.classes)) do
    id[#id + 1] = table.concat({ name[1], name[2], tostring(name[3]) }, ' ')
  end
  own.imports = table.concat(imports, '\n')
  own.id = #own.names .. ' ' .. table.concat(id, '\n')
  return own
end

--- All there is, until a file of the index changes.
---@param idx tsl.Index
---@return tsl.Spaces
function M.of(idx)
  idx.links = idx.links or {}
  if idx.links.spaces then
    return idx.links.spaces
  end
  local all = {
    files = {},
    names = {},
    classes = {},
    last = {},
    directives = {},
    aliases = {},
    usings = {},
    funcs = {},
    includes = {},
    seen = {},
  } ---@type tsl.Spaces
  local last, same, linked, count = idx.spaces, true, true, 0 ---@type tsl.Spaces?, boolean, boolean, integer
  for file, entry in pairs(idx.files) do
    if entry.lang == 'cpp' or entry.lang == 'c' then
      local own = read[entry] or read_entry(file, entry)
      read[entry], all.files[file] = own, own
      local old = linked and last and last.files[file]
      linked, count = old and (old == own or old.imports == own.imports) or false, count + 1
      same = same and linked and (old == own or old.id == own.id)
    end
  end
  if last and linked and count == vim.tbl_count(last.files) then -- typing changes something else, nearly always
    all.includes, all.seen = last.includes, last.seen
    if same then
      last = vim.tbl_extend('force', last, { files = all.files, funcs = {} })
      idx.links.spaces, idx.spaces = last, last
      return last
    end
  end
  local inline, paths = {}, { [''] = '' }
  for _, own in pairs(all.files) do
    for _, name in ipairs(own.names) do
      if name[3] then
        inline[join(name[1], name[2])] = true
      end
    end
  end
  function all.path(raw)
    if not paths[raw] then
      local outer, name = raw:match('^(.*)::([^:]*)$')
      outer = all.path(outer or '')
      paths[raw] = inline[raw] and outer or join(outer, name or raw)
    end
    return paths[raw]
  end
  for file, own in pairs(all.files) do
    for _, name in ipairs(own.names) do
      local key = join(all.path(name[1]), name[2])
      all.names[key] = all.names[key] or { path = all.path(join(name[1], name[2])), files = {} }
      all.names[key].files[file], all.last[name[2]] = true, true
    end
    for _, name in ipairs(own.classes) do
      local key = join(all.path(name[1]), name[2])
      all.classes[key] = all.classes[key] or {}
      all.classes[key][file] = true
    end
    for _, item in ipairs(own.usings) do
      local by, using =
        all[item[1]], setmetatable({ space = all.path(item[2].raw) }, { __index = item[2] })
      local key = using.name or using.space
      by[key] = by[key] or {}
      table.insert(by[key], using)
    end
  end
  idx.links.spaces, idx.spaces = all, all
  return all
end

--- The files that `file` includes itself, and the names of its `using` declarations and aliases (C, C++).
---@param idx tsl.Index
---@param file string
---@return tsl.Includes
function M.includes(idx, file)
  local all = M.of(idx)
  local paths = all.includes[file]
  if not paths then
    paths = { using = {} }
    for _, import in ipairs(idx.files[file].imports) do
      paths.using[import.name or 0] = true
      for path in pairs(not import.name and index.resolve(idx, file, import.path) or {}) do
        paths[#paths + 1] = path
      end
    end
    all.includes[file] = paths
  end
  return paths
end

--- `file` and all that it includes, directly or not.
---@param idx tsl.Index
---@param file string
---@return table<string, true>
function M.seen(idx, file)
  local all = M.of(idx)
  local seen = all.seen[file]
  if not seen then
    seen = { [file] = true }
    local stack = { file }
    while #stack > 0 do
      for _, path in ipairs(M.includes(idx, table.remove(stack))) do
        if not seen[path] then
          seen[path], stack[#stack + 1] = true, path
        end
      end
    end
    all.seen[file] = seen
  end
  return seen
end

--- Whether one of `files` is `file`, is included there, or includes it.
local function visible(idx, file, files)
  if files[file] then
    return true
  end
  for other in pairs(files) do
    if M.seen(idx, file)[other] or M.seen(idx, other)[file] then
      return true
    end
  end
  return false
end

--- The rows of the innermost function around a place, and where its name is.
---@param idx tsl.Index
---@param file string
---@param row integer
---@param col integer
---@return tsl.Location?
local function function_at(idx, file, row, col)
  local all, fn = M.of(idx), nil
  all.funcs[file] = all.funcs[file] or index.funcs_of(idx.files[file])
  for _, other in ipairs(all.funcs[file]) do
    local range = other.range
    if
      range
      and range[1] <= row
      and row <= range[2]
      and (other.row < row or other.row == row and other.col < col)
      and not (fn and (fn.row > other.row or fn.row == other.row and fn.col > other.col))
    then
      fn = other
    end
  end
  return fn
end

--- Whether `using`, or an alias, holds in this row of `file`: not above it, not outside of the function it is in, and not
--- in a file that has nothing to do with the one it is in.
---@param using tsl.Using
---@param row? integer nil: for others, in what is around it
---@return boolean holds
---@return boolean? inside a function
local function holds(idx, using, file, row)
  local own = using.file == file
  if
    own and row and row < using.row or not own and not visible(idx, file, { [using.file] = true })
  then
    return false
  end
  local fn = function_at(idx, using.file, using.row, using.col)
  if fn then
    return own and row ~= nil and row <= fn.range[2], true
  end
  return true
end

--- `hits` without the aliases and `using` declarations that do not hold.
---@param row? integer see `holds`
---@param hits tsl.Hit[]
---@return tsl.Hit[]
local function valid(idx, file, row, hits)
  return vim.tbl_filter(function(hit)
    local ok, inside = true, nil
    if hit.using then
      ok, inside = holds(idx, hit.using, file, row)
    end
    hit.near = inside or nil
    return ok
  end, hits)
end

--- Call `fn` for each namespace that `using namespace` opens for `file` in the namespace `space`, and in that one again.
---@param row? integer see `holds`
---@param fn fun(path: string, first: string) `first`: the one opened in `space` itself
local function opened(idx, file, row, space, fn, first, seen)
  seen = seen or { [space] = true }
  for _, using in ipairs(M.of(idx).directives[space] or {}) do
    if using.file == file or using.file:find('%.[^./]*[hi][^./]*$') then
      local to = M.target(idx, using)
      if to and not seen[to] and holds(idx, using, file, row) then
        seen[to] = true
        fn(to, first or to)
        opened(idx, file, row, to, fn, first or to, seen)
      end
    end
  end
end

--- What a name is in the namespace `path`, given by `a::name`.
---@param has fun(path: string): tsl.Hit[]
---@return tsl.Hit[]
function M.within(idx, file, path, has)
  local hits = valid(idx, file, nil, has(path))
  if #hits == 0 then
    opened(idx, file, nil, path, function(to)
      vim.list_extend(hits, valid(idx, file, nil, has(to)))
    end)
  end
  local near = #hits > 1
      and vim.tbl_filter(function(hit)
        return visible(idx, file, hit.files)
      end, hits)
    or {}
  return near[1] and near or hits
end

--- What a name is where nothing says which namespace is meant: in the innermost one around that has it.
---@param idx tsl.Index
---@param file string
---@param row integer
---@param space string the namespace around the place
---@param has fun(path: string): tsl.Hit[] what the name is in one
---@return tsl.Hit[]
---@return boolean? unclear there is something of the name in one around, but not in a file that is included
function M.look(idx, file, row, space, has)
  local levels, sizes = {}, {}
  local function add(size, path, direct)
    for _, hit in ipairs(valid(idx, file, row, has(path))) do
      size = hit.near and math.huge or size -- what a function brings in hides all around it
      if not levels[size] then
        levels[size], sizes[#sizes + 1] = {}, size
      end
      levels.inner = levels.inner or size > 0 or not direct
      table.insert(levels[size], hit)
    end
  end
  local path = space
  while path do
    add(#path, path, true)
    opened(idx, file, row, path, function(to, first)
      -- its names are as if they stood in the innermost namespace around both
      local both = path
      while both ~= '' and first ~= both and not vim.startswith(first, both .. '::') do
        both = both:match('^(.*)::') or ''
      end
      add(#both, to)
    end)
    path = path ~= '' and (path:match('^(.*)::') or '') or nil
  end
  if not levels.inner then
    return levels[0] or {} -- global: whatever file has it
  end
  table.sort(sizes, function(a, b)
    return a > b
  end)
  for _, size in ipairs(sizes) do
    local near = vim.tbl_filter(function(hit)
      return visible(idx, file, hit.files)
    end, levels[size])
    if near[1] then
      return near
    end
  end
  return {}, true
end

--- The namespace that `names` lead to from a place.
---@param idx tsl.Index
---@param file string
---@param row integer
---@param space string the namespace around the place
---@param names string[] `a`, `b` for `a::b`
---@param top? boolean `::a::b`
---@return string? path
---@return 'class'|'doubt'|'other'|nil why there is none
---@return string? at the namespace a class is in
function M.resolve(idx, file, row, space, names, top)
  local all, path = M.of(idx), nil
  for i, name in ipairs(names) do
    local function has(at)
      local key, hits = join(at, name), {}
      local found = all.names[key]
      if found then
        hits[1] = { to = found.path, files = found.files }
      elseif all.classes[key] then
        hits[1] = { why = 'class', files = all.classes[key], at = at }
      end
      for _, alias in ipairs(all.aliases[name] or {}) do
        if alias.space == at then
          local to, why = M.target(idx, alias)
          hits[#hits + 1] = {
            to = to,
            why = not to and (why == 'doubt' and why or 'other') or nil,
            files = { [alias.file] = true },
            using = alias,
          }
        end
      end
      return hits
    end
    local hits, unclear
    if i > 1 or top then
      hits = M.within(idx, file, path or '', has)
    else
      hits, unclear = M.look(idx, file, row, space, has)
    end
    local hit = hits[1]
    for _, other in ipairs(hits) do
      unclear = unclear or other.to ~= hit.to or other.why ~= hit.why or other.at ~= hit.at
    end
    if unclear or not hit or not hit.to then
      return nil, unclear and 'doubt' or hit and hit.why or 'other', hit and hit.at
    end
    path = hit.to --[[@as string]]
  end
  return path
end

--- What the names in front of a `::` are, going by where they stand.
-- ponytail: with a line break or template arguments in between, the last use of the name before it
---@param occ { row: integer, col: integer, recv?: string }
---@return string[]? names nil when that is more than names, `a<b>::`
---@return boolean? top `::a::name`
local function qualifier(idx, file, name, occ)
  idx.links.ends = idx.links.ends or {}
  local ends = idx.links.ends
  local function ending(word, row, col)
    local key = file .. '\0' .. word
    if not ends[key] then
      ends[key] = {}
      for _, sym in ipairs(index.at(idx, file, word) or {}) do
        for _, list in ipairs({ sym.defs, sym.refs }) do
          for _, o in ipairs(list) do
            ends[key][o.row .. ':' .. o.end_col] = { o, sym.vis }
          end
        end
      end
    end
    return ends[key][row .. ':' .. col]
  end
  local function before(word, row, col)
    local last
    for _, left in pairs(ends[file .. '\0' .. word]) do
      local o, best = left[1], last and last[1]
      if
        (o.row == row and o.col < col or o.row == row - 1)
        and not (best and (best.row > o.row or best.row == o.row and best.col > o.col))
      then
        last = left
      end
    end
    return last
  end
  local names, recv, row, col = {}, occ.recv, occ.row, occ.col
  -- `a::A::A`, `a::A::~A`: `recv` is what stands in front of the first
  local class = recv ~= name and (ending(name, row, col - 2) or ending(name, row, col - 3))
  col = class and class[1].col or col
  while recv do
    if names[1] and langs.is_keyword(langs.get('cpp'), recv) then
      return names, true -- the parser takes `MACRO using ::a::b;` and `friend class ::a::b;` for `using::a::b`, `class::a::b`
    end
    local left = ending(recv, row, col - 2) or before(recv, row, col)
    if not left then
      return nil
    end
    table.insert(names, 1, recv)
    local o, member = left[1], left[2] == 'member' and not left[1].lex
    if not member or o.def and not (o.recv and ending(o.recv, o.row, o.col - 2)) then
      return names, o.top
    end
    recv, row, col = o.recv, o.row, o.col
  end
end

--- What a `using` or an alias leads to: a namespace, or that of the name.
---@param idx tsl.Index
---@param using tsl.Using
---@return string? path, string? why see `resolve`
function M.target(idx, using)
  if using.to == nil then
    using.to, using.why = false, 'doubt' -- for one that leads to itself
    local names, top = {}, nil
    if using.text then
      names, top =
        vim.split(using.text:gsub('%s', ''):gsub('^::', ''), '::'), using.text:find('^::') ~= nil
    else
      for _, sym in ipairs(index.at(idx, using.file, using.name) or {}) do
        for _, o in ipairs(sym.refs) do
          if o.row == using.row and o.col == using.col then
            names, top = qualifier(idx, using.file, using.name, o)
          end
        end
      end
    end
    if names and names[1] then
      local path, why = M.resolve(idx, using.file, using.row, using.space, names, top)
      using.to, using.why = path or false, why
    end
  end
  return using.to or nil, using.why
end

--- The namespace that a member is defined in: nil when that is none, or not known.
---@param idx tsl.Index
---@param file string
---@param name string
---@param occ tsl.Occ
---@param kind string
---@return string? path
---@return boolean? hidden see tsl.SpaceAt
function M.around(idx, file, name, occ, kind)
  if idx.files[file].lang ~= 'cpp' or not occ.recv then
    return nil
  end
  local all = M.of(idx)
  local at = innermost(all.files[file].list, occ.row, occ.col)
  local space, hidden, outer = at and all.path(at.space) or '', at and at.hidden, at
  while outer do
    if outer.name == occ.recv then
      if outer.class then
        return nil
      end
      return all.path(outer.space), hidden
    elseif not outer.class and outer.range[5] ~= '' then
      break
    end
    outer = outer.up
  end
  local names, top = qualifier(idx, file, name, occ)
  if not names then
    return nil
  elseif kind == 'namespace' then -- the `b` of `namespace a::b {`
    for _, part in ipairs(names) do
      local found = all.names[join(space, part)]
      if not found then
        return nil
      end
      space = found.path
    end
    return space, hidden
  end
  return (M.resolve(idx, file, occ.row, space, names, top)), hidden
end

--- The path of the class or `enum class` that a member is defined in the body of, with what is inline.
---@param idx tsl.Index
---@param loc tsl.Location
---@return string?
function M.class_of(idx, loc)
  local own = idx.files[loc.file].lang == 'cpp' and M.of(idx).files[loc.file]
  local at = own and innermost(own.list, loc.row, loc.col)
  if at and at.class and at.name == loc.recv then
    return at.raw
  end
  return own and loc.recv and loc.kind == 'constant' and join(at and at.raw or '', loc.recv) or nil
end

---@class tsl.Way how a name is used
---@field key string the same for uses that mean the same
---@field how? 'other'|'doubt' none that has to do with a namespace, or one that cannot be told
---@field space string the namespace around it
---@field inside table<string, true> the names in `space`
---@field names? string[] what stands in front of it, `a`, `b` for `a::b::name`
---@field top? boolean it starts with `::`

--- How `name` is used in C++ at `occ`.
---@param idx tsl.Index
---@param file string
---@param name string
---@param occ tsl.Occ
---@param vis string that of its symbol
---@return tsl.Way
function M.way(idx, file, name, occ, vis)
  local all = M.of(idx)
  local at = innermost(all.files[file].list, occ.row, occ.col)
  local space, holder = at and all.path(at.space) or '', at
  while holder and holder.name ~= occ.recv do
    holder = holder.up
  end
  local class = holder and holder.class
  -- `this->f()` in a namespace is in a class the parser does not see
  local bare = vis ~= 'member' or occ.lex or occ.at == 'own' and occ.dot and holder and not class
  local names, top = nil, occ.top
  if not bare then
    if not occ.dot and occ.at ~= 'val' and occ.at ~= 'lit' then
      names, top = qualifier(idx, file, name, occ)
    end
    if not names then
      local how = not occ.dot and occ.at ~= 'val' and all.last[occ.recv or ''] and 'doubt'
        or 'other'
      return { how = how, key = how, space = '', inside = {} }
    end
  end
  local fn = function_at(idx, file, occ.row, occ.col) -- `int a::B::f() {}` sees what is in `a`
  for _, sym in ipairs(fn and index.at(idx, file, fn.name) or {}) do
    for _, list in ipairs(sym.vis == 'member' and { sym.defs, sym.refs } or {}) do
      for _, o in ipairs(list) do
        local before, from_top = nil, nil
        if o.row == fn.row and o.col == fn.col and not o.lex then
          before, from_top = qualifier(idx, file, fn.name, o)
        end
        if before then
          local path, _, of_class = M.resolve(idx, file, fn.row, space, before, from_top)
          space = path or of_class or space
        end
      end
    end
  end
  local inside = {}
  for part in space:gmatch('[%w_]+') do
    inside[part] = true
  end
  if vis == 'member' and occ.lex and (class or not holder and not inside[occ.recv]) then
    return { how = 'other', key = 'other', space = '', inside = {} } -- a member of the class around it
  end
  local above, within = 0, ''
  for _, row in ipairs(all.files[file].rows) do
    above = above + (row <= occ.row and 1 or 0)
    within = fn and fn.range[1] <= row and row <= occ.row and fn.row or within -- it may hold in this function only
  end
  local key = table.concat(
    { space, names and table.concat(names, '::') or '', tostring(top), above, within },
    '\1'
  )
  return { key = key, space = space, inside = inside, names = names, top = top }
end

return M
