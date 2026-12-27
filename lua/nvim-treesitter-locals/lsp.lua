-- An LSP server that runs inside Neovim and answers from treesitter. With it attached, the
-- regular `vim.lsp.buf.*` functions, LSP pickers and default LSP keymaps work in buffers that
-- have no language server. For each request it stands down when a real server can answer.

local api = vim.api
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
  local loc = symbols.prepare_rename(bufnr, { params.position.line, params.position.character })
  reply(loc and { range = range_of(loc), placeholder = loc.name } or nil)
end

handlers['textDocument/rename'] = function(bufnr, params, reply)
  symbols.rename(bufnr, { params.position.line, params.position.character }, params.newName, function(err, locs, skipped, unread)
    if locs then
      local files = {}
      for _, loc in ipairs(locs) do
        files[loc.file] = true
      end
      require('nvim-treesitter-locals.ui').renamed(#locs, vim.tbl_count(files), skipped, unread)
    end
    reply(locs and M.workspace_edit(locs, params.newName) or nil, err)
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

local capabilities = {
  positionEncoding = 'utf-8',
  definitionProvider = true,
  declarationProvider = true,
  callHierarchyProvider = true,
  referencesProvider = true,
  documentHighlightProvider = true,
  renameProvider = { prepareProvider = true },
  hoverProvider = true,
  documentSymbolProvider = true,
  workspaceSymbolProvider = true,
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
      -- a server may rename without a prepare step; two of us would ask for the new name twice
      if M.has_server(bufnr, method == 'textDocument/prepareRename' and 'textDocument/rename' or method) then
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

  function srv.notify(method)
    if method == 'exit' then
      dispatchers.on_exit(0, 15)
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
  vim.lsp.start({
    name = M.name,
    cmd = server,
    reuse_client = function(client)
      return client.name == M.name
    end,
  }, { bufnr = bufnr, silent = true })
end

return M
