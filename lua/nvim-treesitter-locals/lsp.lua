-- An LSP server that runs inside Neovim and answers from treesitter. With it attached, the
-- regular `vim.lsp.buf.*` functions, LSP pickers and default LSP keymaps work in buffers that
-- have no language server. For each request it stands down when a real server can answer.

local api = vim.api
local uv = vim.uv
local index = require('nvim-treesitter-locals.index')
local symbols = require('nvim-treesitter-locals.symbols')

local M = {}

M.name = 'ts-locals'

-- capture kind -> LSP SymbolKind
local KINDS = {
  file = 1, import = 2, namespace = 3, class = 5, type = 5, method = 6, field = 8, enum = 10, interface = 11,
  ['function'] = 12, var = 13, parameter = 13, label = 13, constant = 14, macro = 14,
}

--- Whether a language server other than ours answers `method` for the buffer.
---@param bufnr integer
---@param method string
---@return boolean
function M.has_server(bufnr, method)
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr, method = method })) do
    if client.name ~= M.name then
      return true
    end
  end
  return false
end

---@param loc tsl.Location
local function uri_of(loc)
  return loc.bufnr and vim.uri_from_bufnr(loc.bufnr) or vim.uri_from_fname(loc.file)
end

-- Positions are byte columns: the server negotiates the utf-8 position encoding.
---@param loc tsl.Location
local function range_of(loc)
  return { start = { line = loc.row, character = loc.col }, ['end'] = { line = loc.row, character = loc.end_col } }
end

---@param loc tsl.Location
local function lsp_location(loc)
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
function M.move_edits(edits)
  local changes = {}
  for path, list in pairs(edits) do
    changes[vim.uri_from_fname(path)] = vim.tbl_map(function(e)
      return { range = range_of(e), newText = e.text }
    end, list)
  end
  return { changes = changes }
end

