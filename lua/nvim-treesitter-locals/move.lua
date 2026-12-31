-- The import edits that files and folders need when they get another path. Every import is resolved
-- in the project as it was and as it is after the move, and gets a new spelling only when that one
-- leads to the moved file. Python, JavaScript/TypeScript, Lua, C, C++ and Zig.

local uv = vim.uv
local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')
local symbols = require('nvim-treesitter-locals.symbols')

local M = {}

---@class tsl.Move
---@field edits table<string, tsl.MoveEdit[]> in source order, by path before the move
---@field skipped integer import statements left alone that may need an edit
---@field captured string[] files (paths before the move) with an import that would newly mean a moved file
---@field configs string[] tsconfig.json files that name a moved file or folder
---@field unread? integer files that may import a renamed module but have no usable parser
---@field known? table<string, true> see M.edits

---@class tsl.MoveEdit
---@field row integer 0-based
---@field col integer 0-based byte column
---@field end_col integer
---@field text string

---@class tsl.Way one reading of an import path
---@field at string the absolute path it means, spelled as in the import (without extension, say)
---@field write fun(at: string): string? the import path that means `at` after the move

---@class tsl.MoveView: tsl.Index
---@field dirs table<string, true> folders with Python files somewhere below them
---@field packages table<string, true> see python_packages
---@field found? table<string, table<string, true>> what `lookup` found
---@field stats? table<string, boolean> whether there is a file at a path, for `lookup`
---@field elsewhere? fun(path: string): string gives another path when nothing is at this one, whatever the disk says

---@class tsl.Mover
---@field before tsl.MoveView the project before the move
---@field after tsl.MoveView the project after it
---@field map fun(path: string): string, string? path after the move, and the moved path that causes it
---@field moves table<string, string>

---@class tsl.PythonModule what Python finds for an import path
---@field at? string absolute path without extension; nil when the path leads to nothing in the project
---@field module? string the file, or a folder without `__init__.py`; without `at` a file that is in the way
---@field start? string folder the path starts at
---@field sure? boolean no installed package can come first, as it can for a folder without `__init__.py`

-- The file that stands for its directory, by language group: the groups imports are respelled in.
-- '' for those that import files by their whole name.
local DIR_FILE = { python = '__init__', lua = 'init', ecma = 'index', c = '', zig = '' }
M.DIR_FILE = DIR_FILE

local dirname, basename = vim.fs.dirname, vim.fs.basename

local function bare(path)
  return (path:gsub('%.[^./]*$', ''))
end

local function stem(path) -- (`types` for types.d.ts as well)
  return bare((path:gsub('%.d(%.[cm]?ts)$', '%1')))
end

--- The path without extension that Python knows a file by; the folder, for a package.
local function module_path(file)
  return (file:gsub('%.py$', ''):gsub('/__init__$', ''))
end

local function inside(dir, path)
  return vim.startswith(path, dir .. '/')
end

--- The nearest folder at or above `dir` that `path` is in or stands for, and the steps up to it.
local function climb(dir, path)
  local up = 0
  while path ~= dir and not inside(dir, path) do
    dir, up = dir:match('^(.*)/'), up + 1
  end
  return dir, up
end

local function only(set)
  local first = next(set)
  return first and next(set, first) == nil and first or nil
end

