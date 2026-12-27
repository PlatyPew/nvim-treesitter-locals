-- Signature help: inside the argument list of a call, the declaration of the function being
-- called and the parameter the cursor is on. The call is found in the syntax tree, the
-- signature is read from the text of the declaration.

local api = vim.api
local ts = vim.treesitter
local symbols = require('nvim-treesitter-locals.symbols')
local langs = require('nvim-treesitter-locals.lang')

local M = {}

---@class tsl.Signature
---@field label string the declaration, on one line
---@field parameters integer[][] {start, end} byte offsets into `label` (0-based, end exclusive)
---@field active integer 0-based index of the parameter under the cursor (may exceed `parameters`)
---@field loc tsl.Location the definition the signature was read from

local MAX_LINES = 30 -- of a declaration, read to find the end of its parameter list
local CALLABLE = { ['function'] = true, method = true, macro = true }
-- Fields leading from a call to the name of what is called (`function` of a call, `field` of
-- `a.b`, `name` of `a::b`, `operand` of `f[T]`), tried in this order at every level.
local NAME_FIELDS = {
  'function', 'constructor', 'macro', 'name', 'field', 'property', 'attribute', 'method', 'member',
  'operand', 'type',
}

--- The name node of a callee: `f` of `f`, `m` of `o.m`, `f` of `pkg::f<T>`.
---@param node TSNode
---@return TSNode?
local function callee_name(node)
  while node:named_child_count() > 0 do
    local child
    for _, field in ipairs(NAME_FIELDS) do
      child = node:field(field)[1]
      if child then
        break
      end
    end
    -- `f(1)(2)` calls what `f` returns, which is unknown
    if not child or child:type():find('call') or child:type():find('invocation') then
      return nil
    end
    node = child
  end
  return node
end

--- The innermost call whose argument list is open at `pos`.
---@param bufnr integer
---@param pos integer[]
---@return { name: integer[], active: integer, recv: boolean, keyword: string? }?
local function find_call(bufnr, pos)
  local ok, parser = pcall(ts.get_parser, bufnr, nil, { error = false })
  if not ok or not parser then
    return nil
  end
  -- the last token before the cursor decides: it is inside the argument list even when the
  -- list is not closed yet and ends before the cursor
  local row, col = pos[1], pos[2]
  local line = (api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''):sub(1, col)
  while not line:find('%S') and row > 0 do
    row = row - 1
    line = api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
  end
  col = #line:gsub('%s+$', '') - 1
  if col < 0 then
    return nil
  end
  parser:parse({ row, 0, pos[1] + 1, 0 })
  local range = { row, col, row, col + 1 }
  local tree = parser:language_for_range(range):tree_for_range(range)
  local node = tree and tree:root():descendant_for_range(row, col, row, col + 1)

  while node and node:parent() do
    -- back through the siblings to a '(' that is still open; commas on the way separate arguments
    local depth, commas, sib = 0, 0, node
    while sib do
      local token = not sib:named() and sib:type()
      if token == ')' then
        depth = depth + 1
      elseif token == '(' and depth > 0 then
        depth = depth - 1
      elseif token == '(' then
        break
      elseif token == ',' and depth == 0 then
        commas = commas + 1
      end
      sib = sib:prev_sibling()
    end
    local list, callee = node:parent(), nil
    if sib and langs.is_field(list, 'arguments') then
      callee = list:parent()
    elseif sib and sib:prev_sibling() and sib:prev_sibling():named() then
      callee = sib:prev_sibling() -- unfinished call: the tokens lie flat in an ERROR node
    end
    local name = callee and callee_name(callee)
    if name then
      local sep = name:prev_sibling()
      local keyword = node:named() and node:field('name')[1]
      return {
        name = { name:start() },
        active = commas,
        recv = sep ~= nil and not sep:named() and sep:type() ~= '::',
        keyword = keyword and ts.get_node_text(keyword, bufnr) or nil,
      }
    end
    node = list
  end
end

