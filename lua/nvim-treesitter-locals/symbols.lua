-- What an editor asks about the symbol under the cursor: its definition, references, a rename,
-- its documentation, and symbol outlines. Answers combine the buffer's symbol table with the
-- workspace index. Functions taking `cb` may answer later (the index builds in the background).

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
local definition = require('nvim-treesitter-locals.definition')

local module_name = index.module_name

local analysis_of = locations.analysis_of
local collect = locations.collect
local in_scope = locations.in_scope
local is_class = locations.is_class
local is_def = locations.is_def
local is_exported = locations.is_exported
local is_function = locations.is_function
local name_node = locations.name_node
local origin = locations.origin
local real = locations.real
local real_def = locations.real_def
local same_ns = locations.same_ns
local sorted = locations.sorted
local text_of = locations.text_of

local defined = places.defined
local defs_at = places.defs_at
local entity = places.entity
local find = places.find
local has_globals = places.has_globals
local home = places.home
local included = places.included
local is_namespace = places.is_namespace
local locate = places.locate
local pack_of = places.pack_of
local passed_on = places.passed_on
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
      out[#out + 1] = { row, col - 1 }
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
      local text = table.concat(M.read_lines(path, loc.bufnr, 0, 1e7), '\n')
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
