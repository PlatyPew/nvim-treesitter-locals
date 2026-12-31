-- What to edit to rename the symbol under the cursor, why it cannot be renamed, and how many occurrences are
-- left alone since nothing tells whether they are meant. The command is in rename.lua, the name of a module in
-- rename_module.lua.

local api = vim.api
local locals = require('nvim-treesitter-locals.locals')
local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')
local spaces = require('nvim-treesitter-locals.spaces')
local short = require('nvim-treesitter-locals.ui').short
local locations = require('nvim-treesitter-locals.locations')
local places = require('nvim-treesitter-locals.places')
local links = require('nvim-treesitter-locals.links')
local lookup = require('nvim-treesitter-locals.lookup')

local analysis_of = locations.analysis_of
local collect = locations.collect
local in_scope = locations.in_scope
local is_def = locations.is_def
local is_exported = locations.is_exported
local name_node = locations.name_node
local origin = locations.origin
local read_lines = locations.read_lines
local real = locations.real
local real_def = locations.real_def
local same_ns = locations.same_ns
local sorted = locations.sorted
local text_of = locations.text_of

local defined = places.defined
local entity = places.entity
local has_globals = places.has_globals
local home = places.home
local is_namespace = places.is_namespace
local passed_on = places.passed_on

local root_of = links.root_of

local linked = lookup.linked
local with_aliases = lookup.with_aliases
local with_index = lookup.with_index

local M = {}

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
      and read_lines(file, bufnr, scope[1], scope[4] == 0 and scope[3] - 1 or scope[3])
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
---@return integer[][] row and column of each
local function documented(file, bufnr, sym, lang)
  local out, row = {}, sym.scope[1] - 1
  local pack, def = langs.get(lang), sym.defs[1]
  if pack.documented and def then
    local range = { def.row, def.col, def.row, def.end_col }
    local tree = locals.parser(bufnr):language_for_range(range):tree_for_range(range)
    local node = tree and tree:root():named_descendant_for_range(unpack(range))
    return node and pack.documented(node, bufnr) or {}
  end
  if
    read_lines(file, bufnr, row + 1, row + 1)[1]
      :sub(1, sym.scope[2])
      :find('%f[%w_]function%f[^%w_]')
  then
    return out -- the comment is about the function around this one
  end
  local line = row >= 0 and read_lines(file, bufnr, row, row)[1] or ''
  while line:find('^%s*%-%-') do
    local col = line:match('^%s*%-%-%-%s?@param%s+()' .. sym.name .. '%f[^%w_]')
    if col then
      out[#out + 1] = { row, col - 1 }
    end
    row = row - 1
    line = row >= 0 and read_lines(file, bufnr, row, row)[1] or ''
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
              return cb(('"%s" already exists in %s'):format(new_name, short(path)))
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
        return cb(('"%s" is not visible in %s, which uses it'):format(new_name, short(loc.file)))
      end
    end
    for _, loc in ipairs(idx and edits or {}) do -- another program may write while the index is brought up to date
      local e = idx.files[loc.file]
      if e.sec and index.stamp(loc.file) ~= ('%d.%d.%d'):format(e.sec, e.nsec, e.size) then
        return cb(('%s has changed, rename cancelled: try again'):format(short(loc.file)))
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
            here and '' or ' in ' .. short(path)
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
    local function mentioned(path, buf, places) -- in a comment
      for _, at in ipairs(places) do
        edits[#edits + 1] = {
          file = path,
          bufnr = buf,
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
    if
      (analysis.lang == 'lua' or pack.documented)
      and sym.vis == 'local'
      and sym.kind == 'parameter'
    then
      mentioned(file, bufnr, documented(file, bufnr, sym, analysis.lang))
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
      local text = table.concat(read_lines(path, loc.bufnr, 0, 1e7), '\n')
      local places, more = pack.in_docs(
        text,
        idx and idx.files[path] and idx.files[path].lang or analysis.lang,
        sym.name,
        loc.vis == 'member'
      )
      skipped = skipped + more
      mentioned(path, loc.bufnr, places)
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

-- For the other files.
M.unread_of = unread_of

return M