--- Function that gives a path its new name when `moves` has one for it or for a folder it is in.
---@param moves table<string, string>
local function mapper(moves)
  return function(path)
    local at = path
    while at and at ~= '' do
      if moves[at] then
        return moves[at] .. path:sub(#at + 1), at
      end
      at = at:match('^(.*)/')
    end
    return path, nil
  end
end
M.mapper = mapper

---@return string?
local function language(path)
  local ft = vim.filetype.match({ filename = path })
  return ft and vim.treesitter.language.get_lang(ft)
end

--- Folders with Python files somewhere below them.
---@param files table<string, tsl.FileEntry>
---@return table<string, true>
local function python_dirs(root, files)
  local dirs = {}
  for path, entry in pairs(files) do
    local dir = langs.group(entry.lang) == 'python' and dirname(path)
    while dir and inside(root, dir) and not dirs[dir] do
      dirs[dir] = true
      dir = dirname(dir)
    end
  end
  return dirs
end

--- What an import takes out of the module its path names; nil for `import a.b`, `import a.b as c` and
--- `from a import *`.
---@param import tsl.Import
---@return string?
local function item_of(import)
  return not import.tail and (import.item or not import.alias and import.name) or nil
end

--- Folders whose Python modules know each other as `folder.module` or `.module`, by an import of the
--- project that says so: these modules are not run as scripts, which see each other by bare names.
---@param files table<string, tsl.FileEntry>
---@param map fun(path: string): string path after the move: some imports may be edited already
---@return table<string, true> with the paths before and after the move
local function python_packages(root, files, map)
  local pairs_of, out = {}, {}
  for path, entry in pairs(files) do
    for _, import in ipairs(langs.group(entry.lang) == 'python' and entry.imports or {}) do
      local last
      for name in (import.path .. '.' .. (item_of(import) or '')):gmatch('[^.]+') do
        if last then
          pairs_of[last .. '.' .. name] = true
        end
        last = name
      end
      if import.path:find('^%.') then
        pairs_of[basename(dirname(path)) .. '.' .. basename(module_path(path))] = true
      end
    end
  end
  for path, entry in pairs(files) do
    local old, new = module_path(path), module_path(map(path))
    while langs.group(entry.lang) == 'python' and inside(root, old) do
      local up, to, there = dirname(old), map(dirname(old)), dirname(new)
      local was, is =
        pairs_of[basename(up) .. '.' .. basename(old)],
        pairs_of[basename(there) .. '.' .. basename(new)]
      if was or is and to == there then
        out[up], out[to] = true, true
      end
      out[there] = out[there] or was or is -- (a file that goes to another folder makes that one a package)
      old, new = up, to
    end
  end
  out[root] = nil
  return out
end

--- What `index.resolve` needs of a project, with other paths.
-- ponytail: without its package.json files, so an import of `@acme/ui/button` stays as it is when that file moves
---@param files table<string, tsl.FileEntry>
---@param syms_of fun(name: string): table<string, tsl.Symbol[]> by a path of `files`
---@param rename fun(path: string): string? nil: leave the file out
---@param at fun(path: string): string see tsl.Index
---@return tsl.MoveView
local function view(root, files, syms_of, rename, at)
  local out = { root = root, files = {}, at = at, found = {} }
  for path, entry in pairs(files) do
    local to = rename(path)
    if to then
      out.files[to] = entry
    end
  end
  -- worked out when asked for: that is a few names of all in the project
  out.names = setmetatable({}, {
    __index = function(names, name)
      local by_path = {}
      for path, syms in pairs(syms_of(name)) do
        local to = rename(path)
        for _, sym in ipairs(to and syms or {}) do
          if sym.ns ~= 'argument' then -- `f(name=1)` in Python is no use of a module
            by_path[to] = by_path[to] or {}
            table.insert(by_path[to], sym)
          end
        end
      end
      names[name] = by_path
      return by_path
    end,
  })
  out.dirs = python_dirs(root, out.files)
  return out
end

--- The files of moves that have happened which the index does not list under either path: they went
--- to where it does not look.
---@param idx tsl.Index
---@param done table<string, string>
---@param known table<string, true>
---@return table<string, tsl.FileEntry> by old path
local function out_of_sight(idx, done, known)
  local out, now = {}, mapper(done)
  for old in pairs(vim.tbl_extend('keep', done, known)) do
    local new = now(old)
    local lang = new ~= old
      and not idx.files[old]
      and not idx.files[new]
      and uv.fs_lstat(new)
      and language(old)
    if lang and DIR_FILE[langs.group(lang)] then
      local ok, analysis =
        pcall(index.analyze_text, table.concat(symbols.read_lines(new, nil, 0, 1e7), '\n'), lang)
      out[old] = known[old] and ok and analysis and index.entry(analysis, old)
        or { lang = lang, names = {}, owners = {}, funcs = {}, imports = {}, bases = {} }
    end
  end
  return out
end

---@param idx tsl.Index
---@param moves table<string, string>
---@param known table<string, true>
---@return tsl.Mover
local function mover(idx, moves, known)
  local all, undo, done, done_undo, undone_undo = {}, {}, {}, {}, {}
  for old, new in pairs(moves) do
    old, new = index.absolute('/', old), index.absolute('/', new)
    all[old], undo[new] = new, old
    if uv.fs_lstat(old) then
      undone_undo[new] = old
    else -- it has happened, on disk and in `idx`
      done[old], done_undo[new] = new, old
    end
  end
  local map, origin, back = mapper(all), mapper(undo), mapper(done_undo)

  local unseen = out_of_sight(idx, done, known)
  local files = vim.tbl_extend('keep', idx.files, unseen)
  local before = view(idx.root, files, function(name)
    local by_path = {}
    for path, syms in index.each(idx, name) do
      by_path[path] = syms
    end
    for path, entry in pairs(unseen) do
      for i = 1, #entry.names, 2 do
        by_path[path] = entry.names[i] == name and entry.names[i + 1] or by_path[path]
      end
    end
    return by_path
  end, function(path)
    local old = back(path)
    return (old == path or not idx.files[old]) and old or nil -- a buffer still has the old name
  end, mapper(done))
  local after = view(idx.root, before.files, function(name)
    return before.names[name]
  end, function(path)
    local new, from = map(path), origin(path)
    if new == path then
      return (from == path or not before.files[from]) and path or nil -- (overwritten)
    end
    local same = path:match('%.[^./]*$') == new:match('%.[^./]*$')
    local lang = not same and language(new)
    local readable = same or lang and langs.group(lang) == langs.group(before.files[path].lang)
    return readable and inside(idx.root, new) and new or nil
  end, mapper(undone_undo))
  before.packages = python_packages(idx.root, before.files, map)
  after.packages = before.packages
  before.elsewhere, after.elsewhere = origin, map
  before.stats = {}
  after.stats = before.stats
  return { before = before, after = after, map = map, moves = all }
end

--- `index.resolve`, but for C, C++ and Zig what certainly is there, known to the index or not: the file
--- next to the importing one or, in C, at that path from the root. Otherwise, and for angle brackets,
--- every file of the project that an include directory could lead to.
---@param project tsl.MoveView|tsl.Index
---@param path string with its `<`, for an include in angle brackets
---@return table<string, true>
local function lookup(project, from, group, path)
  if DIR_FILE[group] ~= '' then
    return index.resolve(project, from, path)
  end
  local key = dirname(from) .. '\0' .. path
  local cache = project.found or {}
  if cache[key] then
    return cache[key]
  end
  local system = path:find('^<') -- never looked for next to the file
  path = path:gsub('^<', '')
  for _, dir in ipairs(system and {} or { dirname(from), group == 'c' and project.root or nil }) do
    local at = index.absolute(dir, path)
    local gone = project.elsewhere and project.elsewhere(at) ~= at
    local known, real = project.stats or {}, project.at and project.at(at) or at
    if known[real] == nil and not project.files[at] and not gone then
      known[real] = (uv.fs_stat(real) or {}).type == 'file'
    end
    if project.files[at] or not gone and known[real] then
      cache[key] = { [at] = true }
      return cache[key]
    end
  end
  cache[key] = group == 'c' and index.ending(project, path) or {}
  return cache[key]
end

--- What a path that is only guessed resolves to, with the folder in place of files that were found
--- only because they are in the one it names.
---@param project tsl.Index
---@param group? string needed for C, C++ and Zig
---@return table<string, true>
local function guess(project, from, path, group)
  if DIR_FILE[group] == '' then
    return lookup(project, from, group, path)
  end
  local last = not path:find('^%.') and path:gsub('%.[cm]?[jt]sx?$', ''):match('([^./]+)$')
  local out = {}
  local files, rest = index.resolve_path(project, from, path)
  for file in pairs(#rest == 0 and files or {}) do
    local dir = dirname(file)
    out[basename(dir) == last and index.module_name(file) ~= last and dir or file] = true
  end
  return out
end

--- Whether an import may mean something that moves.
---@param mv tsl.Mover
local function may_move(mv, from, path, group)
  return vim.iter(pairs(guess(mv.before, from, path, group))):any(function(thing)
    return mv.map(thing) ~= thing
  end)
end

--- Whether the file at a path without extension moves; one the index does not know (compiled, say).
---@param mv tsl.Mover
local function itself(mv, at)
  return vim.iter(pairs(mv.moves)):any(function(old)
    return vim.startswith(old, at .. '.')
  end)
end

--- Whether there is a file or folder at a path that may lack the extension, for the index does not know
--- all of them.
---@param mv tsl.Mover
local function on_disk(mv, at)
  return vim.iter({ at, (mv.map(at)) }):any(function(path)
    return vim.iter(vim.fs.dir(dirname(path))):any(function(name)
      return name == basename(path)
        or vim.startswith(name, basename(path) .. '.')
        or vim.startswith(name, basename(path):gsub('%.[cm]?jsx?$', '') .. '.d.') -- `./a.js` for a.d.ts
    end)
  end)
end

--- Whether an include that leads to no file the index lists may mean one that moves (a .def, say).
---@param mv tsl.Mover
local function unlisted(mv, path)
  path = path:gsub('^<', ''):gsub('^[./]*/', '')
  return vim.iter(pairs(mv.moves)):any(function(old)
    local head = path -- the part of it that the moved file or folder is called by
    while head and not vim.endswith(old, '/' .. head) do
      head = head:match('^(.*)/')
    end
    local stat = head and uv.fs_stat((mv.before.at(old .. path:sub(#head + 1))))
    return stat and stat.type == 'file' or false
  end)
end

--- The Python module at a path without extension.
---@param project { files: table<string, tsl.FileEntry> }
---@return string?
local function module_at(project, at)
  for _, file in ipairs({ at .. '/__init__.py', at .. '.py' }) do
    if project.files[file] then
      return file
    end
  end
end

--- The dotted path of `name` in a package.
local function join(package, name)
  return package .. (package:find('%.$') and '' or '.') .. name
end

--- The folders absolute Python imports start at: that of a script, the root and `src/`.
---@return (string|false)[]
local function starts(project, dir)
  -- (a folder that is a package is not on the path)
  local function start(path)
    return not project.files[path .. '/__init__.py'] and not project.packages[path] and path
  end
  return { start(dir), project.root, start(project.root .. '/src') }
end

---@param project { root: string, files: table<string, tsl.FileEntry>, dirs: table<string, true>, packages: table<string, true> }
---@param from string importing file
---@return tsl.PythonModule
local function find(project, from, path)
  local dots, names = path:match('^(%.*)(.*)$')
  local start, sure = nil, dots ~= ''
  if sure then
    start = dirname(from)
    for _ = 2, #dots do
      start = dirname(start)
    end
  end
  for _, dir in ipairs(sure and {} or starts(project, dirname(from))) do
    local at = dir and dir .. '/' .. names:match('^[^.]*')
    if at and module_at(project, at) then
      start, sure = dir, true
      break
    end
    start = start or at and project.dirs[at] and dir or nil
  end
  if not start then
    return {}
  end

  local at = start
  for name in names:gmatch('[^.]+') do
    local file = at ~= start and module_at(project, at)
    if file and basename(file) ~= '__init__.py' then
      return { module = file }
    end
    at = at .. '/' .. name
  end
  return {
    at = at,
    module = module_at(project, at) or project.dirs[at] and at or nil,
    start = start,
    sure = sure,
  }
end

--- Add the folders that become packages by the edits: `import c` of a c.py that goes to x/ is `import x.c`
--- in the files that do not go there with it.
---@param mv tsl.Mover
local function add_packages(mv)
  local root, new = mv.before.root, {}
  for path, entry in pairs(mv.before.files) do
    local there = dirname(mv.map(path))
    for _, import in ipairs(langs.group(entry.lang) == 'python' and entry.imports or {}) do
      local first = import.path:match('^[^.]+')
      local found = first and find(mv.before, path, first) or {}
      local dir = found.at and dirname(module_path((mv.map(found.module or found.at))))
      if dir and dir ~= dirname(found.at) and dir ~= there and inside(root, dir) then
        new[dir] = true
      end
    end
  end
  for dir in pairs(new) do
    mv.before.packages[dir] = true -- (`after` has the same table)
  end
end

--- `path/to/module` with dots, if every part can be the name of a Python module.
---@return string?
local function dotted(path)
  local pack = langs.get('python')
  for part in vim.gsplit(path, '/', { plain = true }) do
    if not langs.is_name(pack, part) or langs.is_keyword(pack, part) then
      return nil
    end
  end
  return (path:gsub('/', '.'))
end

--- The import path that means the Python module at `at` after the move, in the style of `path`.
---@param mv tsl.Mover
---@param start string where `path` starts before the move
---@return string?
local function write_python(mv, from, to, path, start, at)
  if path:find('^%.') then
    local dir, up = climb(dirname(to), at)
    local top = dir == mv.before.root or dir == mv.before.root .. '/src'
    if top and dir ~= start and not module_at(mv.after, dir) then
      return nil -- packages next to each other do not see each other that way
    end
    local names = at == dir and '' or dotted(at:sub(#dir + 2))
    return names and ('.'):rep(up + 1) .. names
  end
  local now = starts(mv.after, dirname(to))
  for i, dir in ipairs(starts(mv.before, dirname(from))) do
    if dir == start and now[i] and inside(now[i], at) then
      return dotted(at:sub(#now[i] + 2))
    end
  end
end

--- Where something that was found is after the move, without extension.
---@param mv tsl.Mover
---@param found tsl.PythonModule
local function moved_to(mv, found)
  return module_path((mv.map(found.module or found.at)))
end

--- Whether the index takes an import for another file than Python started in the root would: one that
--- is closer, or `import json` in a json.py.
---@param project { files: table<string, tsl.FileEntry> }
---@param module? string
local function doubtful(project, from, path, module)
  return project.files[module or ''] ~= nil and not index.resolve(project, from, path)[module]
end

--- The path to write for a Python import after the move; nil when it is not certain.
---@param mv tsl.Mover
---@param target? string the package it has to lead to
---@return string?
local function respell_python(mv, from, to, path, target)
  local found = find(mv.before, from, path)
  local at, module = found.at, found.module
  if not at or doubtful(mv.before, from, path, module) then
    local touched = at and mv.map(module) ~= module or may_move(mv, from, path)
    return not touched and path or nil
  elseif not module and itself(mv, at) then
    return nil
  end

  local new = target or moved_to(mv, found)
  if dirname(from) == dirname(to) and new == module_path(module or at) then
    return path
  end
  local text = write_python(mv, from, to, path, found.start, new)
  local now = text and find(mv.after, to, text) or {}
  if now.at ~= new or new == moved_to(mv, found) and now.module ~= (module and mv.map(module)) then
    return nil
  end
  if not module and text ~= path and not on_disk(mv, at) then -- of an installed package, or right already
    return find(mv.after, to, path).module and path or nil
  end
  -- only a file tells a folder without `__init__.py` from an installed package
  local certain = found.sure or target or module and module ~= at
  return (certain or text == path) and text or nil
end

--- What the `__init__.py` of a Python package binds the name of the module at `at` to: 'module' for
--- that module itself, 'own' for something else, 'star' when `import *` may do either.
---@param mv tsl.Mover
---@param at string path without extension
---@param init? string the file to look in, when it is another one
---@return 'module'|'own'|'star'|nil
local function binding(mv, at, init)
  local name = basename(at)
  init = init or dirname(at) .. '/__init__.py'
  local entry, bound = mv.before.files[init], nil
  for _, sym in ipairs((mv.before.names[name] or {})[init] or {}) do
    -- (an import inside of a function binds nothing in the package)
    for _, def in ipairs(sym.vis ~= 'member' and not sym.scope and sym.defs or {}) do
      local import = def.imp and entry.imports[def.imp]
      local item = import and item_of(import)
      if
        not import
        or find(mv.before, init, item and join(import.path, item) or import.path).at ~= at
      then
        return 'own'
      end
      bound = 'module'
    end
  end
  local star = entry
    and vim.iter(entry.imports):any(function(import)
      return not import.name
    end)
  return star and 'star' or bound
end

--- Whether the module at `at` gets another name, or another package.
---@param mv tsl.Mover
local function renamed(mv, at)
  local new = module_path((mv.map(module_at(mv.before, at) or at)))
  return new ~= mv.map(dirname(at)) .. '/' .. basename(at)
end

--- Whether `a.b` of an `import a.b` may be something else than the module that gets another name.
---@param mv tsl.Mover
local function shadowed(mv, from, path)
  local at = find(mv.before, from, path).at --[[@as string]]
  for _ in path:gmatch('%.') do
    local bound = renamed(mv, at) and binding(mv, at)
    if bound == 'own' or bound == 'star' then
      return true
    end
    at = dirname(at)
  end
  return false
end

--- What happens to `from package import a, b`: the path to write for the package, and the submodules
--- that get another name. nil when it is not certain, or has to become two statements.
---@param mv tsl.Mover
---@param imports table<integer, tsl.Import>
---@return string? text, table<integer, string>? names by number of the import
local function respell_from(mv, from, to, path, imports)
  local before = mv.before
  local found = find(before, from, path)
  local package = found.at
    and found.module
    and (found.module == found.at or basename(found.module) == '__init__.py')
    and found.at
  local targets, others, names, modules, foreign = {}, false, {}, {}, false
  for i, import in pairs(imports) do
    local name = item_of(import) --[[@as string]]
    local at = package and package .. '/' .. name
    local module = at and (module_at(before, at) or found.sure and before.dirs[at] and at)
    local bound = at and binding(mv, at)
    if module and bound == 'star' and renamed(mv, at) then
      return nil
    elseif module and bound ~= 'own' then
      local new = module_path((mv.map(module)))
      if not dotted(basename(new)) then
        return nil
      end
      targets[dirname(new)] = true
      names[i] = basename(new) ~= name and basename(new) or nil
      modules[basename(new)] = mv.map(module)
    else
      others = true
      if
        at and bound ~= 'own' and itself(mv, at)
        or not package and may_move(mv, from, join(path, name))
      then
        return nil
      end
      -- a name the module does not have: an installed one of the same name may be meant
      local place = found.at
        and path:find('^[^.]')
        and before.files[found.module or '']
        and found.at .. '/' .. name
      foreign = foreign
        or place
          and not binding(mv, place, found.module)
          and not on_disk(mv, place)
          and not binding(mv, found.at .. '/__getattr__', found.module)
    end
  end
  local target = only(targets)
  if next(targets) and not target or others and target and target ~= moved_to(mv, found) then
    return nil -- to different places
  elseif others and target and not found.sure and (next(names) or target ~= package) then
    return nil
  end
  local text = respell_python(mv, from, to, path, target)
  local edited = text and (text ~= path or next(names))
  if edited and foreign then
    return nil
  end
  for name, module in pairs(edited and modules or {}) do
    if find(mv.after, to, join(text, name)).module ~= module then
      return nil
    end
  end
  return text, names
end

--- `at`, which is how an import spells the path of `file`, for its new path `new`: without the
--- extension, or without the `index`, if the import was. nil when `at` does not mean `file`.
---@return string?
local function restyle(group, at, file, new)
  local js = group == 'ecma' and at:match('%.[cm]?jsx?$')
  local stem = group == 'ecma' and (at:find('%.d$') or js and at:find('%.d%.[cm]?js$')) and bare
    or stem -- `./types.d`
  if at == file then
    return js and new:gsub('%.([cm]?)ts(x?)$', '.%1js%2') or new
  end
  if js and stem(at) == stem(file) then -- `./a.js` for a.ts
    local ext = new:match('%.[^./]*$') or ''
    return stem(new) .. (ext == file:match('%.[^./]*$') and js or ext:gsub('ts(x?)$', 'js%1'))
  end
  local name = DIR_FILE[group]
  if name == '' or at ~= stem(file) and at .. '/' .. name ~= stem(file) then
    return nil
  end
  new = stem(new)
  return basename(new) == name and basename(at) ~= name and dirname(new) or new
end

---@return string
local function relative(dir, at)
  local top, up = climb(dir, at)
  local text = (up == 0 and './' or ('../'):rep(up)) .. at:sub(#top + 2)
  return (text:gsub('/$', ''))
end

--- The folder `lua/` a path is under, inside of the project.
local function lua_dir(root, path)
  local _, last = path:find('/lua/', #root + 1, true)
  return last and path:sub(1, last - 1)
end

--- The same as `ways` for C, C++ and Zig, whose paths start next to the file, in the root or in an include
--- directory. One in angle brackets may be a header of the system, unless it starts in a folder called
--- `include` or, with a folder in its path, in the root.
---@return tsl.Way[]
local function path_ways(mv, from, to, group, path)
  local file, there = only(lookup(mv.before, from, group, path)), dirname(to)
  local open, name = path:match('^(<?)(.*)$')
  local function certain(dir, text)
    return open == '' or basename(dir) == 'include' or dir == mv.before.root and text:find('/')
  end
  local out = {}
  for i, dir in
    ipairs(file and {
      dirname(from),
      mv.before.root,
      vim.endswith(file, '/' .. name) and file:sub(1, -#name - 2) or nil,
    } or {})
  do
    out[#out + 1] = (open == '' or i > 1)
        and certain(dir, name)
        and {
          at = index.absolute(dir, name),
          write = function(at)
            local text = inside(dir, at) and at:sub(#dir + 2) or nil
            if i == 1 then
              text = index.absolute(there, name) == at and name or relative(there, at)
              text = name:find('^%./') and text or text:gsub('^%./', '')
            end
            return text and certain(dir, text) and open .. text or nil
          end,
        }
      or nil
  end
  return out
end

--- What the path of an import can mean exactly, but for Python: a relative one, one that a config
--- maps, or one that starts at a folder known as the start of such paths. An empty list: whatever
--- `index.resolve` finds for it is a guess.
---@param mv tsl.Mover
---@param from string importing file before the move
---@param to string and after it
---@return tsl.Way[]
local function ways(mv, from, to, group, path)
  local here, there, root = dirname(from), dirname(to), mv.before.root
  if DIR_FILE[group] == '' then
    return path_ways(mv, from, to, group, path)
  end
  if path:find('^%.') then
    return {
      {
        at = index.absolute(here, path),
        write = function(at)
          return index.absolute(there, path) == at and path or relative(there, at)
        end,
      },
    }
  end

  local out = {}
  if group == 'ecma' then
    -- (a path a config does not map is a package, though a file of the project may be called so)
    for _, alias in ipairs(index.aliases(mv.before, here, path)) do
      for _, at in ipairs(alias.paths) do
        out[#out + 1] = {
          at = at,
          write = function(new)
            for _, rule in ipairs(index.config_paths(mv.after, there)) do
              for _, target in ipairs(rule.pattern == alias.rule.pattern and rule.targets or {}) do
                local star = index.star(target, new)
                if star then
                  return index.fill(rule.pattern, star)
                end
              end
            end
          end,
        }
      end
    end
    return out
  end

  local dirs, files = { root, root .. '/src' }, index.resolve(mv.before, from, path)
  for file in pairs(next(files) and files or mv.moves) do
    dirs[#dirs + 1] = lua_dir(root, file)
  end
  for _, dir in ipairs(dirs) do
    out[#out + 1] = {
      at = dir .. '/' .. path:gsub('%.', '/'),
      write = function(at)
        local start = dir:find('/lua$') and lua_dir(root, at) or dir
        local rest = inside(start, at) and at:sub(#start + 2)
        return rest and (path:find('/') and rest or (rest:gsub('/', '.'))) or nil
      end,
    }
  end
  return out
end

--- The path to write for an import after the move, but for Python; nil when it is not certain.
---@param mv tsl.Mover
---@return string?
local function respell(mv, from, to, group, path)
  local list, files = ways(mv, from, to, group, path), lookup(mv.before, from, group, path)
  local file, wanted = only(files), {}
  for old in pairs(files) do
    wanted[mv.map(old)] = true
  end
  -- a stylesheet or the like has no entry in the index
  local unknown = next(files) == nil
  local lost = unknown
      and (group == 'c' and unlisted(mv, path) or vim.iter(list):any(function(way)
        return itself(mv, way.at)
      end))
    or file
      and vim.iter(list):any(function(way) -- a.css moves, but not its a.css.d.ts
        return file == way.at .. '.d.ts' and mv.moves[way.at] and mv.map(file) == file
      end)
  local touched = lost
    or may_move(mv, from, path, group)
    or not file
      and vim.iter(list):any(function(way)
        return mv.map(way.at) ~= way.at
      end)
  if not touched and dirname(from) == dirname(to) then
    return path
  elseif lost or path:find('${', 1, true) then
    return nil
  end

  --- `at` in the words of `way`, if that leads to the same files.
  local function write(way, at)
    local text = way.write(at)
    local safe = text and (text == path or not text:find('["\'`\\%c]'))
    return safe and vim.deep_equal(lookup(mv.after, to, group, text), wanted) and text or nil
  end
  local exact = false
  for _, way in ipairs(file and list or {}) do
    if restyle(group, way.at, file, file) then
      exact = true
      local text = write(way, restyle(group, way.at, file, mv.map(file)))
      if text then
        return text
      end
    end
  end
  if not file and #list == 1 then -- nothing the index knows, or several files: the place itself is certain
    local text = write(list[1], (mv.map(list[1].at)))
    if unknown and text ~= path and not on_disk(mv, list[1].at) then -- what it meant has moved, too
      return next(index.resolve(mv.after, to, path)) and path or nil
    end
    return text
  end
  if DIR_FILE[group] == '' and not vim.deep_equal(lookup(mv.after, to, group, path), wanted) then
    return nil -- where the file is now, there is another one of that name
  end
  return not exact and not touched and not path:find('^%.') and path or nil
end

--- The file that an import path certainly means; nil when it is a guess, or one of several.
---@param idx tsl.Index
---@param from string importing file
---@return string?
function M.target(idx, from, path)
  local group = langs.group(idx.files[from].lang)
  if group == 'python' then
    local found = find({
      root = idx.root,
      files = idx.files,
      dirs = python_dirs(idx.root, idx.files),
      packages = python_packages(idx.root, idx.files, mapper({})),
    }, from, path)
    local certain = found.at
      and idx.files[found.module or '']
      and not doubtful(idx, from, path, found.module)
    return certain and found.module or nil
  end
  local file = only(lookup(idx, from, group, path))
  local certain = idx.files[file or '']
    and vim
      .iter(ways({ before = idx, after = idx, moves = {} }, from, from, group, path))
      :any(function(way)
        return restyle(group, way.at, file, file) ~= nil
          and not (file == way.at .. '.d.ts' and vim.fn.filereadable(way.at) == 1) -- a.css.d.ts goes with a.css
      end)
  return certain and file or nil
end

local CRATE = { ['lib.rs'] = true, ['main.rs'] = true }

--- The imports that certainly lead to `file`, or to its package in Go.
---@param idx tsl.Index
---@param file string
---@return tsl.Location[] unsorted, may hold one twice
function M.importers(idx, file)
  local group, root, dir = langs.group(idx.files[file].lang), idx.root, dirname(file)
  local name, base = index.module_name(file), basename(file)
  local out, by_dir, packages = {}, {}, nil
  local go_mod = group == 'go' and uv.fs_stat(dir .. '/go.mod') ~= nil
  if group == 'go' and base:find('_test%.go$') then
    return out
  end

  --- Whether `path`, found by nothing but its end, is a path from a folder that such imports start at.
  local function starts_right(from, path)
    local start
    for _, at in ipairs({ stem(file), dir }) do
      local tail = '/' .. path:gsub('%.', '/')
      start = start
        or (at == stem(file) or basename(stem(file)) == DIR_FILE[group])
          and vim.endswith(at, tail)
          and at:sub(1, -#tail - 1)
    end
    if not start then
      return false
    elseif group == 'lua' and lua_dir(root, file) then
      return basename(start) == 'lua'
    elseif path:find('[./]') then
      return true
    end
    -- one word may be a library as well (`import json`)
    packages = packages or group == 'python' and python_packages(root, idx.files, mapper({})) or {}
    return (start == root .. '/src' or inside(start, from)) and not packages[start]
  end

  --- Whether `path` certainly leads to `file`, and whether to all of it, not to a name in there.
  local function leads(from, path)
    local files, rest = index.resolve_path(idx, from, path)
    if not files[file] then
      return false, false
    elseif group == 'go' then
      return path:find('/') ~= nil or go_mod, true
    elseif group == 'java' then -- (the files of a folder that use a name are not the ones that define it)
      return #rest == 0 or ('.' .. path .. '.'):find('.' .. name .. '.', 1, true) ~= nil, #rest == 0
    elseif group == 'ecma' then
      local package = path:match('^@[^/]+/[^/]+') or path:match('^[^/]+')
      return guess(idx, from, path)[file] or index.package_of(idx, dirname(from), package) ~= nil,
        true
    elseif group == 'rust' then
      local first, _, parts = path:match('^[%w_]+'), path:gsub('[%w_]+', '')
      local function below(start) -- (else it is the module `start` that was found)
        local found, left = index.resolve_path(idx, from, start .. '::' .. path)
        return found[file] and #left < parts
      end
      -- `use log::info` is the crate, for a log.rs that is not a module of this one
      local rooted = first == 'crate' or first == 'self' or first == 'super'
      return rooted or below('self') or not below('super') and not below('crate'), #rest == 0
    end
    return guess(idx, from, path)[file] and (path:find('^%.') ~= nil or starts_right(from, path)),
      true
  end

  --- Whether the package `init` has a `name` of its own, that is not the module `file`.
  local function hidden(init, name_)
    return vim.iter(index.at(idx, init, name_) or {}):any(function(sym)
      return sym.vis ~= 'member'
        and not sym.scope
        and vim.iter(sym.defs):any(function(def)
          local import = idx.files[init].imports[def.imp]
          local item = import and item_of(import)
          return not import or not (leads(init, item and join(import.path, item) or import.path))
        end)
    end)
  end

  --- `leads`, asked once for all files of a folder.
  local function leads_from_dir(from, path)
    local key = dirname(from) .. '\0' .. path
    if by_dir[key] == nil then
      by_dir[key] = leads(from, path) or false
    end
    return by_dir[key]
  end

  --- Whether a path is worth a look: to resolve all of a large project takes long.
  local function may_lead(from, path, item)
    if path:find(name, 1, true) or path:find(stem(base), 1, true) or item == name then
      return true
    elseif group == 'rust' then
      -- what starts in another module does not lead to the root of the crate
      local start = path:match('^[%w_]+::[%w_]+') or path
      return path:find('super', 1, true) ~= nil
        or CRATE[base] and (CRATE[basename(from)] or leads_from_dir(from, start))
    elseif group == 'ecma' then
      return not path:find('^%.') or path:find('[^./]') == nil
    end
    return path:find('^%.+$') ~= nil or go_mod or path:find(basename(dir), 1, true) ~= nil
  end

  for from, entry in pairs(idx.files) do
    for _, import in
      ipairs(from ~= file and langs.group(entry.lang) == group and entry.imports or {})
    do
      local pos, path, item = import.path_pos, import.path, item_of(import)
      if DIR_FILE[group] then
        path = M.written(group, import)
      end
      local found, at = false, pos
      if not pos or not path then -- nothing
      elseif DIR_FILE[group] == '' then
        found = vim.endswith(path, base) and M.target(idx, from, path) == file
      elseif may_lead(from, path, item) then
        if group == 'rust' then
          local whole
          found, whole = leads(from, item and path .. '::' .. item or path)
          at = item and whole and import.pos or pos
        elseif path:find(name, 1, true) or path:find('^%.') then
          found = leads(from, path)
        else
          found = leads_from_dir(from, path)
        end
        if not found and group == 'python' and item == name and leads(from, join(path, item)) then
          found, at =
            not vim.iter(pairs(index.resolve(idx, from, path))):any(function(init)
              return hidden(init, item)
            end), import.pos
        end
      end
      -- the index does not tell `package a.b;` and `a.b.C` in the code from imports
      if found and group == 'java' then
        local line = symbols.read_lines(from, nil, pos[1], pos[1])[1] or ''
        found = line:sub(1, pos[2]):find('%f[%w]import%s+%l*%s*$') ~= nil
      end
      if found then
        out[#out + 1] = {
          file = from,
          row = at[1],
          col = at[2],
          end_col = at[3],
          name = name,
          kind = 'import',
          vis = 'extern',
        }
      end
    end
  end
  return out
end

--- Whether an import that is not edited means a moved file only since the move, or something that a
--- moved file hid: `import aid.x` finds no aid/x.py once there is an aid.py.
---@param mv tsl.Mover
---@param items table<integer, tsl.Import> Python: what it takes out of the module
local function captured(mv, from, to, group, path, items)
  local known = {}
  for file in pairs(lookup(mv.before, from, group, path)) do
    known[mv.map(file)] = true
  end
  for file in pairs(guess(mv.after, to, path, group)) do
    local entry = mv.after.files[file]
    if entry and not known[file] and entry ~= mv.before.files[file] then
      return true
    end
  end
  if group ~= 'python' then
    return false
  end

  local function changed(name, new_too)
    local was, now = find(mv.before, from, name).module, find(mv.after, to, name).module
    return mv.after.files[now or ''] and (was or new_too) and now ~= (was and mv.map(was))
  end
  return changed(path, true)
    or vim.iter(pairs(items)):any(function(_, import)
      return changed(join(path, item_of(import)), false)
    end)
end

---@class tsl.MoveStatement
---@field path string
---@field text string the path to write
---@field pos integer[] {row, col, end_col} of the path, without quotes
---@field imports integer[] the imports of the file it stands for

--- Whether other files may use `name`, which the Python file `from` got from an import.
---@param project tsl.MoveView
local function exported(project, from, name)
  local module, init = basename(module_path(from)), basename(from) == '__init__.py'
  for file, entry in pairs(project.files) do
    if file ~= from and langs.group(entry.lang) == 'python' then
      local member = vim.iter((project.names[name] or {})[file] or {}):any(function(sym)
        return sym.vis == 'member'
      end)
      if member and (project.names[module] or {})[file] then
        return true
      end
      for _, import in ipairs(entry.imports) do
        local last = import.path:match('[^.]*$')
        local ours = last == module or init and last == ''
        if ours and (member or not import.name or item_of(import) == name) then
          return true
        end
      end
    end
  end
  return false
end

--- Python binds a module to its own name: edit the uses of that name along with the import. Where the
--- new name is taken, or the old one may be known elsewhere, the import becomes `import new as old`.
---@param analysis tsl.Analysis
---@param source string
---@param whole tsl.MoveStatement[] every `import a.b` of the file
---@param froms { statement: tsl.MoveStatement, names: table<integer, string> }[] submodules with a new name
---@param is_exported fun(name: string): boolean whether other files may use a name of this one
---@param edit fun(row: integer, col: integer, end_col: integer, text: string)
---@param skip fun(statement: tsl.MoveStatement)
local function rebind(analysis, source, whole, froms, is_exported, edit, skip)
  local claimed, lines = {}, vim.split(source, '\n', { plain = true })

  --- Whether `sym` cannot be called `name`, which is to mean the module `what`.
  local function keeps(sym, name, what)
    local other = sym.vis == 'member' -- a name of a class body: any `x.name` may be that one
      or claimed[name] and claimed[name] ~= what
      or is_exported(sym.name)
      or source:find('["\']' .. vim.pesc(sym.name) .. '["\']') ~= nil -- `__all__`, `getattr`
      or vim.iter(sym.defs):any(function(def)
        return not def.imp
      end)
      or vim.iter(analysis.symbols):any(function(s)
        return s ~= sym
          and s.name == name
          and (
            s.vis ~= 'member'
            or vim.iter(s.defs):any(function(def)
              return lines[def.row + 1]:sub(def.col, def.col) ~= '.' -- `log = 1` in a class, not `self.log = 1`
            end)
          )
      end)
    claimed[name] = claimed[name] or not other and what or nil
    return other
  end
  local function edit_path(statement, text)
    if text ~= statement.path then
      edit(statement.pos[1], statement.pos[2], statement.pos[3], text)
    end
  end

  for _, from in ipairs(froms) do
    local todo, sure = {}, true
    for i, name in pairs(from.names) do
      local import = analysis.imports[i]
      local occ = import.item
          and vim.iter(analysis.occs):find(function(occ) -- `from a import b as c`
            return occ.imp == i and occ.sym.name == import.item
          end)
        or not import.item and analysis:at(import.pos[1], import.pos[2])
      if not occ then
        sure = false
      elseif import.item then
        todo[#todo + 1] = { occ, name }
      elseif
        #(occ.sym.imports or {}) > 1 or keeps(occ.sym, name, from.statement.text .. '.' .. name)
      then
        todo[#todo + 1] = { occ, name .. ' as ' .. occ.sym.name }
      else
        for _, use in ipairs(analysis.occs) do
          todo[#todo + 1] = use.sym == occ.sym and { use, name } or nil
        end
      end
    end
    if sure then
      for _, change in ipairs(todo) do
        edit(change[1].row, change[1].col, change[1].end_col, change[2])
      end
      edit_path(from.statement, from.statement.text)
    else
      skip(from.statement)
    end
  end

  local by_sym = {}
  for _, statement in ipairs(whole) do
    local occ = analysis:at(statement.pos[1], statement.pos[2])
    if occ then
      by_sym[occ.sym] = by_sym[occ.sym] or {}
      table.insert(by_sym[occ.sym], statement)
    elseif statement.text ~= statement.path then
      skip(statement)
    end
  end

  --- The import that a use of its first name is about, and whether that is certain.
  local function import_of(occ, statements)
    local best, sure = nil, true
    local line = lines[occ.row + 1]:sub(occ.col + 1)
    local joined = (line .. (lines[occ.row + 2] or '')):gsub('[%s\\]', '') -- a chain over several lines
    for _, s in ipairs(statements) do
      local pattern = '^' .. vim.pesc(s.path) .. '%f[^%w_\128-\255]'
      if line:find(pattern) then
        best = (not best or #s.path > #best.path) and s or best
      elseif joined:find(pattern) then
        sure = false
      end
    end
    return best, sure
  end

  for sym, statements in pairs(by_sym) do
    local changed = vim.tbl_filter(function(s)
      return s.text ~= s.path
    end, statements)
    local blocked, sure, leaves, own = false, true, false, {}
    for _, s in ipairs(statements) do
      own[s.pos[1] .. ':' .. s.pos[2]] = true
      leaves = leaves or s.text:match('^[^.]+') ~= sym.name
    end
    for _, s in ipairs(changed) do
      local first = s.text:match('^[^.]+')
      if first ~= sym.name then
        -- (`global helper` has no room for `pkg.helper`)
        blocked = keeps(sym, first, s.text == first and first or first .. '.')
          or blocked
          or s.path == sym.name and s.text ~= first
      end
    end
    for _, i in ipairs(leaves and sym.imports or {}) do -- the name has to go everywhere
      local pos = analysis.imports[i].path_pos
      blocked = blocked or not own[pos[1] .. ':' .. pos[2]]
    end

    local uses = {}
    for _, occ in ipairs(#changed > 0 and analysis.occs or {}) do
      if occ.sym == sym and not occ.imp then
        local import, certain = import_of(occ, statements)
        sure, blocked = sure and certain, blocked or not import and leaves
        if import and import.text ~= import.path then
          uses[#uses + 1] = { occ, import }
        end
      end
    end
    local bare = vim.iter(statements):all(function(s) -- nothing but that name was imported
      return s.path == sym.name
    end)
    if not sure or blocked and not bare then
      vim.iter(changed):each(skip)
    else
      for _, s in ipairs(changed) do
        edit_path(s, blocked and s.text .. ' as ' .. sym.name or s.text)
      end
      for _, use in ipairs(blocked and {} or uses) do
        local occ, import = unpack(use)
        edit(occ.row, occ.col, occ.col + #import.path, import.text)
      end
    end
  end
end

--- Uses such as `pkg.util.x` that reach a module with a new name through an import of its package,
--- and those of `util` in the `__init__.py`, where any import of the submodule binds it.
---@param mv tsl.Mover
---@param found fun(file: string, ref: tsl.Occ, imports: tsl.Import[])
local function through_package(mv, found)
  local before, modules = mv.before, vim.deepcopy(mv.before.dirs)
  for path, entry in pairs(before.files) do
    if langs.group(entry.lang) == 'python' then
      modules[module_path(path)] = true
    end
  end

  --- Whether `ref` is a name of `package`, taken out of what `import` brings into `file`.
  local function reaches(file, ref, import, package)
    local item = item_of(import)
    return vim
      .iter(pairs(guess(before, file, item and join(import.path, item) or import.path)))
      :any(function(thing)
        local start = module_path(thing)
        return start == package
          or ref.deep and ref.recv == basename(package) and inside(start, package)
      end)
  end

  for at in pairs(modules) do
    local package, name = dirname(at), basename(at)
    -- (a name that `__init__.py` binds by itself is there after the move, too)
    local bound = before.dirs[package] and renamed(mv, at) and (binding(mv, at) or 'star')
    local init = package .. '/__init__.py'
    for file, syms in pairs(bound == 'star' and before.names[name] or {}) do
      local entry = before.files[file]
      for _, sym in ipairs(langs.group(entry.lang) == 'python' and syms or {}) do
        local free = file == init and sym.vis == 'extern' and #sym.defs == 0
        for _, ref in ipairs((free or sym.vis == 'member') and sym.refs or {}) do
          local imports = {}
          for _, i in ipairs(ref.at == 'imp' and not ref.imp and ref.via or {}) do
            imports[#imports + 1] = reaches(file, ref, entry.imports[i], package)
                and entry.imports[i]
              or nil
          end
          if #imports > 0 or free and not ref.imp then
            found(file, ref, imports)
            if free then
              break
            end
          end
        end
      end
    end
  end
end

--- The configs whose `paths`, for a file, name something that moves away from them.
---@param mv tsl.Mover
---@param found table<string, true>
local function stale_configs(mv, from, found)
  local dir = dirname(from)
  for _, rule in ipairs(index.config_paths(mv.before, dir)) do
    local _, with = mv.map(rule.source)
    for _, target in ipairs(rule.targets) do
      local folder = target:match('^(.*)/[^/]*%*')
      local named = folder and {}
        or vim.tbl_keys(index.resolve(mv.before, from, relative(dir, target)))
      for _, path in ipairs(vim.list_extend(named, { folder or target })) do
        local _, moved = mv.map(path)
        found[rule.source] = found[rule.source] or moved and moved ~= with or nil
      end
    end
  end
end

--- The path of an import as it is respelled, and the columns it is at. nil for one that names no file
--- (`using` in C++, a package in Zig) or has no `path_pos`.
---@param group string
---@param import tsl.Import
---@return string? path, integer? col, integer? end_col
function M.written(group, import)
  local pos, path = import.path_pos, import.path
  local quote = pos and (pos[3] - pos[2] - #path) / 2
  if not pos or group == 'c' and quote == 0 or group == 'zig' and not path:find('%.[^./]+$') then
    return nil
  elseif import.angled then
    path, quote = '<' .. path, 0
  elseif group == 'ecma' then
    path = path:match('^[^?]*') -- `./logo.svg?raw`: what follows the path is for the bundler
  end
  return path, pos[2] + quote, pos[2] + quote + #path
end

--- The import statements of a file, by the path they name.
---@param entry tsl.FileEntry
---@return tsl.MoveStatement[]
local function statements_of(entry)
  local group, by_pos = langs.group(entry.lang), {}
  for i, import in ipairs(DIR_FILE[group] and entry.imports or {}) do
    local pos = import.path_pos
    local path, col, end_col = M.written(group, import)
    if path then
      local key = pos[1] .. ':' .. pos[2]
      local s = by_pos[key]
      if not s or #path > #s.path then -- `import a.b` is one of `a` as well
        s = { path = path, pos = { pos[1], col, end_col }, imports = {} }
        by_pos[key] = s
      end
      if path == s.path then
        table.insert(s.imports, i)
      end
    end
  end
  return vim.tbl_values(by_pos)
end

-- ponytail: `pkg.util.x` with nothing but `import pkg` is counted, not edited.
local function edits_of(idx, moves, known)
  local mv = mover(idx, moves, known or {})
  add_packages(mv)
  local before = mv.before
  local out = { edits = {}, skipped = 0, captured = {}, configs = {} }
  local configs, seen_dirs, skipped = {}, {}, {}

  local function key_of(file, pos)
    return file .. ':' .. pos[1] .. ':' .. pos[2]
  end
  local function skip(file, pos)
    local key = key_of(file, pos)
    out.skipped = out.skipped + (skipped[key] and 0 or 1)
    skipped[key] = true
  end

  for from, entry in pairs(before.files) do
    local group, to = langs.group(entry.lang), mv.map(from)
    -- `changed`: the statements of `whole` and `froms` that do not stay as they are
    local whole, froms, changed, taken = {}, {}, {}, false
    local function edit(row, col, end_col, text)
      out.edits[from] = out.edits[from] or {}
      table.insert(out.edits[from], { row = row, col = col, end_col = end_col, text = text })
    end
    for _, s in ipairs(statements_of(entry)) do
      local first, items, names = entry.imports[s.imports[1]], {}, {}
      for _, i in ipairs(group == 'python' and s.imports or {}) do
        items[i] = item_of(entry.imports[i]) and entry.imports[i] or nil
      end
      if next(items) then
        s.text, names = respell_from(mv, from, to, s.path, items)
      elseif group == 'python' then
        s.text = respell_python(mv, from, to, s.path)
        if first.name and s.text and s.text ~= s.path and shadowed(mv, from, s.path) then
          s.text = nil
        end
      else
        s.text = respell(mv, from, to, group, s.path)
      end
      if not s.text then
        skip(from, s.pos)
        s.text, names = s.path, {}
      elseif s.text == s.path then
        taken = taken or captured(mv, from, to, group, s.path, items)
      end
      if next(names) then
        table.insert(froms, { statement = s, names = names })
        table.insert(changed, s)
      elseif group == 'python' and first.tail then
        table.insert(whole, s)
        changed[#changed + 1] = s.text ~= s.path and s or nil
      elseif s.text ~= s.path then
        edit(s.pos[1], s.pos[2], s.pos[3], s.text)
      end
    end
    out.captured[#out.captured + 1] = taken and from or nil

    local function skip_statement(s)
      skip(from, s.pos)
    end
    if #changed > 0 then
      local lines = symbols.read_lines(from, nil, 0, 1e7)
      lines = #lines > 0 and lines or symbols.read_lines(to, nil, 0, 1e7)
      local source = table.concat(lines, '\n')
      local ok, analysis = pcall(index.analyze_text, source, 'python')
      if ok and analysis and vim.deep_equal(analysis.imports, entry.imports) then
        rebind(analysis, source, whole, froms, function(name)
          return exported(before, from, name)
        end, edit, skip_statement)
      else -- the file is not the one that was indexed
        vim.iter(changed):each(skip_statement)
      end
    end

    local dir = dirname(from)
    if group == 'ecma' and not seen_dirs[dir] then
      seen_dirs[dir] = true
      stale_configs(mv, from, configs)
    end
  end

  through_package(mv, function(file, ref, imports)
    local done = vim.iter(out.edits[file] or {}):any(function(e)
      return e.row == ref.row and e.col <= ref.col and e.end_col >= ref.end_col
    end) or vim.iter(imports):any(function(import)
      return skipped[key_of(file, import.path_pos)]
    end)
    if not done then
      skip(file, imports[1] and imports[1].path_pos or { ref.row, ref.col })
    end
  end)

  for _, edits in pairs(out.edits) do
    table.sort(edits, function(a, b)
      return a.row < b.row or a.row == b.row and a.col < b.col
    end)
  end
  out.configs = vim.tbl_keys(configs)
  table.sort(out.configs)
  table.sort(out.captured)
  return out
end

--- The edits that keep imports in step with files or folders that move, or have moved already.
--- `idx` is left as it is.
---@param idx tsl.Index up to date with the disk
---@param moves table<string, string> old to new absolute paths
---@param known? table<string, true> files the index listed before the move: their own imports are
--- edited even where it does not look now (ignored by git, outside of the project)
---@return tsl.Move
function M.edits(idx, moves, known)
  collectgarbage('stop') -- else it looks through the whole index in the middle of this, for a fifth of the time
  local ok, result = pcall(edits_of, idx, moves, known)
  collectgarbage('restart')
  return ok and result or error(result, 0)
end

return M
