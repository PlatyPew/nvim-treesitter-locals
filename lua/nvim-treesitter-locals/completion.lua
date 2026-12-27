-- Completion of names: what is visible at the cursor in the buffer's symbol table, exported
-- symbols of the workspace, reserved words, and after a member access (`a.`) members.
-- What is being typed is read from the line text: the tree is unreliable in the middle of an edit.

local api = vim.api
local locals = require('nvim-treesitter-locals.locals')
local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')

local M = {}

---@class tsl.Completion
---@field label string
---@field kind string capture kind (`function`, `var`, `field`, ...) or `keyword`
---@field detail? string file the name comes from, relative to the project root
---@field sort integer rank, lower first

local MAX_WORKSPACE = 200 -- names taken from other files per request
local IDENT = '[%w_\128-\255]*$'
-- Receivers that mean "the object this code belongs to".
local SELF = { self = true, this = true, Self = true, cls = true }
-- Languages where a single `:` reaches a member; elsewhere it is a label, a type or a slice.
local COLON = { lua = true }

local function group_of(lang)
  return langs.get(lang).group or lang
end

--- What is being typed at `pos`.
---@param bufnr integer
---@param pos integer[] {row, col}, 0-based
---@param lang string
---@return string? prefix nil when no name can be typed here (a number)
---@return string? sep the member access operator before the prefix
---@return string? recv the name before the operator
local function context(bufnr, pos, lang)
  local line = api.nvim_buf_get_lines(bufnr, pos[1], pos[1] + 1, false)[1] or ''
  local head = line:sub(1, pos[2])
  local prefix = head:match(IDENT)
  if prefix:find('^%d') then
    return nil
  end
  head = head:sub(1, #head - #prefix)
  local sep = head:match('%?%.$') or head:match('%->$') or head:match('::$') or head:match('[.:]$')
  if not sep or (sep == ':' and not COLON[lang]) then
    return prefix
  end
  head = head:sub(1, #head - #sep)
  local recv = head:match(IDENT)
  if recv:find('^%d') then -- `1.5`
    return nil
  elseif head:find('%.$') then -- `a..b`, `...`
    return prefix
  end
  return prefix, sep, recv ~= '' and recv or nil
end

--- Whether the text before `pos` is prose: a comment or a string.
local function in_text(bufnr, pos)
  local ok, node = pcall(vim.treesitter.get_node, { bufnr = bufnr, pos = { pos[1], math.max(pos[2] - 1, 0) } })
  local t = ok and node and node:type() or ''
  return t:find('comment') ~= nil or t:find('string') ~= nil or t:find('char') ~= nil
end

--- Names that can be typed at a position, best first.
---@param bufnr integer
---@param pos integer[] {row, col}, 0-based byte column
---@param cb fun(items: tsl.Completion[], incomplete: boolean) `incomplete`: typing more of the name
---  can bring up names that are not in `items`
function M.complete(bufnr, pos, cb)
  bufnr = bufnr == 0 and api.nvim_get_current_buf() or bufnr
  local analysis = locals.get(bufnr)
  if not analysis or in_text(bufnr, pos) then
    return cb({}, false)
  end
  local prefix, sep, recv = context(bufnr, pos, analysis.lang)
  if not prefix then
    return cb({}, false)
  end
  local pack = langs.get(analysis.lang)
  local group = group_of(analysis.lang)
  local file = index.path(bufnr)
  local row, col = pos[1], pos[2]
  local items, seen, incomplete = {}, {}, false

  local function add(label, kind, sort, detail)
    if not seen[label] and vim.startswith(label, prefix) then
      seen[label] = true
      items[#items + 1] = { label = label, kind = kind, sort = sort, detail = detail }
    end
  end

  -- After `a.` the parser glues the next name in the file on as the member: it is not real.
  local glued
  if sep and prefix == '' and not api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1]:find('%S', col + 1) then
    glued = vim.iter(analysis.occs):find(function(o)
      return o.row > row
    end)
  end

  --- Whether an occurrence in the buffer is the word being typed.
  local function typed(o)
    return o == glued or (o.row == row and o.col <= col and col <= o.end_col)
  end

  --- Whether a symbol of the buffer occurs anywhere but as the word being typed.
  local function elsewhere(sym)
    for _, list in ipairs({ sym.defs, sym.refs }) do
      for _, o in ipairs(list) do
        if not typed(o) then
          return true
        end
      end
    end
    return false
  end

  --- Whether a member is defined on the receiver. `here`: a symbol of the buffer.
  local function owned(sym, here)
    return recv ~= nil and vim.iter(sym.defs):any(function(def)
      return def.recv == recv and not (here and typed(def))
    end)
  end

  --- Defined symbols of one file; `rank(sym)` is the sort rank or nil to leave it out.
  --- Returns false when the cap on names from other files was hit.
  local taken = 0
  local function offer(syms, rank, path, root)
    for _, sym in ipairs(syms) do
      local sort = sym.defs[1] and not seen[sym.name] and vim.startswith(sym.name, prefix) and rank(sym)
      if sort then
        if path and taken == MAX_WORKSPACE then
          incomplete = true
          return false
        end
        taken = taken + (path and 1 or 0)
        add(sym.name, sym.defs[1].kind or sym.kind, sort, path and path:sub(#root + 2))
      end
    end
    return true
  end

  --- Symbols of every other file of the language group whose name starts with the prefix.
  local function scan(idx, rank)
    incomplete = true -- the answer depends on the prefix
    for name, by_path in pairs(idx.names) do
      if not seen[name] and vim.startswith(name, prefix) then
        for path, syms in pairs(by_path) do
          local same = path ~= file and group_of(idx.files[path].lang) == group
          if same and not offer(syms, rank, path, idx.root) then
            return
          end
        end
      end
    end
  end

  local function names(idx)
    local ordered = pack.ordered ~= nil
    local visible = {}
    for _, sym in ipairs(analysis.symbols) do
      local sc = sym.scope
      local inside = not sc
        or (sc[1] < row or sc[1] == row and sc[2] <= col) and (row < sc[3] or row == sc[3] and col <= sc[4])
      -- declare-before-use: a variable counts from its definition on
      local declared = not (ordered and sym.kind == 'var' and sym.defs[1] and (sc or pack.ordered_root))
        or vim.iter(sym.defs):any(function(def)
          return def.row < row or def.row == row and def.end_col < col - #prefix
        end)
      if sym.vis ~= 'member' and inside and declared and elsewhere(sym) then
        visible[#visible + 1] = sym
      end
    end
    -- innermost scope first: it shadows the same name further out
    local function depth(sym)
      return sym.scope and sym.scope[1] * 1e6 + sym.scope[2] or -1
    end
    table.sort(visible, function(a, b)
      return depth(a) > depth(b)
    end)
    for _, sym in ipairs(visible) do
      add(sym.name, sym.kind, sym.vis == 'local' and 1 or 2)
    end
    -- where members are also reached by bare name (methods of a Java class), offer them too
    if vim.tbl_contains(vim.tbl_values(pack.member_scopes or {}), 'both') then
      offer(analysis.symbols, function(sym)
        return sym.vis == 'member' and elsewhere(sym) and 2
      end)
    end
    if idx and prefix ~= '' then
      scan(idx, function(sym)
        return sym.vis == 'export' and 3
      end)
    end
    for word in (pack.keywords or ''):gmatch('%S+') do
      add(word, 'keyword', 4)
    end
  end

  local function members(idx)
    local own = vim.iter(analysis.symbols):any(function(sym)
      return sym.vis == 'member' and owned(sym, true)
    end)
    -- the files behind the receiver: an import alias, else a module of that name (unless the
    -- buffer defines members on it: then it is the buffer's own table)
    local files = {}
    if idx and recv and not SELF[recv] and not own then
      for _, import in ipairs(analysis.imports) do
        if import.name == recv then
          files = vim.tbl_extend('force', files, index.resolve(idx, file, import.path))
        end
      end
      files = next(files) and files or index.resolve(idx, file, recv)
    end
    for path in pairs(files) do
      if group_of(idx.files[path].lang) == group then
        offer(idx.files[path].syms, function(sym)
          return (sym.vis == 'member' or pack.qualified and sym.vis == 'export') and 1
        end, path, idx.root)
      end
    end
    if #items > 0 then
      return
    end
    offer(analysis.symbols, function(sym)
      -- a field or method bound in its class body (C++) is a member as well
      local member = sym.vis == 'member' or sym.vis == 'local' and (sym.kind == 'field' or sym.kind == 'method')
      return member and elsewhere(sym) and (owned(sym, true) and 1 or 2)
    end)
    if idx and not SELF[recv] then
      scan(idx, function(sym)
        return sym.vis == 'member' and (owned(sym) and 1 or 3)
      end)
    end
  end

  local function run(idx)
    if sep then
      members(idx)
    else
      names(idx)
    end
    table.sort(items, function(a, b)
      if a.sort ~= b.sort then
        return a.sort < b.sort
      end
      return a.label < b.label
    end)
    cb(items, incomplete)
  end

  local root = (sep or prefix ~= '') and index.root(bufnr)
  if root then
    index.update(root, run)
  else
    run(nil)
  end
end

-- capture kind -> LSP CompletionItemKind
local KINDS = {
  method = 2, ['function'] = 3, field = 5, var = 6, parameter = 6, class = 7, type = 7, interface = 8, import = 9,
  namespace = 9, enum = 13, keyword = 14, constant = 21, macro = 21, typeparam = 25,
}

M.lsp = {
  capabilities = { completionProvider = { triggerCharacters = { '.', ':', '>' } } },
  handlers = {
    ['textDocument/completion'] = function(bufnr, params, reply)
      local pos = { params.position.line, params.position.character }
      -- a trigger character that is not a member access (`a > b`, `x: int`) completes nothing
      local triggered = params.context and params.context.triggerKind == 2
      local analysis = triggered and locals.get(bufnr)
      if triggered and not (analysis and select(2, context(bufnr, pos, analysis.lang))) then
        return reply(nil)
      end
      M.complete(bufnr, pos, function(items, incomplete)
        reply({
          isIncomplete = incomplete,
          items = vim.tbl_map(function(item)
            return { label = item.label, kind = KINDS[item.kind] or 6, detail = item.detail, sortText = item.sort .. item.label }
          end, items),
        })
      end)
    end,
  },
}

return M
