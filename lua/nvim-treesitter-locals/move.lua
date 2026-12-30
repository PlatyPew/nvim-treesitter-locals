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
---@return tsl.MoveView
local function view(idx, rename, at)
  local out = { root = idx.root, files = {}, names = {}, dirs = {}, at = at }
  local new = {}
  for path, entry in pairs(idx.files) do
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
  return out
end

---@param idx tsl.Index
---@param moves table<string, string>
---@return tsl.Mover
local function mover(idx, moves)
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

  local before = view(idx, function(path)
    local old = back(path)
    return (old == path or not idx.files[old]) and old or nil -- a buffer still has the old name
  end, mapper(done))
  for old in pairs(done) do -- gone to where the index does not look
    local lang = not before.files[old] and language(old)
    if lang and DIR_FILE[langs.group(lang)] then
      before.files[old] = { lang = lang, syms = {}, funcs = {}, imports = {}, bases = {} }
    end
  end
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
  local file = group == 'lua' and only(files)
  local lua = file and lua_dir(root, file)
  if lua then
    add(lua, function(at)
      return lua_dir(root, at)
    end)
  end
  return out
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

  local touched = false
  for thing in pairs(things(files, path)) do
    touched = touched or mv.map(thing) ~= thing
  end
  if rel and not file then -- a stylesheet or the like, which has no entry in the index
    touched = touched or mv.map(list[1].at) ~= list[1].at
    for old in pairs(mv.moves) do
      if next(files) == nil and vim.startswith(old, list[1].at .. '.') then
        return nil
      end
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
      if text then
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
  -- `import random` in a helper.py that becomes random.py
  if group == 'python' and basename(from) ~= basename(to) and not was[from] then
    for _, way in ipairs(ways({ before = mv.after, after = mv.after, map = mv.map, moves = {} }, to, to, group, path, {})) do
      if module_at(mv.after, way.at) == to then
        return true
      end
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

  local function join(module, name)
    return module .. (module:find('%.$') and '' or '.') .. name
  end
  local target, others, names, wanted = nil, false, {}, {}
  for i, import in pairs(imports) do
    local name = import.item or import.name
    local at = package and package .. '/' .. name
    local own = package and (before.names[name] or {})[package .. '/__init__.py'] or {}
    local attribute = vim.iter(own):any(function(sym)
      return vim.iter(sym.defs):any(function(def)
        return sym.vis ~= 'member' and not def.imp
      end)
    end)
    local file = at and not attribute and (module_at(before, at) or before.dirs[at] and at)
    if file then
      local new = mv.map(file)
      local module = new:gsub('%.py$', ''):gsub('/__init__$', '')
      if target and target ~= dirname(module) or not dotted(basename(module)) then
        return nil
      end
      target = dirname(module)
      names[i] = basename(module) ~= name and basename(module) or nil
      wanted[basename(module)] = new ~= at and before.files[file] and new or nil
    else
      others = true
      local files, rest = index.resolve_path(before, from, join(path, name))
      for thing in pairs(not package and #rest == 0 and things(files, name) or {}) do
        if mv.map(thing) ~= thing then
          return nil
        end
      end
    end
  end
  if not target or target == package and dirname(from) == dirname(to) then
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
---@return integer skipped
local function rebind(analysis, source, whole, froms, exported, edit)
  local skipped, claimed = 0, {}

  --- Whether `sym` cannot be called `name`, which is to mean the module `what`.
  local function keeps(sym, name, what)
    local other = claimed[name] and claimed[name] ~= what
      or exported(sym.name)
      or source:find('["\']' .. vim.pesc(sym.name) .. '["\']') ~= nil -- `__all__`, `getattr`
      or vim.iter(sym.defs):any(function(def)
        return not def.imp
      end)
      or vim.iter(analysis.symbols):any(function(s)
        return s ~= sym and s.name == name and s.vis ~= 'member'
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
        elseif #sym.imports > 1 or keeps(sym, name, from.statement.text .. '.' .. name) then
          todo[#todo + 1] = { at, name .. ' as ' .. sym.name }
        else
          for _, occ in ipairs(analysis.occs) do
            todo[#todo + 1] = occ.sym == sym and { occ, name } or nil
          end
        end
      end
    end
    skipped = skipped + (sure and 0 or 1)
    for _, change in ipairs(sure and todo or {}) do
      edit(change[1].row, change[1].col, change[1].end_col, change[2])
    end
    if sure then
      edit_path(from.statement, from.statement.text)
    end
  end

  local by_sym = {}
  for _, statement in ipairs(whole) do
    local occ = analysis and analysis:at(statement.pos[1], statement.pos[2])
    if occ then
      by_sym[occ.sym] = by_sym[occ.sym] or {}
      table.insert(by_sym[occ.sym], statement)
    elseif statement.text ~= statement.path then
      skipped = skipped + 1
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
      skipped = skipped + changed
    elseif changed > 0 then
      for _, s in ipairs(statements) do
        edit_path(s, blocked and s.text ~= s.path and s.text .. ' as ' .. sym.name or s.text)
      end
      for _, use in ipairs(blocked and {} or uses) do
        edit(use[1].row, use[1].col, use[2].end_col, use[3])
      end
    end
  end
  return skipped
end

--- The edits that keep imports in step with files or folders that move, or have moved already.
--- `idx` is left as it is.
-- ponytail: only an import of a file the index knows is followed through an alias; a stylesheet or
-- the like is followed through relative paths alone.
---@param idx tsl.Index up to date with the disk
---@param moves table<string, string> old to new absolute paths
---@return tsl.Move
function M.edits(idx, moves)
  local mv = mover(idx, moves)
  local before = mv.before
  local out = { edits = {}, skipped = 0, captured = {}, configs = {} }
  local python, users, configs, seen_dirs = {}, {}, {}, {}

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
        if not s or #import.path > #s.path then -- `import a.b` is one of `a` as well
          local quote = (pos[3] - pos[2] - #import.path) / 2
          s = { path = import.path, pos = { pos[1], pos[2] + quote, pos[3] - quote }, imports = {} }
          statements[key] = s
        end
        if import.path == s.path then
          table.insert(s.imports, i)
        end
      end
    end

    local job = { whole = {}, froms = {}, changed = false }
    for _, s in pairs(statements) do
      local first, items, names = entry.imports[s.imports[1]], {}, {}
      for _, i in ipairs(group == 'python' and s.imports or {}) do
        local import = entry.imports[i]
        items[i] = import.name and not import.tail and (import.item or not import.alias) and import or nil
        for file in pairs(things(index.resolve(before, from, s.path), s.path)) do
          users[file] = users[file] or {}
          table.insert(users[file], { file = from, name = import.item or import.name })
        end
      end
      if next(items) then
        s.text, names = respell_from(mv, from, to, s.path, items)
      else
        s.text = respell(mv, from, to, group, s.path)
      end
      if not s.text then
        out.skipped = out.skipped + 1
        s.text, names = s.path, {}
      elseif s.text == s.path then
        taken = taken or captured(mv, from, to, group, s.path)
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
    out.skipped = out.skipped + rebind(ok and analysis or nil, source, job.whole, job.froms, function(name)
      return vim.iter(users[from] or {}):any(function(user)
        return user.file ~= from and (not user.name or user.name == name or (before.names[name] or {})[user.file] ~= nil)
      end)
    end, editor(from))
  end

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
