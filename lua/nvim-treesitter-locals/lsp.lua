-- An LSP server that runs inside Neovim and answers from treesitter. With it attached, the
-- regular `vim.lsp.buf.*` functions, LSP pickers and default LSP keymaps work in buffers that
-- have no language server. For each request it stands down when a real server can answer.

local api = vim.api
local uv = vim.uv
local index = require('nvim-treesitter-locals.index')
local move = require('nvim-treesitter-locals.move')
local symbols = require('nvim-treesitter-locals.symbols')
local ui = require('nvim-treesitter-locals.ui')

local M = {}

M.name = 'ts-locals'

-- capture kind -> LSP SymbolKind
local KINDS = {
  file = 1,
  import = 2,
  namespace = 3,
  class = 5,
  type = 5,
  method = 6,
  field = 8,
  enum = 10,
  interface = 11,
  constructor = 9,
  ['function'] = 12,
  var = 13,
  parameter = 13,
  label = 13,
  macro = 14,
  constant = 22, -- (of an enum)
}

--- Whether a language server other than ours answers `method` for the buffer.
---@param bufnr integer
---@param method string
---@return boolean
function M.has_server(bufnr, method)
  -- (with `method` it would ask ours, too, which asks this)
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
    if client.name ~= M.name and client:supports_method(method, bufnr) then
      return true
    end
  end
  return false
end

local last, last_uri ---@type string?, string? thousands of locations in a row may be in one file

---@param loc tsl.Location
local function uri_of(loc)
  if loc.bufnr then
    return vim.uri_from_bufnr(loc.bufnr)
  elseif loc.file ~= last then
    last, last_uri = loc.file, vim.uri_from_fname(loc.file)
  end
  return last_uri
end

-- Positions are byte columns: the server negotiates the utf-8 position encoding.
---@param loc tsl.Location
local function range_of(loc)
  return {
    start = { line = loc.row, character = loc.col },
    ['end'] = { line = loc.row, character = loc.end_col },
  }
end

--- A location as the protocol has it.
---@param loc tsl.Location
---@return lsp.Location
function M.location(loc)
  return { uri = uri_of(loc), range = range_of(loc) }
end

--- The edit that renames every location to `new_name`.
---@param locs tsl.Location[]
---@param new_name string
---@return lsp.WorkspaceEdit
function M.workspace_edit(locs, new_name)
  local changes = {}
  for _, loc in ipairs(locs) do
    local uri = uri_of(loc)
    changes[uri] = changes[uri] or {}
    table.insert(changes[uri], { range = range_of(loc), newText = loc.text or new_name })
  end
  return { changes = changes }
end

--- The edits of a `tsl.Move`.
---@param edits table<string, tsl.MoveEdit[]> by path
---@return lsp.WorkspaceEdit
local function move_edits(edits)
  local changes = {}
  for path, list in pairs(edits) do
    changes[vim.uri_from_fname(path)] = vim.tbl_map(function(e)
      return { range = range_of(e), newText = e.text }
    end, list)
  end
  return { changes = changes }
end

---@param edits table<string, tsl.MoveEdit[]> by path
local function apply(edits)
  vim.lsp.util.apply_workspace_edit(move_edits(edits), 'utf-8')
end