--- The parameter list opened by the first '(' at or after `from`: the index of its ')' and the
--- {start, end} (1-based, inclusive) of every parameter, split on top-level commas.
---@param text string
---@param from integer
---@param quotes string characters that delimit strings
---@return integer?, integer[][]?
local function scan(text, from, quotes)
  local i = text:find('(', from, true)
  if not i then
    return nil
  end
  local depth, angle, params, start = 0, 0, {}, i + 1
  local function push(last)
    local s = text:find('%S', start)
    if s and s <= last then
      params[#params + 1] = { s, s + #text:sub(s, last):gsub('%s+$', '') - 1 }
    end
  end
  while i <= #text do
    local ch = text:sub(i, i)
    if quotes:find(ch, 1, true) then
      i = i + 1
      while i <= #text and text:sub(i, i) ~= ch do
        i = i + (text:sub(i, i) == '\\' and 2 or 1)
      end
    elseif ch == '(' or ch == '[' or ch == '{' then
      depth = depth + 1
    elseif ch == ')' or ch == ']' or ch == '}' then
      depth = depth - 1
      if depth == 0 then
        push(i - 1)
        return i, params
      end
    -- ponytail: every '<' opens generics, so a `a < b` default value hides the commas after it;
    -- telling them apart needs the syntax tree of the declaration
    elseif ch == '<' then
      angle = angle + 1
    elseif ch == '>' and angle > 0 and not text:sub(i - 1, i - 1):find('[-=]') then
      angle = angle - 1
    elseif ch == ',' and depth == 1 and angle == 0 then
      push(i - 1)
      start = i + 1
    end
    i = i + 1
  end
end

local function collapse(s)
  return (s:gsub('%s+', ' '):gsub('%( ', '('):gsub(',? %)', ')'))
end

--- Whether a parameter is the object a method is called on (`self`, `&mut self`, `cls`, `this: T`).
local function is_self(param)
  local name = param:match('^[^:=]*'):gsub("'[%w_]+", ''):gsub('[&%s]', ''):gsub('^mut', '')
  return name == 'self' or name == 'cls' or name == 'this'
end

--- Whether the text after a field or variable name gives it a function: `: function (x) {}`,
--- `= async (e) => {}`.
local function holds_function(after)
  local value = (after:match('^%s*[:=]%s*(.*)') or ''):gsub('^async%s*', '')
  return value:find('^function') ~= nil or value:find('^%b()[^\n{;]-=>') ~= nil
end

--- Signature of the function called around `pos`.
---@param bufnr integer
---@param pos integer[] {row, col}, 0-based byte column
---@param cb fun(sig: tsl.Signature?)
function M.signature(bufnr, pos, cb)
  local call = find_call(bufnr, pos)
  if not call then
    return cb(nil)
  end
  symbols.definition(bufnr, call.name, function(locs)
    local loc = vim.iter(locs):find(function(l)
      return CALLABLE[l.kind]
    end) or locs[1]
    if not loc or not loc.range then
      return cb(nil)
    end
    local last = math.min(math.max(loc.range[2], loc.row), loc.row + MAX_LINES)
    local lines = symbols.read_lines(loc.file, loc.bufnr, loc.row, last)
    local ft = vim.bo[bufnr].filetype
    -- Rust has `'a` lifetimes and no default values, so a quote never opens a string there
    local quotes = ft == 'rust' and '"' or '"\'`'
    local text = table.concat(lines, '\n')
    local close = scan(text, loc.col + 1, quotes)
    if not close or not (CALLABLE[loc.kind] or holds_function(text:sub(loc.end_col + 1))) then
      return cb(nil)
    end
    -- a return type follows on the same line and ends where the body starts
    local rest = text:sub(close + 1):match('^[^\n]*')
    local ret = rest:match('^(.-)%s*:%s*$') or rest:match('^(.-)%s*[{;]')
    ret = (ret or rest:match('^(.-)%s*=>') or rest:match('^%s*%->.*') or ''):gsub('%s*=>.*$', '')
    -- what precedes the declaration on its line (`class K {`, `impl S {`) is not part of it
    local head = collapse(text:sub(1, loc.col):gsub('^.*[{};]', ''):gsub('^%s+', ''))
    if ft == 'lua' or head:find('^#') then -- the body of a one-line function or macro
      ret = ''
    end
    local label = head .. collapse(text:sub(loc.col + 1, close)) .. collapse(ret)

    local _, params = scan(label, #head + 1, quotes)
    params = params or {}
    if call.recv and params[1] and is_self(label:sub(params[1][1], params[1][2])) then
      table.remove(params, 1)
    end
    local named, variadic
    for i, p in ipairs(params) do
      local param = label:sub(p[1], p[2])
      if call.keyword and param:match('^%**([%w_]+)') == call.keyword then
        named = i - 1
      end
      -- `*args`, `...`, `xs ...int` take every further argument
      if not variadic and (param:find('^%*[^*]') or param:find('...', 1, true)) then
        variadic = i - 1
      end
      params[i] = { p[1] - 1, p[2] }
    end
    local active = named or variadic and math.min(call.active, variadic) or call.active
    cb({ label = label, parameters = params, active = active, loc = loc })
  end)
end

---@param sig tsl.Signature
---@return lsp.SignatureHelp
local function signature_help(sig)
  -- byte offsets: what vim.lsp.util renders, whatever encoding was negotiated
  local parameters = vim.tbl_map(function(p)
    return { label = p }
  end, sig.parameters)
  return {
    signatures = { { label = sig.label, parameters = parameters, activeParameter = sig.active } },
    activeSignature = 0,
    activeParameter = sig.active,
  }
end

local ns = api.nvim_create_namespace('nvim-treesitter-locals.signature')

--- Show the signature of the call around the cursor in a floating window.
function M.signature_help()
  local bufnr = api.nvim_get_current_buf()
  M.signature(bufnr, symbols.cursor(bufnr), function(sig)
    if not sig then
      return vim.notify('nvim-treesitter-locals: no signature', vim.log.levels.INFO)
    end
    local util, ft = vim.lsp.util, vim.bo[bufnr].filetype
    local lines, hl = util.convert_signature_help_to_markdown_lines(signature_help(sig), ft)
    local float = util.open_floating_preview(lines or {}, 'markdown', { focus_id = 'tsl.sig' })
    if hl then
      vim.hl.range(float, ns, 'LspSignatureActiveParameter', { hl[1], hl[2] }, { hl[3], hl[4] })
    end
  end)
end

M.lsp = {
  capabilities = { signatureHelpProvider = { triggerCharacters = { '(', ',' } } },
  handlers = {
    ['textDocument/signatureHelp'] = function(bufnr, params, reply)
      M.signature(bufnr, { params.position.line, params.position.character }, function(sig)
        reply(sig and signature_help(sig) or nil)
      end)
    end,
  },
}

return M
