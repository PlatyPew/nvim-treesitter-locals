-- The import edits that files and folders need when they get another path. Every import is resolved
-- in the project as it was and as it is after the move, and gets a new spelling only when that one
-- leads to the moved file. Python, JavaScript/TypeScript and Lua.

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
---@field now? string relative paths: what the same text means after the move
---@field write fun(at: string): string? the import path that means `at` after the move

---@class tsl.MoveView: tsl.Index
---@field dirs table<string, true> folders with Python files somewhere below them

---@class tsl.Mover
---@field before tsl.MoveView the project before the move
---@field after tsl.MoveView the project after it
---@field map fun(path: string): string, string? path after the move, and the moved path that causes it
---@field moves table<string, string>

-- The file that stands for its directory, by language group: the groups imports are respelled in.
local DIR_FILE = { python = '__init__', lua = 'init', ecma = 'index' }
M.DIR_FILE = DIR_FILE

local dirname, basename = vim.fs.dirname, vim.fs.basename

---@param path string
local function stem(path)
  return (path:gsub('%.[^./]*$', ''))
end

local function inside(dir, path)
  return vim.startswith(path, dir .. '/')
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

---@param path string
---@return string?
local function language(path)
  local ft = vim.filetype.match({ filename = path })
  return ft and vim.treesitter.language.get_lang(ft)
end

--- A copy of what `index.resolve` needs of a project, with other paths.
---@param idx tsl.Index
---@param rename fun(path: string): string? nil: leave the file out
---@param at fun(path: string): string see tsl.Index
---@param more? table<string, tsl.FileEntry> files that `idx` does not list
---@return tsl.MoveView
local function view(idx, rename, at, more)
  local out = { root = idx.root, files = {}, names = {}, dirs = {}, at = at }
  local new = {}
  for path, entry in pairs(vim.tbl_extend('keep', idx.files, more or {})) do
    local to = rename(path)
    if to then
      new[path], out.files[to] = to, entry
      local dir = langs.group(entry.lang) == 'python' and dirname(to)
      while dir and inside(idx.root, dir) and not out.dirs[dir] do
        out.dirs[dir] = true
        dir = dirname(dir)
      end
    end
  end
  for name, by_path in pairs(idx.names) do
    out.names[name] = {}
    for path, syms in pairs(by_path) do
      if new[path] then
        out.names[name][new[path]] = syms
      end
    end
  end
  for path, entry in pairs(more or {}) do
    for _, sym in ipairs(new[path] and entry.syms or {}) do
      local by_path = out.names[sym.name] or {}
      out.names[sym.name] = by_path
      by_path[new[path]] = vim.list_extend({ sym }, by_path[new[path]] or {})
    end
  end
  return out
end

---@param idx tsl.Index
---@param moves table<string, string>
---@param known table<string, true>
---@return tsl.Mover
local function mover(idx, moves, known)
  local all, undo, done, undone = {}, {}, {}, {}
  for old, new in pairs(moves) do
    old, new = index.absolute('/', old), index.absolute('/', new)
    all[old], undo[new] = new, old
    if uv.fs_lstat(old) then
      undone[new] = old
    else -- it has happened, on disk and in `idx`
      done[old] = new
    end
  end
  local map, done_back, origin = mapper(all), {}, mapper(undo)
  for old, new in pairs(done) do
    done_back[new] = old
  end
  local back = mapper(done_back)

  local gone, now = {}, mapper(done) -- to where the index does not look
  for old in pairs(vim.tbl_extend('keep', done, known)) do
    local new = now(old)
    local lang = new ~= old and not idx.files[old] and not idx.files[new] and uv.fs_lstat(new) and language(old)
    if lang and DIR_FILE[langs.group(lang)] then
      local ok, analysis = pcall(index.analyze_text, table.concat(symbols.read_lines(new, nil, 0, 1e7), '\n'), lang)
      gone[old] = known[old] and ok and analysis and index.entry(analysis, old)
        or { lang = lang, syms = {}, funcs = {}, imports = {}, bases = {} }
    end
  end
  local before = view(idx, function(path)
    local old = back(path)
    return (old == path or not idx.files[old]) and old or nil -- a buffer still has the old name
  end, now, gone)
  local after = view(before, function(path)
    local new = map(path)
    if new == path then
      return path == origin(path) and path or not before.files[origin(path)] and path or nil -- (overwritten)
    end
    local same = path:match('%.[^./]*$') == new:match('%.[^./]*$')
    local lang = not same and language(new)
    local known = same or lang and langs.group(lang) == langs.group(before.files[path].lang)
    return known and inside(idx.root, new) and new or nil
  end, mapper(undone))
  return { before = before, after = after, map = map, moves = all }
