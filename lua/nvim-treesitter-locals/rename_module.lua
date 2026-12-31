-- The module whose name is under the cursor in an import, and what to edit when that and its file get another
-- name. The imports themselves are the work of move.lua.

local api = vim.api
local locals = require('nvim-treesitter-locals.locals')
local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')
local short = require('nvim-treesitter-locals.ui').short
local locations = require('nvim-treesitter-locals.locations')
local places = require('nvim-treesitter-locals.places')
local lookup = require('nvim-treesitter-locals.lookup')
local rename_symbol = require('nvim-treesitter-locals.rename_symbol')

local module_name = index.module_name

local origin = locations.origin
local real = locations.real

local find = places.find
local locate = places.locate

local with_index = lookup.with_index

local prepare_rename = rename_symbol.prepare_rename
local unread_of = rename_symbol.unread_of

local M = {}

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
    local use = target and prepare_rename(bufnr, pos)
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

return M