--- Nest an outline by declaration ranges.
---@param bufnr integer
---@return lsp.DocumentSymbol[]
local function document_symbols(bufnr)
  local function at(row, col)
    return row * 2 ^ 32 + col
  end
  local decls = {} ---@type { loc: tsl.Location, name: number, first: number, last: number }[]
  for i, loc in ipairs(symbols.document(bufnr)) do
    local name, range, cols =
      at(loc.row, loc.col),
      loc.range or { loc.row, loc.row },
      loc.occ.cols or { loc.col, loc.end_col }
    decls[i] = {
      loc = loc,
      name = name,
      first = math.min(at(range[1], cols[1]), name),
      last = math.max(at(range[2], cols[2]), name),
    }
  end
  table.sort(decls, function(a, b)
    if a.first ~= b.first then
      return a.first < b.first
    elseif a.last ~= b.last then
      return a.last > b.last
    end
    return a.name < b.name
  end)

  local top = {}
  -- the declarations around a place, each with all the names it declares: `typedef struct { .. } A, *B;`
  local stack = {} ---@type { first: number, last: number, [integer]: { name: number, item: table } }[]
  for _, decl in ipairs(decls) do
    local loc = decl.loc
    local first, last =
      math.min(loc.range and loc.range[1] or loc.row, loc.row),
      math.max(loc.range and loc.range[2] or loc.row, loc.row)
    local last_line = api.nvim_buf_get_lines(bufnr, last, last + 1, false)[1] or ''
    local item = {
      name = loc.name,
      kind = KINDS[loc.kind] or 13,
      range = {
        start = { line = first, character = 0 },
        ['end'] = { line = last, character = math.max(#last_line, loc.end_col) },
      },
      selectionRange = range_of(loc),
      children = {},
    }
    while #stack > 0 and stack[#stack].last < decl.last do
      stack[#stack] = nil
    end
    local same = stack[#stack]
    same = same and same.first == decl.first and same.last == decl.last and same or nil
    local around = stack[#stack - (same and 1 or 0)]
    local owner = around and around[1].item
    for _, other in ipairs(around or {}) do -- `A struct { .. }; B struct { .. }`: what follows a name is its own
      owner = other.name < decl.first and other.item or owner
    end
    if not owner and loc.kind == 'constant' then
      item.kind = 14 -- no value of an enum: `const` in a language without a pack
    end
    local twice = same and not (loc.occ.cols or {}).error and same[#same].item -- `typedef struct Tag { .. } Tag;`
    if not (twice and twice.name == item.name and twice.kind == item.kind) then
      table.insert(owner and owner.children or top, item)
      if not same then
        same = { first = decl.first, last = decl.last }
        stack[#stack + 1] = same
      end
      same[#same + 1] = { name = decl.name, item = item }
    end
  end
  return top
end

--- Request handlers: `handler(bufnr, params, reply, dropped)` where `reply(result, error_message)`, and
--- `dropped()` tells whether the request was cancelled.
local handlers = {}

for _, kind in ipairs({ 'definition', 'declaration', 'implementation' }) do
  handlers['textDocument/' .. kind] = function(bufnr, params, reply)
    symbols[kind](bufnr, { params.position.line, params.position.character }, function(locs)
      reply(vim.tbl_map(M.location, locs))
    end)
  end
end

handlers['textDocument/typeDefinition'] = function(bufnr, params, reply)
  symbols.type_definition(bufnr, { params.position.line, params.position.character }, function(locs)
    reply(vim.tbl_map(M.location, locs))
  end)
end

handlers['textDocument/references'] = function(bufnr, params, reply)
  local kind = params.context and params.context.includeDeclaration and 'references' or 'usages'
  symbols[kind](bufnr, { params.position.line, params.position.character }, function(locs)
    reply(vim.tbl_map(M.location, locs))
  end)
end

handlers['textDocument/documentHighlight'] = function(bufnr, params, reply)
  reply(vim.tbl_map(function(loc)
    return { range = range_of(loc), kind = loc.def and 3 or 2 }
  end, symbols.highlights(bufnr, { params.position.line, params.position.character })))
end

handlers['textDocument/prepareRename'] = function(bufnr, params, reply)
  local pos = { params.position.line, params.position.character }
  symbols.module_at(bufnr, pos, function(module, err)
    local loc = module or not err and symbols.prepare_rename(bufnr, pos)
    reply(loc and { range = range_of(loc), placeholder = loc.name } or nil, err)
  end)
end

handlers['textDocument/rename'] = function(bufnr, params, reply)
  local pos = { params.position.line, params.position.character }
  symbols.module_at(bufnr, pos, function(module, module_err)
    if module or module_err then
      -- done here and not by the client: only then can we tell what became of it
      return M.rename_module(bufnr, pos, params.newName, function(err)
        reply(not err and {} or nil, err)
      end)
    end
    symbols.rename(
      bufnr,
      pos,
      params.newName,
      function(err, locs, skipped, unread, overrides, file, macros)
        local edit = locs and M.workspace_edit(locs, params.newName) or nil
        if edit then
          ui.renamed(
            #locs,
            vim.tbl_count(edit.changes),
            skipped,
            unread,
            overrides,
            file,
            params.newName,
            macros
          )
        end
        reply(edit, err)
      end
    )
  end)
end

handlers['textDocument/hover'] = function(bufnr, params, reply)
  symbols.hover(bufnr, { params.position.line, params.position.character }, function(hover)
    reply(hover and { contents = ui.markdown(hover) } or nil)
  end)
end

handlers['textDocument/documentSymbol'] = function(bufnr, _, reply)
  reply(document_symbols(bufnr))
end

handlers['workspace/symbol'] = function(bufnr, params, reply, dropped)
  symbols.workspace(bufnr, params.query or '', function(locs)
    reply(vim.tbl_map(function(loc)
      return { name = loc.name, kind = KINDS[loc.kind] or 13, location = M.location(loc) }
    end, locs))
  end, dropped)
end

---@param loc tsl.Location a function, with the rows of its declaration in `range`
---@return lsp.CallHierarchyItem
local function call_item(loc)
  local last = math.max(loc.range and loc.range[2] or loc.row, loc.row)
  return {
    name = loc.name,
    kind = KINDS[loc.kind] or 12,
    uri = uri_of(loc),
    range = {
      start = { line = math.min(loc.range and loc.range[1] or loc.row, loc.row), character = 0 },
      ['end'] = { line = last, character = last == loc.row and loc.end_col or 0 },
    },
    selectionRange = range_of(loc),
  }
end

--- Buffer (loaded on demand) and position a call hierarchy item stands for.
---@param item lsp.CallHierarchyItem
local function item_origin(item)
  local bufnr = vim.uri_to_bufnr(item.uri)
  vim.fn.bufload(bufnr)
  return bufnr, { item.selectionRange.start.line, item.selectionRange.start.character }
end

handlers['textDocument/prepareCallHierarchy'] = function(bufnr, params, reply)
  symbols.functions(bufnr, { params.position.line, params.position.character }, function(locs)
    reply(#locs > 0 and vim.tbl_map(call_item, locs) or nil)
  end)
end

handlers['callHierarchy/incomingCalls'] = function(_, params, reply)
  local bufnr, pos = item_origin(params.item)
  symbols.incoming_calls(bufnr, pos, function(calls)
    reply(vim.tbl_map(function(call)
      return { from = call_item(call.item), fromRanges = vim.tbl_map(range_of, call.ranges) }
    end, calls))
  end)
end

handlers['callHierarchy/outgoingCalls'] = function(_, params, reply)
  local bufnr, pos = item_origin(params.item)
  symbols.outgoing_calls(bufnr, pos, function(calls)
    reply(vim.tbl_map(function(call)
      return { to = call_item(call.item), fromRanges = vim.tbl_map(range_of, call.ranges) }
    end, calls))
  end)
end

--- Clients jump to the start of `range`, so it is that of the name.
---@param loc tsl.Location
---@return lsp.TypeHierarchyItem
local function type_item(loc)
  return {
    name = loc.name,
    kind = KINDS[loc.kind] or 5,
    uri = uri_of(loc),
    range = range_of(loc),
    selectionRange = range_of(loc),
  }
end

handlers['textDocument/prepareTypeHierarchy'] = function(bufnr, params, reply)
  symbols.types(bufnr, { params.position.line, params.position.character }, function(locs)
    reply(#locs > 0 and vim.tbl_map(type_item, locs) or nil)
  end)
end

for _, kind in ipairs({ 'supertypes', 'subtypes' }) do
  handlers['typeHierarchy/' .. kind] = function(_, params, reply)
    local bufnr, pos = item_origin(params.item)
    symbols[kind](bufnr, pos, function(locs)
      reply(vim.tbl_map(type_item, locs))
    end)
  end
end

--- The path of a URI, free of symlinks but for its last part; it need not exist.
---@param uri string
---@return string
local function path_of(uri)
  local function real(path)
    local dir = vim.fs.dirname(path)
    return dir == path and path
      or vim.fs.joinpath(uv.fs_realpath(dir) or real(dir), vim.fs.basename(path))
  end
  return real(index.absolute('/', vim.uri_to_fname(uri)))
end

---@param client vim.lsp.Client
---@param path string
---@return string? its workspace folder that `path` is in
local function folder_of(client, path)
  for _, folder in ipairs(client.workspace_folders or {}) do
    local dir = uv.fs_realpath(vim.uri_to_fname(folder.uri))
    if dir and vim.startswith(path, dir .. '/') then
      return dir
    end
  end
end

--- Whether another server takes care of a renamed file or folder: `get_clients` does not look at the
--- filters. One that only wants to hear of it counts, it may send edits of its own (lua_ls does).
---@param old string
---@param new string
---@return boolean
local function handled(old, new)
  local kind = vim.fn.isdirectory(old) + vim.fn.isdirectory(new) > 0 and 'folder' or 'file'
  local path = old:lower() -- a filter may ignore the case: when in doubt, the file is theirs
  for _, client in ipairs(vim.lsp.get_clients()) do
    local dir = client.name ~= M.name and folder_of(client, old)
    local ops = dir and vim.tbl_get(client, 'server_capabilities', 'workspace', 'fileOperations')
      or {}
    for _, op in ipairs({ ops.willRename or {}, ops.didRename or {} }) do
      for _, filter in ipairs(op.filters or {}) do
        local ok, glob = pcall(vim.glob.to_lpeg, filter.pattern.glob:lower())
        -- a glob may be meant for the whole path or the one in the folder
        local covered = not ok or glob:match(path) or glob:match(path:sub(#dir + 2))
        if covered and (filter.pattern.matches or kind) == kind then
          return true
        end
      end
    end
  end
  return false
end

--- Load the buffer of a file that is to be edited, which may fail: an error in the explorer would stop
--- the rename.
---@param path string
---@return boolean whether it can be edited
local function editable(path)
  local buf = vim.fn.bufadd(path)
  if not api.nvim_buf_is_loaded(buf) then
    local shortmess = vim.o.shortmess
    vim.o.shortmess = shortmess .. 'A' -- the message about a swap file would hold up the rename
    local ok = pcall(vim.fn.bufload, buf)
    vim.o.shortmess = shortmess
    local swap = api.nvim_buf_is_loaded(buf) and vim.fn.swapname(buf) or ''
    -- the usual name was taken: the file is open elsewhere, or was in a crash
    if not ok or swap ~= '' and not vim.endswith(swap, '.swp') then
      api.nvim_buf_delete(buf, { force = true, unload = true })
      return false
    end
  end
  return vim.bo[buf].modifiable
end

-- Files whose import edits were not saved yet: `index.stamp` of the file without them and, once it is
-- about to move, the text of the buffer. Explorers throw that buffer away.
local pending = {} ---@type table<string, { stamp: string, lines?: string[] }>

local function note_pending(path)
  pending[path] = vim.bo[vim.fn.bufadd(path)].modified and { stamp = index.stamp(path) } or nil
end

--- Rename a file on disk, save it if it has a buffer, and edit the imports of it. Tells the user what
--- was done.
---@param todo tsl.Move every file in it is `editable`
---@param old string
---@param new string
---@return string? err when nothing was changed
local function move_file(todo, old, new)
  local own = todo.edits[old]
  local buf = own and vim.fn.bufadd(old)
  local lines, modified =
    buf and api.nvim_buf_get_lines(buf, 0, -1, false), buf and vim.bo[buf].modified
  local ok, err = pcall(function()
    apply({ [old] = own }) -- first: the rename saves the file, and a hook may move its text then
    vim.lsp.util.rename(old, new)
  end)
  err = not ok and tostring(err):match('^[^\n]*') or nil
  if uv.fs_lstat(old) then
    if buf then
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.bo[buf].modified = modified
    end
    return ('%s was not renamed%s'):format(ui.short(old), err and ': ' .. err or '')
  end

  -- the file has moved, whatever a hook did then: its importers have to follow
  if err then
    vim.bo[vim.fn.bufadd(old)].buflisted = false -- `:saveas` left the old name behind
    ui.warn(
      (vim.bo[vim.fn.bufadd(new)].modified and ui.short(new) .. ' is not saved, use :w!: ' or '')
        .. err
    )
  end
  todo.edits[old] = nil
  apply(todo.edits)
  local files = vim.tbl_keys(todo.edits)
  vim.tbl_map(note_pending, files)
  ui.moved(
    files,
    todo,
    ('Renamed %s to %s on disk, u does not undo that.'):format(ui.short(old), ui.short(new))
  )
end

local BUDGET_NS = 10e6 -- time per event-loop turn

--- Load the files that are to be edited, a few per turn of the event loop: filetype plugins take their
--- time.
---@param paths string[]
---@param cb fun(changed: boolean) whether one is not what it was when this was called
local function load_files(paths, cb)
  local function version(path)
    return vim.fn.bufloaded(path) == 1 and api.nvim_buf_get_changedtick(vim.fn.bufadd(path))
      or index.stamp(path)
  end
  local was, i = {}, 0
  for _, path in ipairs(paths) do
    was[path] = version(path)
  end
  local function step()
    local started = uv.hrtime()
    while i < #paths and uv.hrtime() - started < BUDGET_NS do
      i = i + 1
      local path = paths[i]
      if vim.fn.bufloaded(path) == 0 and version(path) == was[path] then
        pcall(editable, path)
        was[path] = version(path)
      end
    end
    if i < #paths then
      return vim.defer_fn(step, 0)
    end
    cb(vim.iter(paths):any(function(path)
      return version(path) ~= was[path]
    end))
  end
  step()
end

--- Rename the module under `pos` and its file, when the user agrees.
---@param bufnr integer
---@param pos integer[]
---@param new_name string
---@param cb fun(err?: string) no error when it is done, or the user does not agree
function M.rename_module(bufnr, pos, new_name, cb)
  symbols.rename_module(bufnr, pos, new_name, function(err, asked, old, new)
    if not asked then
      return cb(err)
    end
    if
      vim.fn.confirm(
        ('Rename the file %s to %s?'):format(ui.short(old), ui.short(new)),
        '&Yes\n&No'
      ) ~= 1
    then
      return cb()
    end
    load_files(vim.tbl_keys(asked.edits), function()
      for path in pairs(asked.edits) do
        if not editable(path) then
          return cb(ui.short(path) .. ' cannot be modified, rename cancelled')
        end
      end
      -- files may have changed since the question; what is edited is loaded now, so the positions are
      -- those of the buffers
      symbols.rename_module(bufnr, pos, new_name, function(late, todo, old_now)
        if not todo then
          return cb(late)
        end
        local same = old_now == old
        for path in pairs(todo.edits) do
          same = same and asked.edits[path] ~= nil
        end
        if not same then
          return cb('the project has changed, rename cancelled: try again')
        end
        cb(move_file(todo, old, new))
      end)
    end)
  end)
end

--- The renames that are ours to follow.
---@param params lsp.RenameFilesParams
---@return table<string, table<string, string>> old to new paths, by project
local function moves_of(params)
  local by_root = {}
  local client = vim.lsp.get_clients({ name = M.name })[1]
  for _, file in ipairs(params.files) do
    local old, new = path_of(file.oldUri), path_of(file.newUri)
    local root = client and folder_of(client, old) and not handled(old, new) and index.root(old)
    if root and old ~= new then
      by_root[root] = by_root[root] or {}
      by_root[root][old] = new
    end
  end
  return by_root
end

--- The files that `moves` gives a new path.
---@param files table<string, any> by path
---@param moves table<string, string>
---@return table<string, string> old to new path
local function moved(files, moves)
  local map, out = move.mapper(moves), {}
  for path in pairs(files) do
    local new = map(path)
    out[path] = new ~= path and new or nil
  end
  return out
end

-- What we made of announced renames, by request and project: `edits` are those we answered with, and
-- `known` the files that move, as the index forgets the ones that go out of its sight.
local answers = {} ---@type table<string, table<string, tsl.Move>>

-- The text we gave a moved file, by its old and new path: when the move is reported again its imports
-- are right already.
local written = {} ---@type table<string, string>

--- Keep the text of the files with unsaved import edits that are about to move.
---@param moves table<string, string>
local function keep_pending(moves)
  for path in pairs(moved(pending, moves)) do
    local buf = vim.fn.bufadd(path)
    pending[path].lines = vim.bo[buf].modified and api.nvim_buf_get_lines(buf, 0, -1, false) or nil
  end
end

--- Put unsaved import edits back that were lost with the buffer of a moved file.
---@param moves table<string, string>
---@return integer lost files where that is not safe
local function restore(moves)
  local lost = 0
  for old, new in pairs(moved(pending, moves)) do
    local was, buf, can_edit = pending[old], vim.fn.bufadd(new), editable(new)
    local same = index.stamp(new) == was.stamp -- never saved, nor changed by others
    if
      not vim.bo[buf].modified
      and not vim.deep_equal(was.lines, api.nvim_buf_get_lines(buf, 0, -1, false))
    then
      if was.lines and same and can_edit then
        api.nvim_buf_set_lines(buf, 0, -1, false, was.lines)
        vim.bo[buf].buflisted = true
      elseif was.lines or same then
        lost = lost + 1
      end
    end
    pending[old] = nil
    note_pending(new)
  end
  return lost
end

-- Always a table: oil.nvim takes nil for an error and asks no other server.
handlers['workspace/willRenameFiles'] = function(_, params, reply)
  local by_root = moves_of(params)
  local waiting, late, edits, answer = vim.tbl_count(by_root), false, {}, {}
  if waiting == 0 then
    return reply({})
  end
  for root, moves in pairs(by_root) do
    keep_pending(moves)
    index.update(root, function(idx) -- (called again when the stored index was damaged)
      for old in pairs(moves) do
        late = late or not uv.fs_lstat(old)
      end
      if not late then
        keep_pending(moves) -- again: `follow` may have been busy with the rename before this one
        local todo, known, now = move.edits(idx, moves), moved(idx.files, moves), {}
        for path, list in pairs(todo.edits) do
          -- (explorers throw the buffer of a moved file away: its own imports have to wait)
          -- ponytail: loaded in one go, explorers wait for the answer anyway
          if not known[path] and editable(path) then
            now[path], edits[path] = list, list
          end
        end
        todo.known, todo.edits = known, now
        answer[root] = todo
      end
      waiting = waiting - 1
      if waiting == 0 then -- when the files have moved by now, `did_rename` does it all
        answers[vim.inspect(params.files)] = not late and answer or nil
        reply(late and {} or move_edits(edits))
      end
    end, true)
  end
end

--- Files of a project were renamed: edit what `willRenameFiles` left, or everything when it was not asked
--- or its answer not used. Imports that are right already get no edit.
---@param root string
---@param moves table<string, string>
---@param answer? tsl.Move
local function follow(root, moves, answer)
  local known =
    vim.tbl_extend('force', answer and answer.known or {}, moved(index.files(root), moves))
  local lost = restore(moves)
  local function text(path)
    return table.concat(symbols.read_lines(path, nil, 0, 1e7), '\n')
  end
  local function edit(todo)
    local map = move.mapper(moves)
    local told = answer or todo -- (once the importers are edited, they look as if they meant the file by accident)
    local files = {}
    for path in pairs(answer and answer.edits or {}) do
      files[path] = true
    end
    told.skipped = told.skipped + lost
    for path, list in pairs(todo.edits) do
      local at = map(path)
      local key, now = path .. '\n' .. at, text(at)
      local stale = path ~= at and text(path) or '' -- a buffer with the old name
      if path ~= at and written[key] == now then
        -- reported twice
      elseif stale ~= '' and stale ~= now or not editable(at) then
        told.skipped = told.skipped + #list
      else
        apply({ [at] = list })
        written[key] = text(at)
        files[at] = true
      end
    end
    files = vim.tbl_keys(files)
    vim.tbl_map(note_pending, files)
    ui.moved(files, told)
  end
  ---@param again? tsl.Index a file changed while it was loaded; given to a waiter
  local function run(again)
    index.update(root, function(idx)
      local todo = move.edits(idx, moves, known)
      if again then -- without a break now: something may unload the files each time
        return edit(todo)
      end
      -- others would go by the old imports: they wait, as they do while the index is read
      idx.updating = true
      load_files(vim.tbl_map(move.mapper(moves), vim.tbl_keys(todo.edits)), function(changed)
        local ok, err = true, nil
        if changed then
          table.insert(idx.waiters, 1, run)
        else
          ok, err = pcall(edit, todo)
        end
        local waiters = idx.waiters
        idx.updating, idx.waiters = false, {}
        if #waiters > 0 then -- (`idx` may be cleared by now: they get the one there is)
          index.update(root, function(now)
            for _, waiter in ipairs(waiters) do
              vim.schedule(function()
                waiter(now)
              end)
            end
          end)
        end
        if not ok then
          error(err, 0)
        end
      end)
    end, true)
  end
  run()
end

---@param params lsp.RenameFilesParams
local function did_rename(params)
  local key = vim.inspect(params.files)
  local answer = answers[key] or {}
  answers[key] = nil
  for root, moves in pairs(moves_of(params)) do
    for old, new in pairs(moves) do
      local was, is = uv.fs_lstat(old), uv.fs_lstat(new)
      if not is or was and was.ino ~= is.ino then -- (the same file: only the letter case changed)
        moves[old] = nil
        ui.warn(
          ('imports of %s not updated: it was not renamed, or there is another file now'):format(
            ui.short(old)
          )
        )
      end
    end
    if next(moves) then
      follow(root, moves, answer[root])
    end
  end
end

local file_operation = { filters = { { scheme = 'file', pattern = { glob = '**/*' } } } }

local capabilities = {
  positionEncoding = 'utf-8',
  definitionProvider = true,
  declarationProvider = true,
  implementationProvider = true,
  typeDefinitionProvider = true,
  callHierarchyProvider = true,
  typeHierarchyProvider = true,
  referencesProvider = true,
  documentHighlightProvider = true,
  renameProvider = { prepareProvider = true },
  hoverProvider = true,
  documentSymbolProvider = true,
  workspaceSymbolProvider = true,
  workspace = { fileOperations = { willRename = file_operation, didRename = file_operation } },
}

-- Requests another server answers when it answers a different one: it may rename without a prepare step
-- (two of us would ask for the new name twice), and Neovim takes every server to know the last two.
local ASK = {
  ['textDocument/prepareRename'] = 'textDocument/rename',
  ['typeHierarchy/supertypes'] = 'textDocument/prepareTypeHierarchy',
  ['typeHierarchy/subtypes'] = 'textDocument/prepareTypeHierarchy',
}

-- Requests that are finished even when they are cancelled: they may ask the user, edit and move files.
local WHOLE = { ['textDocument/rename'] = true, ['workspace/willRenameFiles'] = true }

--- Whether a request is not known to be one the user made: plugins send these while one types or moves
--- the cursor. (A completion asked for with a key looks the same.)
---@param method string
---@param params table
---@return boolean
local function unasked(method, params)
  local kind = params.context and params.context.triggerKind
  return method == 'textDocument/documentHighlight'
    or method == 'textDocument/completion'
    or kind ~= nil and kind ~= 1 -- 1: `Invoked`, for signature help
end

--- Whether a request is left to another server.
---@param bufnr integer
---@param method string
---@return boolean
local function stands_down(bufnr, method)
  -- (whose turn it is with files does not depend on the buffer, see `handled`)
  return handlers[method] ~= nil
    and method ~= 'workspace/willRenameFiles'
    and M.has_server(bufnr, ASK[method] or method)
end

--- Have those who look for the servers of a buffer that support a method leave ours out where it stands
--- down: its empty answer would be reported as "Nothing to rename", or taken for the only one.
---@param client vim.lsp.Client
local function on_init(client)
  local supports = client.supports_method
  client.supports_method = function(self, method, bufnr)
    if self ~= client then -- `client.supports_method(method, { bufnr = bufnr })`, as in Neovim 0.10
      method, bufnr = self, method
    end
    local buf = type(bufnr) == 'table' and bufnr.bufnr or bufnr
    if type(buf) == 'number' and stands_down(buf, method) then
      return false
    end
    return supports(client, method, bufnr)
  end
end

--- `cmd` for vim.lsp.start(): the server as an in-process RPC object.
local function server(dispatchers)
  local closing, id = false, 0
  local open = {} ---@type table<integer, { method: string, done?: fun(id: integer) }> requests without an answer
  local srv = {}

  function srv.request(method, params, callback, notify_reply)
    id = id + 1
    local request_id = id
    open[id] = { method = method, done = notify_reply }
    -- replies are always deferred: core expects them after request() has returned
    local function reply(result, err, code)
      vim.schedule(function()
        if closing or not open[request_id] then
          return
        end
        open[request_id] = nil
        if notify_reply then -- first, as with other servers: else the request stays pending when `callback` fails
          notify_reply(request_id)
        end
        -- -32803: RequestFailed. A null result must be Lua nil, never vim.NIL.
        callback(err and { code = code or -32803, message = err } or nil, result)
      end)
    end

    if method == 'initialize' then
      open[id] = nil
      -- at once: a request sent right after the first buffer was opened has to find the client attached
      local offered = vim.deepcopy(capabilities)
      if not require('nvim-treesitter-locals').get_config().rename_files then
        offered.workspace = nil -- explorers ask, and tell, only servers that want to know
      end
      callback(nil, { capabilities = offered, serverInfo = { name = M.name } })
    elseif method == 'shutdown' then
      reply(nil)
    elseif not handlers[method] then
      reply(nil, 'MethodNotFound: ' .. method, -32601)
    else
      local uri = params.textDocument and params.textDocument.uri or params.item and params.item.uri
      local bufnr = uri and vim.uri_to_bufnr(uri) or api.nvim_get_current_buf()
      if stands_down(bufnr, method) then
        reply(nil)
      elseif unasked(method, params) and index.large(bufnr) then
        reply(nil)
      else
        local ok, err = pcall(handlers[method], bufnr, params, reply, function()
          return not open[request_id]
        end)
        if not ok then
          reply(nil, tostring(err))
        end
      end
    end
    return true, request_id
  end

  function srv.notify(method, params)
    if method == 'exit' then
      srv.terminate()
    elseif method == 'workspace/didRenameFiles' then
      did_rename(params)
    elseif method == '$/cancelRequest' then
      local request = open[params.id]
      if request and not WHOLE[request.method] then
        open[params.id] = nil
        -- What Neovim makes of the error RequestCancelled (-32800) of other servers: the request is over,
        -- and its callback, which would show the error, is not called.
        if request.done then
          vim.schedule(function()
            request.done(params.id)
          end)
        end
      end
    end
    return true
  end

  function srv.is_closing()
    return closing
  end

  function srv.terminate()
    if not closing then
      closing = true
      dispatchers.on_exit(0, 15) -- or Neovim keeps the client, and gives it to the next buffer
    end
  end

  return srv
end

-- Requests implemented next to the feature they belong to. Each module exports
-- `lsp = { capabilities = {...}, handlers = { [method] = fun(bufnr, params, reply, dropped) } }`.
for _, name in ipairs({ 'signature', 'completion' }) do
  local feature = require('nvim-treesitter-locals.' .. name).lsp
  capabilities = vim.tbl_deep_extend('force', capabilities, feature.capabilities)
  for method, handler in pairs(feature.handlers) do
    handlers[method] = handler
  end
end

--- Attach the server to a buffer. One client serves every buffer.
---@param bufnr integer
function M.start(bufnr)
  local id = vim.lsp.start({
    name = M.name,
    cmd = server,
    on_init = on_init,
    reuse_client = function(client)
      return client.name == M.name
    end,
  }, { bufnr = bufnr, silent = true })
  -- explorers only report files in a workspace folder
  local client, root = id and vim.lsp.get_client_by_id(id), index.root(bufnr)
  if client and root and not folder_of(client, root .. '/') then
    client.workspace_folders = vim.list_extend(
      client.workspace_folders or {},
      { { uri = vim.uri_from_fname(root), name = root } }
    )
  end
end

return M