end

--- The Python module at a path without extension.
---@param project tsl.Index
---@param at string
---@return string?
local function module_at(project, at)
  for _, file in ipairs({ at .. '.py', at .. '/__init__.py' }) do
    if project.files[file] then
      return file
    end
  end
end

--- The path without extension that Python knows a file by; the folder, for a package.
---@param file string
local function module_path(file)
  return (file:gsub('%.py$', ''):gsub('/__init__$', ''))
end

--- The dotted path of `name` in a package.
local function join(package, name)
  return package .. (package:find('%.$') and '' or '.') .. name
end

--- `at`, which is how an import spells the path of `file`, for its new path `new`: without the
--- extension, or without the `index`, if the import was. nil when `at` does not mean `file`.
---@param group string
---@param at string
---@param file string
---@param new string
---@return string?
local function restyle(group, at, file, new)
  local js = group == 'ecma' and at:match('%.[cm]?jsx?$')
  if at == file then
    return js and new:gsub('%.([cm]?)ts(x?)$', '.%1js%2') or new
  end
  if js and stem(at) == stem(file) then -- `./a.js` for a.ts
    local ext = new:match('%.[^./]*$') or ''
    return stem(new) .. (ext == file:match('%.[^./]*$') and js or ext:gsub('ts(x?)$', 'js%1'))
  end
  local name = DIR_FILE[group]
  if at ~= stem(file) and at .. '/' .. name ~= stem(file) then
    return nil
  end
  new = stem(new)
  return basename(new) == name and basename(at) ~= name and dirname(new) or new
end