--- Nest an outline by declaration ranges.
---@param bufnr integer
---@return lsp.DocumentSymbol[]
local function document_symbols(bufnr)
  local top = {}
  local stack = {} ---@type { last: integer, children: table }[]
  for _, loc in ipairs(symbols.document(bufnr)) do
    local first = math.min(loc.range and loc.range[1] or loc.row, loc.row)
    local last = math.max(loc.range and loc.range[2] or loc.row, loc.row)
    local last_line = api.nvim_buf_get_lines(bufnr, last, last + 1, false)[1] or ''
    local item = {
      name = loc.name,
      kind = KINDS[loc.kind] or 13,
      range = { start = { line = first, character = 0 }, ['end'] = { line = last, character = math.max(#last_line, loc.end_col) } },
      selectionRange = range_of(loc),
      children = {},
    }
    while #stack > 0 and stack[#stack].last < last do
      stack[#stack] = nil
    end
    table.insert(#stack > 0 and stack[#stack].children or top, item)
    if last > first then
      stack[#stack + 1] = { last = last, children = item.children }
    end
  end
  return top
end

--- Request handlers: `handler(bufnr, params, reply)` where `reply(result, error_message)`.
local handlers = {}

handlers['textDocument/definition'] = function(bufnr, params, reply)
  symbols.definition(bufnr, { params.position.line, params.position.character }, function(locs)
    reply(vim.tbl_map(lsp_location, locs))
  end)
end

handlers['textDocument/declaration'] = function(bufnr, params, reply)
  symbols.declaration(bufnr, { params.position.line, params.position.character }, function(locs)
    reply(vim.tbl_map(lsp_location, locs))
  end)
end

handlers['textDocument/implementation'] = function(bufnr, params, reply)
  symbols.implementation(bufnr, { params.position.line, params.position.character }, function(locs)
    reply(vim.tbl_map(lsp_location, locs))
  end)
end

handlers['textDocument/references'] = function(bufnr, params, reply)
  symbols.references(bufnr, { params.position.line, params.position.character }, function(locs)
    if not (params.context and params.context.includeDeclaration) then
      locs = vim.tbl_filter(function(loc)
        return not loc.def
      end, locs)
    end
    reply(vim.tbl_map(lsp_location, locs))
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
    if module_err then
      return reply(nil, module_err)
    elseif module then
      -- done here and not by the client: only then can we tell what became of it
      return M.rename_module(bufnr, pos, params.newName, function(err)
        reply(not err and {} or nil, err)
      end)
    end
    symbols.rename(bufnr, pos, params.newName, function(err, locs, skipped, unread)
      if locs then
        local files = {}
        for _, loc in ipairs(locs) do
          files[loc.file] = true
        end
        require('nvim-treesitter-locals.ui').renamed(#locs, vim.tbl_count(files), skipped, unread)
      end
      reply(locs and M.workspace_edit(locs, params.newName) or nil, err)
    end)
  end)
end

handlers['textDocument/hover'] = function(bufnr, params, reply)
  symbols.hover(bufnr, { params.position.line, params.position.character }, function(hover)
    if not hover then
      return reply(nil)
    end
    local value = ('```%s\n%s\n```'):format(hover.filetype, table.concat(hover.lines, '\n'))
    if not hover.loc.bufnr then
      value = value .. ('\n\n*%s:%d*'):format(vim.fn.fnamemodify(hover.loc.file, ':~:.'), hover.loc.row + 1)
    end
    reply({ contents = { kind = 'markdown', value = value } })
  end)
end

handlers['textDocument/documentSymbol'] = function(bufnr, _, reply)
  reply(document_symbols(bufnr))
end

handlers['workspace/symbol'] = function(bufnr, params, reply)
  symbols.workspace(bufnr, params.query or '', function(locs)
    reply(vim.tbl_map(function(loc)
      return { name = loc.name, kind = KINDS[loc.kind] or 13, location = lsp_location(loc) }
    end, locs))
  end)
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
  return { name = loc.name, kind = KINDS[loc.kind] or 5, uri = uri_of(loc), range = range_of(loc), selectionRange = range_of(loc) }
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

--- A path free of symlinks but for its last part; it need not exist.
---@param path string
---@return string
local function real(path)
  local dir = vim.fs.dirname(path)
  if dir == path then
    return path
  end
  return vim.fs.joinpath(uv.fs_realpath(dir) or real(dir), vim.fs.basename(path))
end

---@param client vim.lsp.Client
---@param path string
---@return string[] its workspace folders that `path` is in
local function folders_of(client, path)
  return vim.iter(client.workspace_folders or {}):map(function(folder)
    return real(vim.uri_to_fname(folder.uri))
  end):filter(function(dir)
    return vim.startswith(path, dir .. '/')
  end):totable()
end

--- Whether another server takes care of a renamed file or folder: `get_clients` does not look at the
--- filters. One that only wants to hear of it counts, it may send edits of its own (lua_ls does).
---@param old string
---@param new string
---@return boolean
local function handled(old, new)
  local kind = (uv.fs_stat(old) or uv.fs_stat(new) or {}).type == 'directory' and 'folder' or 'file'
  for _, client in ipairs(vim.lsp.get_clients()) do
    local folders = client.name ~= M.name and folders_of(client, old) or {}
    local ops = #folders > 0 and vim.tbl_get(client.server_capabilities or {}, 'workspace', 'fileOperations') or {}
    for _, op in ipairs({ ops.willRename or {}, ops.didRename or {} }) do
      for _, filter in ipairs(op.filters or {}) do
        local pattern = filter.pattern
        local lower = pattern.options and pattern.options.ignoreCase and string.lower or tostring
        local ok, glob = pcall(vim.glob.to_lpeg, lower(pattern.glob))
        if (filter.scheme or 'file') == 'file' and (pattern.matches or kind) == kind then
          for _, dir in ipairs(folders) do -- a glob may be meant for the whole path or the one in the folder
            if not ok or glob:match(lower(old)) or glob:match(lower(old:sub(#dir + 2))) then
              return true
            end
          end
        end
      end
    end
  end
  return false
end

-- What we left files with once they had been renamed, to know a second report of the same rename: the
-- moves by project and the hash of the text by path, by the key of `moves_of`.
local left = {} ---@type table<string, { moves: table<string, table<string, string>>, text: table<string, string> }>

--- Forget the renames of which a file is back at its old name: the next report is of a new rename.
local function forget_undone()
  for key, was in pairs(left) do
    for _, moves in pairs(was.moves) do
      if vim.iter(pairs(moves)):any(function(old)
        return uv.fs_lstat(old) ~= nil
      end) then
        left[key] = nil
      end
    end
  end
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

local function short(path)
  return vim.fn.fnamemodify(path, ':~:.')
end

--- Apply the edits of one file.
---@param path string
---@param edits tsl.MoveEdit[]
---@return boolean ok, any err
local function edit_file(path, edits)
  return pcall(vim.lsp.util.apply_workspace_edit, M.move_edits({ [path] = edits }), 'utf-8')
end

--- Rename a file on disk, save it if it has a buffer, and edit the imports of it. Tells the user what
--- was done.
---@param move tsl.Move
---@param old string
---@param new string
---@return string? err when nothing was changed
local function move_file(move, old, new)
  local own = move.edits[old] -- (its buffer is loaded then)
  local buf = vim.fn.bufloaded(old) == 1 and vim.fn.bufadd(old) or nil
  local lines, modified = buf and api.nvim_buf_get_lines(buf, 0, -1, false) or {}, buf and vim.bo[buf].modified
  -- its own edits go first: the rename saves it, and a hook may move its text then
  local ok, err = true, nil
  if own then
    ok, err = edit_file(old, own)
  end
  if ok then
    ok, err = pcall(vim.lsp.util.rename, old, new)
  end
  err = not ok and tostring(err):match('^[^\n]*') or nil
  if not uv.fs_lstat(new) or uv.fs_lstat(old) then
    if own and buf then
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.bo[buf].modified = modified
    end
    return ('%s was not renamed%s'):format(short(old), err and ': ' .. err or '')
  end

  -- the file has moved, whatever a hook did then: its importers have to follow
  move.edits[old] = nil
  local done, failed = {}, {}
  for path, edits in pairs(move.edits) do
    table.insert(edit_file(path, edits) and done or failed, path)
  end
  if err then
    if vim.fn.bufexists(old) == 1 and vim.fn.bufloaded(old) == 0 then -- `:saveas` left the old name behind
      api.nvim_buf_delete(vim.fn.bufadd(old), { force = true })
    end
    local unsaved = buf and vim.bo[buf].modified
    vim.notify(('nvim-treesitter-locals: %s: %s'):format(unsaved and short(new) .. ' is not saved, use :w!' or 'an autocommand failed', err), vim.log.levels.ERROR)
  end
  if #failed > 0 then
    vim.notify('nvim-treesitter-locals: imports not updated in: ' .. table.concat(vim.tbl_map(short, failed), ', '), vim.log.levels.ERROR)
  end
  require('nvim-treesitter-locals.ui').moved(done, move, ('Renamed %s to %s on disk, u does not undo that.'):format(short(old), short(new)))
end

--- Rename the module under `pos` and its file, when the user agrees.
---@param bufnr integer
---@param pos integer[]
---@param new_name string
---@param cb fun(err?: string) no error when it is done, or the user does not agree
function M.rename_module(bufnr, pos, new_name, cb)
  symbols.rename_module(bufnr, pos, new_name, function(err, asked, old, new)
    if err or not asked or not old or not new then
      return cb(err or 'rename failed')
    end
    if vim.fn.confirm(('Rename the file %s to %s?'):format(short(old), short(new)), '&Yes\n&No') ~= 1 then
      return cb()
    end
    for path in pairs(asked.edits) do
      if not editable(path) then
        return cb(short(path) .. ' cannot be modified, rename cancelled')
      end
    end
    -- files may have changed while the question was open; what is edited is loaded now, so the
    -- positions are those of the buffers
    symbols.rename_module(bufnr, pos, new_name, function(late, move, old_now, new_now)
      if late or not move then
        return cb(late or 'rename failed')
      end
      local same = old_now == old and new_now == new
      for path in pairs(move.edits) do
        same = same and asked.edits[path] ~= nil
      end
      if not same then
        return cb('the project has changed, rename cancelled: try again')
      end
      cb(move_file(move, old, new))
    end)
  end)
end

--- The renames that are ours to follow, by project, and a key for all of them.
---@param params lsp.RenameFilesParams
---@return table<string, table<string, string>> by_root old to new paths
---@return string key
local function moves_of(params)
  local by_root = {}
  local client = vim.lsp.get_clients({ name = M.name })[1]
  for _, file in ipairs(params.files) do
    if vim.startswith(file.oldUri, 'file:') and vim.startswith(file.newUri, 'file:') then
      local old = real(index.absolute('/', vim.uri_to_fname(file.oldUri)))
      local new = real(index.absolute('/', vim.uri_to_fname(file.newUri)))
      local root = client and #folders_of(client, old) > 0 and not handled(old, new) and index.root(old)
      if root and old ~= new then
        by_root[root] = by_root[root] or {}
        by_root[root][old] = new
      end
    end
  end
  return by_root, vim.inspect(by_root)
end

---@param by_root table<string, table<string, string>>
---@param answer table<string, tsl.Move> what `willRenameFiles` made of the same moves
---@param cb fun(root: string, moves: table<string, string>, move: tsl.Move) once per project, with the index just updated
---@param done fun()
local function each_move(by_root, answer, cb, done)
  local known = {} -- by project; collected now, the update forgets files that went out of its sight
  local function look(root, moves)
    local map = require('nvim-treesitter-locals.move').mapper(moves)
    for path in pairs(index.files(root)) do
      if map(path) ~= path then
        known[root][path] = true
      end
    end
  end
  for root, moves in pairs(by_root) do
    known[root] = vim.tbl_extend('force', {}, answer[root] and answer[root].known or {})
    look(root, moves)
  end
  local function step(last)
    local root, moves = next(by_root, last)
    if not root then
      return done()
    end
    index.update(root, function(idx)
      local ok, err = pcall(function()
        look(root, moves)
        local move = require('nvim-treesitter-locals.move').edits(idx, moves, known[root])
        move.known = known[root]
        cb(root, moves, move)
      end)
      if not ok then
        vim.notify('nvim-treesitter-locals: imports not updated: ' .. tostring(err), vim.log.levels.ERROR)
      end
      step(root)
    end, true)
  end
  step()
end

-- Renames that were announced, by their key: true while the edits are computed, then what we answered
-- by project.
local asked = {} ---@type table<string, true|table<string, tsl.Move>>

-- Files whose import edits were not saved yet: the buffer, `index.stamp` of the file without them and,
-- once it is about to move, the text of the buffer. Explorers throw that buffer away.
local pending = {} ---@type table<string, { buf: integer, stamp: string, lines?: string[] }>

--- The pending files that a rename moves.
---@param by_root table<string, table<string, string>>
local function pending_in(by_root)
  local out = {}
  for root, moves in pairs(by_root) do
    local map = require('nvim-treesitter-locals.move').mapper(moves)
    for path, was in pairs(pending) do
      if map(path) ~= path then
        out[path] = { root = root, new = map(path), was = was }
      end
    end
  end
  return out
end

local function note_pending(path)
  local buf = vim.fn.bufadd(path)
  pending[path] = vim.bo[buf].modified and { buf = buf, stamp = index.stamp(path) } or nil
end

--- Put unsaved import edits back that were lost with the buffer of a moved file.
---@param by_root table<string, table<string, string>>
---@return table<string, string[]> restored paths by project
---@return table<string, integer> lost files by project where that is not safe
local function restore(by_root)
  local restored, lost = vim.defaulttable(), {}
  local moved = pending_in(by_root)
  for path in pairs(moved) do
    pending[path] = nil
  end
  for _, file in pairs(moved) do
    local root, new, was = file.root, file.new, file.was
    local buf = vim.fn.bufadd(new)
    local free = editable(new) and not api.nvim_buf_is_loaded(was.buf)
    local same = index.stamp(new) == was.stamp -- never saved, nor changed by others
    if not vim.bo[buf].modified and not vim.deep_equal(was.lines, api.nvim_buf_get_lines(buf, 0, -1, false)) then
      if was.lines and same and free then
        api.nvim_buf_set_lines(buf, 0, -1, false, was.lines)
        vim.bo[buf].buflisted = true
        table.insert(restored[root], new)
      elseif was.lines or same then
        lost[root] = (lost[root] or 0) + 1
      end
    end
    note_pending(new)
  end
  return restored, lost
end

-- Always a table: oil.nvim takes nil for an error and asks no other server.
handlers['workspace/willRenameFiles'] = function(_, params, reply)
  local by_root, key = moves_of(params)
  local answer, edits = {}, {}
  forget_undone()
  asked[key] = next(by_root) and true or nil
  for _, file in pairs(pending_in(by_root)) do
    local was = file.was
    was.lines = api.nvim_buf_is_loaded(was.buf) and vim.bo[was.buf].modified and api.nvim_buf_get_lines(was.buf, 0, -1, false) or nil
  end
  each_move(by_root, {}, function(root, moves, move)
    local map = require('nvim-treesitter-locals.move').mapper(moves)
    answer[root] = move
    for path, list in pairs(move.edits) do
      if map(path) ~= path then
        -- explorers throw the buffer of a moved file away: its own imports have to wait
      elseif editable(path) then
        edits[path] = list
      else -- `did_rename` counts it
        move.edits[path] = nil
      end
    end
  end, function()
    if not asked[key] then -- too late, the files have moved and `did_rename` does it all
      return reply({})
    end
    asked[key] = next(by_root) and answer or nil
    reply(next(edits) and M.move_edits(edits) or {})
  end)
end

--- Files were renamed: edit what `willRenameFiles` left, or everything when it was not asked or its
--- answer not used. Imports that are right already get no edit.
---@param params lsp.RenameFilesParams
local function did_rename(params)
  local by_root, key = moves_of(params)
  local answer = type(asked[key]) == 'table' and asked[key] or {} --[[@as table<string, tsl.Move>]]
  asked[key] = nil
  for root, moves in pairs(by_root) do
    for old, new in pairs(moves) do
      local was, is = uv.fs_lstat(old), uv.fs_lstat(new)
      -- (the same file under both: only the letter case changed)
      if not is or was and was.ino ~= is.ino then
        moves[old] = nil
        vim.notify(('nvim-treesitter-locals: imports of %s not updated, there is another file now'):format(vim.fn.fnamemodify(old, ':~:.')), vim.log.levels.WARN)
      end
    end
    by_root[root] = next(moves) and moves or nil
  end
  forget_undone()
  local again = left[key] ~= nil
  left[key] = left[key] or { moves = by_root, text = {} }
  local hashes = left[key].text
  local restored, lost = restore(by_root)

  each_move(by_root, answer, function(root, moves, move)
    local map = require('nvim-treesitter-locals.move').mapper(moves)
    local told, files, edits = answer[root] or move, {}, {}
    local function text(path)
      return symbols.read_lines(path, nil, 0, 1e7)
    end
    for path in pairs(answer[root] and answer[root].edits or {}) do
      files[path] = map(path) == path or nil
    end
    for _, path in ipairs(restored[root]) do
      files[path] = true
    end
    told.skipped = told.skipped + (lost[root] or 0)
    for path, list in pairs(move.edits) do
      local at = map(path)
      local stale = path ~= at and text(path) or {} -- a buffer with the old name
      if vim.fn.sha256(table.concat(text(at), '\n')) == hashes[at] then
        -- reported twice
      elseif #stale > 0 and not vim.deep_equal(stale, text(at)) or not editable(at) then
        told.skipped = told.skipped + #list
      else
        edits[at], files[at] = list, true
      end
    end
    vim.lsp.util.apply_workspace_edit(M.move_edits(edits), 'utf-8')
    for at in pairs(edits) do
      hashes[at] = vim.fn.sha256(table.concat(text(at), '\n'))
    end
    for path in pairs(files) do
      note_pending(path)
    end
    if not again or next(edits) or #restored[root] > 0 or lost[root] then
      require('nvim-treesitter-locals.ui').moved(vim.tbl_keys(files), told)
    end
  end, function() end)
end

local file_operation = { filters = { { scheme = 'file', pattern = { glob = '**/*' } } } }

local capabilities = {
  positionEncoding = 'utf-8',
  definitionProvider = true,
  declarationProvider = true,
  implementationProvider = true,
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

--- `cmd` for vim.lsp.start(): the server as an in-process RPC object.
local function server(dispatchers)
  local closing, id = false, 0
  local srv = {}

  function srv.request(method, params, callback, notify_reply)
    id = id + 1
    local request_id = id
    -- replies are always deferred: core expects them after request() has returned
    local function reply(result, err, code)
      vim.schedule(function()
        if closing then
          return
        end
        -- -32803: RequestFailed. A null result must be Lua nil, never vim.NIL.
        callback(err and { code = code or -32803, message = err } or nil, result)
        if notify_reply then
          notify_reply(request_id)
        end
      end)
    end

    if method == 'initialize' then
      -- at once: a request sent right after the first buffer was opened has to find the client attached
      callback(nil, { capabilities = capabilities, serverInfo = { name = M.name } })
    elseif method == 'shutdown' then
      reply(nil)
    elseif not handlers[method] then
      reply(nil, 'MethodNotFound: ' .. method, -32601)
    else
      local uri = params.textDocument and params.textDocument.uri or params.item and params.item.uri
      local bufnr = uri and vim.uri_to_bufnr(uri) or api.nvim_get_current_buf()
      -- (whose turn it is with files does not depend on the buffer, see `handled`)
      if method ~= 'workspace/willRenameFiles' and M.has_server(bufnr, ASK[method] or method) then
        reply(nil)
      else
        local ok, err = pcall(handlers[method], bufnr, params, reply)
        if not ok then
          reply(nil, tostring(err))
        end
      end
    end
    return true, request_id
  end

  function srv.notify(method, params)
    if method == 'exit' then
      dispatchers.on_exit(0, 15)
    elseif method == 'workspace/didRenameFiles' then
      did_rename(params)
    end
    return true
  end

  function srv.is_closing()
    return closing
  end

  function srv.terminate()
    closing = true
  end

  return srv
end

-- Requests implemented next to the feature they belong to. Each module exports
-- `lsp = { capabilities = {...}, handlers = { [method] = fun(bufnr, params, reply) } }`.
local FEATURES = { 'signature', 'completion', 'refactor' }
local features_loaded = false

--- Attach the server to a buffer. One client serves every buffer.
---@param bufnr integer
function M.start(bufnr)
  if not features_loaded then
    features_loaded = true
    for _, name in ipairs(FEATURES) do
      local feature = require('nvim-treesitter-locals.' .. name).lsp
      capabilities = vim.tbl_deep_extend('force', capabilities, feature.capabilities)
      for method, handler in pairs(feature.handlers) do
        handlers[method] = handler
      end
    end
  end
  local id = vim.lsp.start({
    name = M.name,
    cmd = server,
    reuse_client = function(client)
      return client.name == M.name
    end,
  }, { bufnr = bufnr, silent = true })
  -- explorers only report files in a workspace folder
  local client, root = id and vim.lsp.get_client_by_id(id), index.root(bufnr)
  if client and root then
    local folders = client.workspace_folders or {}
    if not vim.iter(folders):any(function(folder)
      return folder.name == root
    end) then
      table.insert(folders, { uri = vim.uri_from_fname(root), name = root })
      client.workspace_folders = folders
    end
  end
end

return M