---@param dir string
---@param at string
---@return string
local function relative(dir, at)
  local up = ''
  while at ~= dir and not inside(dir, at) do
    dir, up = dirname(dir), up .. '../'
  end
  local rest = at:sub(#dir + 2)
  if rest == '' then
    return up == '' and '.' or up:sub(1, -2)
  end
  return (up == '' and './' or up) .. rest
end

--- `path/to/module` with dots, if every part can be the name of a Python module.
---@param path string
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

--- The folder `lua/` a path is under, inside of the project.
local function lua_dir(root, path)
  local _, last = path:find('/lua/', #root + 1, true)
  return last and path:sub(1, last - 1)
end

--- Whether the file at a path without extension moves; one the index does not know (compiled, say).
---@param mv tsl.Mover
---@param at string
local function itself(mv, at)
  return vim.iter(pairs(mv.moves)):any(function(old)
    return vim.startswith(old, at .. '.')
  end)
end

--- What an import path can mean exactly: a relative one, one that starts at a folder known as the
--- start of such paths, or one a config maps. An empty list: whatever `index.resolve` finds for it is
--- a guess.
---@param mv tsl.Mover
---@param from string importing file before the move
---@param to string and after it
---@param group string
---@param path string
---@param files table<string, true> what it resolves to
---@return tsl.Way[]
local function ways(mv, from, to, group, path, files)
  local here, there, root = dirname(from), dirname(to), mv.before.root
  local src = root .. '/src'
  if path:find('^%.%.?/') or path:find('^%.%.?$') and group ~= 'python' then
    return { {
      at = index.absolute(here, path),
      now = index.absolute(there, path),
      write = function(at)
        return relative(there, at)
      end,
    } }
  elseif path:find('^%.') then
    local dots, rest = path:match('^(%.+)(.*)$')
    local base = here
    for _ = 2, #dots do
      base = dirname(base)
    end
    return { {
      at = rest == '' and base or base .. '/' .. rest:gsub('%.', '/'),
      write = function(at)
        local dir, up = there, '.'
        while at ~= dir and not inside(dir, at) do
          dir, up = dirname(dir), up .. '.'
        end
        if (dir == root or dir == src) and dir ~= base and not module_at(mv.after, dir) then
          return nil -- packages next to each other do not see each other that way
        end
        local names = at == dir and '' or dotted(at:sub(#dir + 2))
        return names and up .. names
      end,
    } }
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

  --- Paths that start at `dir`, and after the move at what `start` says for the new path.
  local function add(dir, start)
    out[#out + 1] = {
      at = dir .. '/' .. path:gsub('%.', '/'),
      write = function(at)
        local first = start(at)
        local rest = first and inside(first, at) and at:sub(#first + 2)
        if not rest or group == 'python' then
          return rest and dotted(rest) or nil
        end
        return path:find('/') and rest or (rest:gsub('/', '.'))
      end,
    }
  end
  if group == 'python' and not mv.before.files[here .. '/__init__.py'] then
    -- the folder of a script; for a module of a package it is not on the path
    add(here, function()
      return not mv.after.files[there .. '/__init__.py'] and there or nil
    end)
  end
  for _, dir in ipairs({ root, src }) do
    add(dir, function()
      return dir
    end)
  end
  for file in pairs(group == 'lua' and (next(files) and files or mv.moves) or {}) do
    local lua = lua_dir(root, file)
    if lua then
      add(lua, function(at)
        return lua_dir(root, at)
      end)
    end
  end
  return out
end

--- The file that an import path certainly means; nil when it is a guess, or one of several.
---@param idx tsl.Index
---@param from string importing file
---@param path string
---@return string?
function M.target(idx, from, path)
  local group = langs.group(idx.files[from].lang)
  local files = index.resolve(idx, from, path)
  local file = only(files)
  for _, way in ipairs(file and ways({ before = idx, after = idx }, from, from, group, path, files) or {}) do
    local found = group == 'python' and module_at(idx, way.at)
    if found and found ~= file then -- the interpreter would take another one
      return nil
    elseif restyle(group, way.at, file, file) then
      return file
    end
  end
end

--- What Python takes the first name of an absolute import path for: its path without extension, and
--- the file, unless it is a folder without `__init__.py`.
---@param mv tsl.Mover
---@param project tsl.MoveView before or after the move
---@param from string importing file in `project`
---@param path string
---@return string? at, string? file
local function first_of(mv, project, from, path)
  local name, folder = path:match('^[^.]+'), nil
  local same = { before = project, after = project, map = mv.map, moves = mv.moves }
  for _, way in ipairs(name and ways(same, from, from, 'python', name, {}) or {}) do
    local file = module_at(project, way.at)
    if file then
      return way.at, file
    end
    folder = folder or project.dirs[way.at] and way.at or nil
  end
  return folder
end

--- What an import takes out of the module its path names; nil for `import a.b`, `import a.b as c` and
--- `from a import *`.
---@param import tsl.Import
---@return string?
local function item_of(import)
  return not import.tail and (import.item or not import.alias and import.name) or nil
end

--- What the `__init__.py` of a Python package binds the name of the module at `at` to: 'module' for
--- that module itself, 'own' for something else, 'star' when `import *` may do either.
---@param mv tsl.Mover
---@param at string path without extension
---@return 'module'|'own'|'star'|nil
local function binding(mv, at)
  local init, name = dirname(at) .. '/__init__.py', basename(at)
  local entry, bound = mv.before.files[init], nil
  for _, sym in ipairs((mv.before.names[name] or {})[init] or {}) do
    -- (an import inside of a function binds nothing in the package)
    for _, def in ipairs(sym.vis ~= 'member' and not sym.scope and sym.defs or {}) do
      local import = def.imp and entry.imports[def.imp]
      local item = import and item_of(import)
      if not import or not vim.iter(ways(mv, init, init, 'python', import.path, {})):any(function(way)
        return way.at .. (item and '/' .. item or '') == at
      end) then
        return 'own'
      end
      bound = 'module'
    end
  end
  local star = entry and vim.iter(entry.imports):any(function(import)
    return not import.name
  end)
  return star and 'star' or bound
end

--- Whether the module at `at` gets another name, or another package.
---@param mv tsl.Mover
---@param at string
local function renamed(mv, at)
  local new = module_path((mv.map(module_at(mv.before, at) or at)))
  return new ~= mv.map(dirname(at)) .. '/' .. basename(at)
end

--- Whether `a.b` of an `import a.b` may be something else than the module that gets another name.
---@param mv tsl.Mover
---@param from string
---@param to string
---@param path string
local function shadowed(mv, from, to, path)
  for _, way in ipairs(ways(mv, from, to, 'python', path, {})) do
    local at = way.at
    if module_at(mv.before, at) or mv.before.dirs[at] then
      for _ in path:gmatch('%.') do
        local bound = renamed(mv, at) and binding(mv, at)
        if bound == 'own' or bound == 'star' then
          return true
        end
        at = dirname(at)
      end
      return false
    end
  end
  return false
end

--- The file on disk that a config maps an import path to, for files the index does not know.
---@param project tsl.MoveView
---@param dir string
---@param path string
---@return string?
local function asset(project, dir, path)
  local found = {}
  for _, alias in ipairs(index.aliases(project, dir, path)) do
    for _, at in ipairs(alias.paths) do
      if (uv.fs_stat((project.at(at))) or {}).type == 'file' then
        found[at] = true
        break
      end
    end
  end
  return only(found)
end

--- What an import path resolves to, with the folder in place of files that were found only because
--- they are in the one it names.
---@param files table<string, true>
---@param path string
---@return table<string, true>
local function things(files, path)
  local last = not path:find('^%.') and path:gsub('%.[cm]?[jt]sx?$', ''):match('([^./]+)$')
  local out = {}
  for file in pairs(files) do
    local dir = dirname(file)
    out[basename(dir) == last and index.module_name(file) ~= last and dir or file] = true
  end
  return out
end

--- The path to write for an import after the move; nil when it is not certain.
---@param mv tsl.Mover
---@param from string
---@param to string
---@param group string
---@param path string
---@param target? string Python: the package it has to lead to
---@return string?
local function respell(mv, from, to, group, path, target)
  local files = index.resolve(mv.before, from, path)
  local list = ways(mv, from, to, group, path, files)
  local rel = path:find('^%.') ~= nil
  local file, near = only(files), dirname(from) == dirname(to)

  -- Python: a module the index does not know (generated, compiled) of a package it knows
  local top, init = nil, nil
  if group == 'python' and not rel and path:find('.', 1, true) then
    top, init = first_of(mv, mv.before, from, path)
  end
  local hidden = top and dirname(top) .. '/' .. path:gsub('%.', '/')
  if hidden and not module_at(mv.before, hidden) and not mv.before.dirs[hidden] and (not init or basename(init) == '__init__.py') then
    local new = mv.map(hidden)
    if itself(mv, hidden) or not init and new ~= hidden then
      return nil -- (a folder without `__init__.py` may be only a part of the package)
    elseif init and new == hidden and near then
      return path
    end
    for _, way in ipairs(init and list or {}) do
      local text = way.at == hidden and way.write(new)
      local start = text and first_of(mv, mv.after, to, text)
      if start and inside(start, new) then
        return text
      end
    end
    if init then
      return nil
    end
  end

  local touched = false
  for thing in pairs(things(files, path)) do
    touched = touched or mv.map(thing) ~= thing
  end
  -- a stylesheet or the like has no entry in the index
  local place = group == 'ecma' and not rel and next(files) == nil and asset(mv.before, dirname(from), path)
  if place then
    touched = mv.map(place) ~= place
  elseif group ~= 'python' and not rel and next(files) == nil then
    for _, way in ipairs(list) do
      touched = touched or mv.map(way.at) ~= way.at or itself(mv, way.at)
    end
  elseif rel and not file then
    touched = touched or mv.map(list[1].at) ~= list[1].at
    if next(files) == nil and itself(mv, list[1].at) then
      return nil
    end
  end
  for _, way in ipairs(group == 'python' and list or {}) do
    local found = module_at(mv.before, way.at)
    if found then
      if found ~= file then -- the interpreter would take another one
        touched = touched or mv.map(found) ~= found
        return not touched and path or nil
      end
      break
    end
  end
  if near and not touched and not target then
    return path
  elseif path:find('${', 1, true) then
    return nil
  end

  --- `at` in the words of `way`, if that leads to `wanted`.
  local function write(way, at, wanted)
    local text = way.now == at and path or way.write(at)
    if not text or text ~= path and text:find('["\'`\\%c]') then
      return nil
    end
    return (not wanted or vim.deep_equal(index.resolve(mv.after, to, text), wanted)) and text or nil
  end
  for _, way in ipairs(place and list or {}) do
    local new = mv.map(place)
    local text = way.at == place and write(way, new)
    if text and asset(mv.after, dirname(to), text) == new then
      return text
    end
  end
  if place then
    return nil
  end
  local exact = false
  for _, way in ipairs(list) do
    if file and restyle(group, way.at, file, file) then
      exact = true
      local new = mv.map(file)
      local text = write(way, target or new == file and way.at or restyle(group, way.at, file, new), not target and { [new] = true } or nil)
      if text then
        return text
      end
    end
  end
  for _, way in ipairs(not exact and group == 'python' and list or {}) do
    if mv.before.dirs[way.at] then -- a package without `__init__.py`
      exact = true
      local at = target or mv.map(way.at)
      local text = mv.after.dirs[at] and write(way, at)
      -- (Python takes any installed package of that name first, unless it is a part of a package)
      if text and (rel or init or target or text == path) then
        return text
      end
    end
  end
  if exact or file and rel then
    return nil
  elseif rel then -- nothing the index knows, or several files: the place itself is certain
    local wanted = {}
    for old in pairs(files) do
      wanted[mv.map(old)] = true
    end
    return write(list[1], (mv.map(list[1].at)), next(wanted) and wanted)
  end
  return not touched and path or nil
end

--- Whether an import that is not edited means a moved file only since the move.
---@param mv tsl.Mover
---@param from string
---@param to string
---@param group string
---@param path string
local function captured(mv, from, to, group, path)
  local was, known = index.resolve(mv.before, from, path), {}
  for file in pairs(was) do
    known[mv.before.files[file]] = true
  end
  for file in pairs(things(index.resolve(mv.after, to, path), path)) do
    local entry = mv.after.files[file]
    if entry and not known[entry] and entry ~= mv.before.files[file] then
      return true
    end
  end
  if group ~= 'python' then
    return false
  end
  -- `import random` in a helper.py that becomes random.py, `import logging.handlers` anywhere when
  -- there is a logging.py now
  local old, old_file = first_of(mv, mv.before, from, path)
  local new, new_file = first_of(mv, mv.after, to, path)
  if old_file and new_file then
    return mv.before.files[old_file] ~= mv.after.files[new_file]
  end
  return new ~= nil and new ~= old and new ~= (old and mv.map(old))
end

--- Python folders without `__init__.py` that a moved file hides: `import aid.x` finds no aid/x.py once
--- there is an aid.py.
---@param mv tsl.Mover
---@return table<string, true>
local function hidden_dirs(mv)
  local out = {}
  for file in pairs(mv.after.files) do
    local dir = file:match('^(.*)%.py$')
    if dir and mv.after.dirs[dir] and not mv.before.files[file] and not mv.after.files[dir .. '/__init__.py'] then
      out[dir] = true
    end
  end
  return out
end

--- Whether a Python import goes through one of these folders.
---@param mv tsl.Mover
---@param dirs table<string, true>
---@param from string
---@param to string
---@param path string
---@return boolean
local function hidden(mv, dirs, from, to, path)
  if not next(dirs) then
    return false
  elseif dirs[first_of(mv, mv.after, to, path) or ''] then -- (the index need not know what is in there)
    return true
  end
  for file in pairs(index.resolve(mv.before, from, path)) do
    local dir = dirname((mv.map(file)))
    while inside(mv.after.root, dir) do
      if dirs[dir] then
        return true
      end
      dir = dirname(dir)
    end
  end
  return false
end

---@class tsl.MoveStatement
---@field path string
---@field text string the path to write
---@field pos integer[] {row, col, end_col} of the path, without quotes
---@field imports integer[] the imports of the file it stands for

--- What happens to `from package import a, b`: the path to write for the package, and the submodules
--- that get another name. nil when it is not certain, or has to become two statements.
---@param mv tsl.Mover
---@param from string
---@param to string
---@param path string
---@param imports table<integer, tsl.Import>
---@return string? text, table<integer, string>? names by number of the import
local function respell_from(mv, from, to, path, imports)
  local before = mv.before
  local package
  for _, way in ipairs(ways(mv, from, to, 'python', path, {})) do
    local file = module_at(before, way.at)
    if file then
      package = basename(file) == '__init__.py' and dirname(file)
      break
    end
    package = package or before.dirs[way.at] and way.at
  end

  -- a folder without `__init__.py`: only the files in it tell it from an installed package
  local certain = path:find('^%.') or select(2, first_of(mv, before, from, path))
  local target, others, names, wanted = nil, false, {}, {}
  for i, import in pairs(imports) do
    local name = import.item or import.name
    local at = package and package .. '/' .. name
    local file = at and (module_at(before, at) or certain and before.dirs[at] and at)
    local bound = file and binding(mv, at)
    if bound == 'star' and renamed(mv, at) then
      return nil
    elseif file and bound ~= 'own' then
      local new = mv.map(file)
      local module = module_path(new)
      if target and target ~= dirname(module) or not dotted(basename(module)) then
        return nil
      end
      target = dirname(module)
      names[i] = basename(module) ~= name and basename(module) or nil
      wanted[basename(module)] = new ~= at and before.files[file] and new or nil
    else
      others = true
      if at and itself(mv, at) and binding(mv, at) ~= 'own' then
        return nil
      end
      local files, rest = index.resolve_path(before, from, join(path, name))
      for thing in pairs(not package and #rest == 0 and things(files, name) or {}) do
        if mv.map(thing) ~= thing then
          return nil
        end
      end
    end
  end
  if others and not certain and (next(names) or target and target ~= package) then
    return nil
  elseif not target or target == package and dirname(from) == dirname(to) then
    return respell(mv, from, to, 'python', path), names
  elseif others and target ~= mv.map(package) then
    return nil
  end
  local text = respell(mv, from, to, 'python', path, target)
  for name, file in pairs(text and wanted or {}) do
    if not vim.deep_equal(index.resolve(mv.after, to, join(text, name)), { [file] = true }) then
      return nil
    end
  end
  return text, names
end

--- Python binds a module to its own name: edit the uses of that name along with the import. Where the
--- new name is taken, or the old one may be known elsewhere, the import becomes `import new as old`.
---@param analysis tsl.Analysis?
---@param source string
---@param whole tsl.MoveStatement[] every `import a.b` of the file
---@param froms { statement: tsl.MoveStatement, names: table<integer, string> }[] submodules with a new name
---@param exported fun(name: string): boolean whether other files may use a name of this one
---@param edit fun(row: integer, col: integer, end_col: integer, text: string)
---@param skip fun(statement: tsl.MoveStatement)
local function rebind(analysis, source, whole, froms, exported, edit, skip)
  local claimed, lines = {}, vim.split(source, '\n', { plain = true })

  --- Whether `sym` cannot be called `name`, which is to mean the module `what`.
  local function keeps(sym, name, what)
    local other = sym.vis == 'member' -- a name of a class body: any `x.name` may be that one
      or claimed[name] and claimed[name] ~= what
      or exported(sym.name)
      or source:find('["\']' .. vim.pesc(sym.name) .. '["\']') ~= nil -- `__all__`, `getattr`
      or vim.iter(sym.defs):any(function(def)
        return not def.imp
      end)
      or vim.iter(analysis.symbols):any(function(s)
        return s ~= sym and s.name == name and (s.vis ~= 'member' or vim.iter(s.defs):any(function(def)
          return lines[def.row + 1]:sub(def.col, def.col) ~= '.' -- `log = 1` in a class, not `self.log = 1`
        end))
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
    local todo, sure = {}, analysis ~= nil
    for i, name in pairs(analysis and from.names or {}) do
      local import = analysis.imports[i]
      if import.item then -- `from a import b as c`
        local item = vim.iter(analysis.occs):find(function(occ)
          return occ.imp == i and occ.sym.name == import.item
        end)
        sure = sure and item ~= nil
        todo[#todo + 1] = { item, name }
      else
        local at = analysis:at(import.pos[1], import.pos[2])
        local sym = at and at.sym
        if not sym then
          sure = false
        elseif #(sym.imports or {}) > 1 or keeps(sym, name, from.statement.text .. '.' .. name) then
          todo[#todo + 1] = { at, name .. ' as ' .. sym.name }
        else
          for _, occ in ipairs(analysis.occs) do
            todo[#todo + 1] = occ.sym == sym and { occ, name } or nil
          end
        end
      end
    end
    for _, change in ipairs(sure and todo or {}) do
      edit(change[1].row, change[1].col, change[1].end_col, change[2])
    end
    if sure then
      edit_path(from.statement, from.statement.text)
    else
      skip(from.statement)
    end
  end

  local by_sym = {}
  for _, statement in ipairs(whole) do
    local occ = analysis and analysis:at(statement.pos[1], statement.pos[2])
    if occ then
      by_sym[occ.sym] = by_sym[occ.sym] or {}
      table.insert(by_sym[occ.sym], statement)
    elseif statement.text ~= statement.path then
      skip(statement)
    end
  end
  for sym, statements in pairs(by_sym) do
    -- the first name of the paths, and whether nothing but that name was imported
    local first, bare, changed = nil, true, 0
    local blocked, sure, own = false, true, {}
    for _, s in ipairs(statements) do
      own[s.pos[1] .. ':' .. s.pos[2]] = true
      bare = bare and s.path == sym.name
      if s.text ~= s.path then
        changed = changed + 1
        first = s.text:match('^[^.]+')
        if first ~= sym.name then
          -- (`global helper` has no room for `pkg.helper`)
          blocked = keeps(sym, first, s.text:find('.', 1, true) and first .. '.' or s.text) or blocked
            or s.path == sym.name and s.text ~= first
        end
      end
    end
    local leaves = vim.iter(statements):any(function(s)
      return s.text:match('^[^.]+') ~= sym.name
    end)
    for _, i in ipairs(leaves and sym.imports or {}) do
      local pos = analysis.imports[i].path_pos
      blocked = blocked or not own[pos[1] .. ':' .. pos[2]]
    end

    local uses = {}
    for n, occ in ipairs(changed > 0 and analysis.occs or {}) do
      if occ.sym == sym and not occ.imp then
        local best, last
        for _, s in ipairs(statements) do
          local at, k = occ, n
          for part in s.path:gmatch('%.([^.]+)') do
            local following = analysis.occs[k + 1]
            local same = at and following and following.sym.name == part and following.sym.vis == 'member'
            local joined = same and following.row == at.row and following.col == at.end_col + 1
            sure = sure and (joined or not same) -- a chain over several lines
            at, k = joined and following or nil, k + 1
          end
          if at and (not best or #s.path > #best.path) then
            best, last = s, at
          end
        end
        if best and best.text ~= best.path then
          uses[#uses + 1] = { occ, last, best.text }
        end
        blocked = blocked or not best and leaves
      end
    end
    if changed > 0 and (not sure or blocked and not bare) then
      for _, s in ipairs(statements) do
        if s.text ~= s.path then
          skip(s)
        end
      end
    elseif changed > 0 then
      for _, s in ipairs(statements) do
        edit_path(s, blocked and s.text ~= s.path and s.text .. ' as ' .. sym.name or s.text)
      end
      for _, use in ipairs(blocked and {} or uses) do
        edit(use[1].row, use[1].col, use[2].end_col, use[3])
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
  for at in pairs(modules) do
    local package, name = dirname(at), basename(at)
    local bound = before.dirs[package] and renamed(mv, at) and (binding(mv, at) or 'star')
    local init = package .. '/__init__.py'
    for _, sym in ipairs(bound == 'star' and (before.names[name] or {})[init] or {}) do
      local use = sym.vis == 'extern' and #sym.defs == 0 and vim.iter(sym.refs):find(function(ref)
        return not ref.imp
      end)
      if use then
        found(init, use, {})
      end
    end
    -- (a name that `__init__.py` binds by itself is there after the move, too)
    for file, syms in pairs(bound == 'star' and before.names[name] or {}) do
      local entry = before.files[file]
      for _, sym in ipairs(langs.group(entry.lang) == 'python' and syms or {}) do
        for _, ref in ipairs(sym.vis == 'member' and sym.refs or {}) do
          local imports = {}
          for _, i in ipairs(ref.at == 'imp' and not ref.imp and ref.via or {}) do
            local import = entry.imports[i]
            local item = item_of(import)
            local path = item and join(import.path, item) or import.path
            local files, rest = index.resolve_path(before, file, path)
            for thing in pairs(#rest == 0 and things(files, path) or {}) do
              local start = module_path(thing)
              if start == package or ref.deep and ref.recv == basename(package) and inside(start, package) then
                imports[#imports + 1] = import
              end
            end
          end
          if #imports > 0 then
            found(file, ref, imports)
          end
        end
      end
    end
  end
end

--- The edits that keep imports in step with files or folders that move, or have moved already.
--- `idx` is left as it is.
-- ponytail: `pkg.util.x` with nothing but `import pkg` is counted, not edited.
---@param idx tsl.Index up to date with the disk
---@param moves table<string, string> old to new absolute paths
---@param known? table<string, true> files the index listed before the move: their own imports are
--- edited even where it does not look now (ignored by git, outside of the project)
---@return tsl.Move
function M.edits(idx, moves, known)
  local mv = mover(idx, moves, known or {})
  local before, hides = mv.before, hidden_dirs(mv)
  local out = { edits = {}, skipped = 0, captured = {}, configs = {} }
  local python, users, configs, seen_dirs, skipped = {}, {}, {}, {}, {}

  local function key_of(file, pos)
    return file .. ':' .. pos[1] .. ':' .. pos[2]
  end
  local function skip(file, pos)
    local key = key_of(file, pos)
    out.skipped = out.skipped + (skipped[key] and 0 or 1)
    skipped[key] = true
  end

  local function editor(file)
    return function(row, col, end_col, text)
      out.edits[file] = out.edits[file] or {}
      table.insert(out.edits[file], { row = row, col = col, end_col = end_col, text = text })
    end
  end

  for from, entry in pairs(before.files) do
    local group, to = langs.group(entry.lang), mv.map(from)
    local statements, taken = {}, false
    for i, import in ipairs(DIR_FILE[group] and entry.imports or {}) do
      local pos = import.path_pos
      if pos then
        local key = pos[1] .. ':' .. pos[2]
        local s = statements[key]
        -- `./logo.svg?raw`: what follows the path is for the bundler
        local path = group == 'ecma' and import.path:match('^[^?]*') or import.path
        if not s or #path > #s.path then -- `import a.b` is one of `a` as well
          local quote = (pos[3] - pos[2] - #import.path) / 2
          s = { path = path, pos = { pos[1], pos[2] + quote, pos[2] + quote + #path }, imports = {} }
          statements[key] = s
        end
        if path == s.path then
          table.insert(s.imports, i)
        end
      end
    end

    local job = { whole = {}, froms = {}, changed = false }
    for _, s in pairs(statements) do
      local first, items, names = entry.imports[s.imports[1]], {}, {}
      for _, i in ipairs(group == 'python' and s.imports or {}) do
        local import = entry.imports[i]
        items[i] = item_of(import) and import or nil
        for file in pairs(things(index.resolve(before, from, s.path), s.path)) do
          users[file] = users[file] or {}
          -- (`import pkg.m` binds `pkg` here, that is no name of m.py)
          table.insert(users[file], { file = from, name = import.name and (item_of(import) or '') })
        end
      end
      if next(items) then
        s.text, names = respell_from(mv, from, to, s.path, items)
      else
        s.text = respell(mv, from, to, group, s.path)
        if group == 'python' and first.name and s.text ~= s.path and shadowed(mv, from, to, s.path) then
          s.text = nil
        end
      end
      if not s.text then
        skip(from, s.pos)
        s.text, names = s.path, {}
      elseif s.text == s.path then
        taken = taken or captured(mv, from, to, group, s.path) or group == 'python' and hidden(mv, hides, from, to, s.path)
        for _, import in pairs(items) do
          taken = taken or hidden(mv, hides, from, to, join(s.path, item_of(import)))
        end
      end
      if next(names) then
        table.insert(job.froms, { statement = s, names = names })
      elseif group == 'python' and first.tail then
        table.insert(job.whole, s)
        job.changed = job.changed or s.text ~= s.path
      elseif s.text ~= s.path then
        editor(from)(s.pos[1], s.pos[2], s.pos[3], s.text)
      end
    end
    if job.changed or #job.froms > 0 then
      python[from] = job
    end
    out.captured[#out.captured + 1] = taken and from or nil

    local dir = dirname(from)
    if group == 'ecma' and not seen_dirs[dir] then
      seen_dirs[dir] = true
      for _, rule in ipairs((index.config_paths(before, dir))) do
        for _, target in ipairs(rule.targets) do
          local named = { [target:match('^(.*)/[^/]*%*') or target] = true }
          if not target:find('*', 1, true) then
            named = vim.tbl_extend('force', named, index.resolve(before, from, relative(dir, target)))
          end
          for path in pairs(named) do
            local _, moved = mv.map(path)
            configs[rule.source] = configs[rule.source] or moved and moved ~= select(2, mv.map(rule.source)) or nil
          end
        end
      end
    end
  end

  for from, job in pairs(python) do
    local lines = symbols.read_lines(from, nil, 0, 1e7)
    lines = #lines > 0 and lines or symbols.read_lines((mv.map(from)), nil, 0, 1e7)
    local source = table.concat(lines, '\n')
    local ok, analysis = pcall(index.analyze_text, source, 'python')
    ok = ok and analysis ~= nil and vim.deep_equal(analysis.imports, before.files[from].imports)
    local module = basename(module_path(from))
    rebind(ok and analysis or nil, source, job.whole, job.froms, function(name)
      for file, syms in pairs(before.names[name] or {}) do -- `module.name` after `from pkg import module`
        for _, sym in ipairs(file ~= from and syms or {}) do
          for _, ref in ipairs(sym.refs) do
            if ref.at == 'imp' and (ref.recv == module or vim.iter(ref.via or {}):any(function(i)
              return before.files[file].imports[i].item == module
            end)) then
              return true
            end
          end
        end
      end
      return vim.iter(users[from] or {}):any(function(user)
        return user.file ~= from
          and (not user.name or user.name == name or vim.iter((before.names[name] or {})[user.file] or {}):any(function(sym)
            return sym.vis == 'member'
          end))
      end)
    end, editor(from), function(statement)
      skip(from, statement.pos)
    end)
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

return M
