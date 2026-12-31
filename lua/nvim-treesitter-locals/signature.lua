-- Signature help: inside the argument list of a call, the declaration of the function being
-- called and the parameter the cursor is on. The call is found in the syntax tree, the
-- signature is read from the text of the declaration.

local api = vim.api
local ts = vim.treesitter
local locals = require('nvim-treesitter-locals.locals')
local partial = require('nvim-treesitter-locals.partial')
local symbols = require('nvim-treesitter-locals.symbols')
local langs = require('nvim-treesitter-locals.lang')

local M = {}

---@class tsl.Signature
---@field label string the declaration, on one line
---@field parameters integer[][] {start, end} byte offsets into `label` (0-based, end exclusive)
---@field active integer 0-based index of the parameter under the cursor (may exceed `parameters`)
---@field loc tsl.Location the definition the signature was read from

local MAX_LINES = 30 -- of a declaration, read to find the end of its parameter list
local INHERITS = { python = true, ecma = true } -- where a class without a constructor has that of its base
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

---@class tsl.Count how many arguments a C++ call has, or a function takes
---@field call boolean
---@field total integer with those that have a default
---@field required integer
---@field variadic boolean it may be more

--- For the call or declaration of a C++ function with its name at `node`. nil: unclear.
---@param node TSNode?
---@param source integer|string
---@return tsl.Count?
local function count(node, source)
  local name, callee = node, nil
  while node and not callee do
    callee = node:field('function')[1] or node:type() == 'function_declarator' and node:field('declarator')[1]
    if not callee then
      node = node:parent()
    end
  end
  local list = node and (node:field('arguments')[1] or node:field('parameters')[1])
  local called = list and callee_name(callee)
  if not called or not called:equal(name) or list:has_error() then
    return nil
  end
  local out = { call = list:type() == 'argument_list', total = 0, required = 0, variadic = false }
  for child in list:iter_children() do
    local ctype = child:type()
    if ctype == 'parameter_pack_expansion' then
      return nil -- `f(args...)`
    elseif ctype == '...' or ctype == 'variadic_parameter_declaration' then
      out.variadic = true
    elseif child:named() and ctype ~= 'comment' and ts.get_node_text(child, source) ~= 'void' then -- `f(void)`
      out.total = out.total + 1
      out.required = out.required + (ctype == 'optional_parameter_declaration' and 0 or 1)
      -- `f(ARGS)`: a macro may stand for several
      out.variadic = out.variadic or out.call and ts.get_node_text(child, source):find('^%u[%u%d_]*%f[(%z]') ~= nil
    end
  end
  return out
end

--- How many arguments the C++ function that is called or declared under `pos` has.
---@param bufnr integer
---@param pos integer[]
---@return tsl.Count?
function M.count_at(bufnr, pos)
  local parser = locals.parser(bufnr)
  if not parser then
    return nil
  end
  parser:parse({ pos[1], 0, pos[1] + 1, 0 })
  local range = { pos[1], pos[2], pos[1], pos[2] + 1 }
  return count(parser:language_for_range(range):named_node_for_range(range), bufnr)
end

--- How many arguments the C++ function with its name at `loc` takes, read from its text.
---@param loc tsl.Location
---@return tsl.Count?
function M.count_of(loc)
  local last = math.min(loc.range and loc.range[2] or loc.row, loc.row + MAX_LINES)
  local lines = symbols.read_lines(loc.file, loc.bufnr, loc.row, last)
  local text = 'void ' .. table.concat(lines, '\n'):sub(loc.col + 1)
  return count(ts.get_string_parser(text, 'cpp'):parse()[1]:root():named_descendant_for_range(0, 5, 0, 6), text)
end

--- The type a C++ variable is constructed from, for the list in `T name(1, 2)`.
---@param list TSNode
---@return TSNode?
local function constructed(list)
  local declarator = list:parent()
  local kind = declarator and declarator:type()
  local declaration = declarator and declarator:parent()
  -- `T name(a)` in a function parses as the prototype of a function, which nobody writes there
  if declaration and declaration:type() == 'declaration'
    and (kind == 'init_declarator' or kind == 'function_declarator' and declaration:parent():type() == 'compound_statement') then
    return declaration:field('type')[1]
  end
end

--- The innermost call whose argument list is open at `pos`.
---@param bufnr integer
---@param pos integer[]
---@return { name: integer[], active: integer, count: integer, recv?: string, keyword: string?, from: integer[] }?
---  `from`: row, column and byte behind the `(`; `count`: arguments written so far; `recv`: last name of the object a method is called on, or its text
local function find_call(bufnr, pos)
  local parser = locals.parser(bufnr)
  if not parser then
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
    elseif sib and constructed(list) then
      callee = constructed(list)
    elseif sib and sib:prev_sibling() and sib:prev_sibling():named() then
      callee = sib:prev_sibling() -- unfinished call: the tokens lie flat in an ERROR node
    end
    local name = callee and callee_name(callee)
    if name then
      local sep = name:prev_sibling()
      local keyword = node:named() and node:field('name')[1]
      local object = sep and not sep:named() and sep:type() ~= '::' and sep:prev_sibling()
      if object and ts.get_node_text(sep, bufnr) == '.' and vim.bo[bufnr].filetype == 'lua' then
        object = nil -- `a.f(x)` passes no self
      end
      local recv = object and ts.get_node_text(object, bufnr) or nil
      -- the rest of the arguments, to tell overloads apart
      local count, after = commas + (node:type() ~= '(' and 1 or 0), node:next_sibling()
      while after and after:type() ~= ')' do
        if after:type() == ',' or after:named() and count == 0 then
          count = count + 1
        end
        after = after:next_sibling()
      end
      return {
        name = { name:start() },
        from = { sib:end_() },
        active = commas,
        count = count,
        recv = recv and (recv:match('^[%w_.]*%.([%w_]+)$') or recv),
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

--- Where the text of a line in front of a declared name starts to be about that name: after an
--- opening `class K {`, a finished statement, or the entry before it in a list.
---@param head string
---@return string
local function own_head(head)
  head = head:gsub('^.*[{};]', '')
  local flat = head
  for _, pair in ipairs({ '%b()', '%b[]', '%b<>' }) do -- commas in these separate something else
    flat = flat:gsub(pair, function(s)
      return ('x'):rep(#s)
    end)
  end
  return head:sub(#(flat:match('^.*,') or '') + 1)
end

--- The signature a definition's text gives.
---@param loc tsl.Location
---@param call table see find_call
---@param bufnr integer
---@param constructor? boolean
---@return tsl.Signature?, boolean? variadic
local function describe(loc, call, bufnr, constructor)
  if not loc.range then
    return nil
  end
  local last = math.min(math.max(loc.range[2], loc.row), loc.row + MAX_LINES)
  local lines = symbols.read_lines(loc.file, loc.bufnr, loc.row, last)
  local ft = vim.bo[bufnr].filetype
  -- Rust has `'a` lifetimes and no default values, so a quote never opens a string there
  local quotes = ft == 'rust' and '"' or '"\'`'
  local text = table.concat(lines, '\n')
  local close = scan(text, loc.col + 1, quotes)
  -- what precedes the declaration on its line (`class K {`, `impl S {`) is not part of it
  local head = collapse(own_head(text:sub(1, loc.col)):gsub('^%s+', ''))
  local record = head:find('%f[%w]record%s*$') -- its header declares the constructor
  if not close or not (constructor or record or CALLABLE[loc.kind] or holds_function(text:sub(loc.end_col + 1))) then
    return nil
  end
  -- a return type follows on the same line and ends where the body starts
  local rest = text:sub(close + 1):match('^[^\n]*')
  local ret = rest:match('^(.-)%s*:%s*$') or rest:match('^(.-)%s*[{;]')
  ret = (ret or rest:match('^(.-)%s*=>') or rest:match('^%s*%->.*') or ''):gsub('%s*=>.*$', '')
  if ft == 'lua' or head:find('^#') then -- the body of a one-line function or macro
    ret = ''
  end
  local label = head .. collapse(text:sub(loc.col + 1, close)) .. collapse(ret)

  local _, params = scan(label, #head + 1, quotes)
  params = params or {}
  local self = params[1] and label:sub(params[1][1], params[1][2])
  -- `K.scale(k, 2)` passes the object itself
  local through_type = ft ~= 'lua' and (call.recv == loc.recv or call.imports[call.recv])
  if self and is_self(self) and (constructor or call.recv and (not through_type or self:find('^cls'))) then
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
  return { label = label, parameters = params, active = active, loc = loc }, variadic ~= nil
end

--- Constructors in the body of the class at `loc`. Read from the syntax tree of its file: many are
--- no definitions of a name of their own.
---@param loc tsl.Location
---@param lang string
---@return tsl.Location[]
local function constructors(loc, lang)
  local found = {}
  if not loc.range or loc.vis == 'extern' then
    return found
  end
  local lines = symbols.read_lines(loc.file, loc.bufnr, 0, loc.range[2])
  if (lines[loc.range[1] + 1] or ''):find('^%S') then -- it stands for itself: leave out what is above it
    for i = 1, loc.range[1] do
      lines[i] = ''
    end
  end
  local text = table.concat(lines, '\n') .. '\n'
  local names = { constructor = true, __init__ = true, [loc.name] = true }
  local root = ts.get_string_parser(text, lang):parse()[1]:root()
  local name = root:named_descendant_for_range(loc.row, loc.col, loc.row, loc.end_col)
  local body = name and name:parent():field('body')[1]
  local function visit(node)
    for child in node:iter_children() do
      local named = child:field('parameters')[1] and (child:field('name')[1] or child:field('declarator')[1])
      if named and names[ts.get_node_text(named, text)] then
        local row, col, _, end_col = named:range()
        found[#found + 1] = vim.tbl_extend('force', loc, { row = row, col = col, end_col = end_col, range = { row, (child:end_()) } })
      elseif not child:field('body')[1] or child:type():find('template') then -- not into nested classes and methods
        visit(child)
      end
    end
  end
  if body then
    visit(body)
  end
  return found
end

--- Signature of the function called around `pos`.
---@param bufnr integer
---@param pos integer[] {row, col}, 0-based byte column
---@param cb fun(sig: tsl.Signature?)
function M.signature(bufnr, pos, cb)
  local call = find_call(bufnr, pos)
  local analysis = call and partial.get(bufnr, call.name, call.from, pos)
  if not call or not analysis then
    return cb(nil)
  end
  call.imports = {}
  for _, import in ipairs(analysis.imports) do
    call.imports[import.name or ''] = true
  end
  symbols.definition(bufnr, call.name, function(locs, decls)
    local best, score
    local function consider(loc, constructor)
      local sig, variadic = describe(loc, call, bufnr, constructor)
      if sig then
        -- the overload with this many parameters, else one with room for the arguments, else the first
        local fits = #sig.parameters == call.count and 3 or (#sig.parameters > call.count or variadic) and 2 or 1
        if not best or fits > score then
          best, score = sig, fits
        end
      end
    end
    for _, loc in ipairs(locs) do
      consider(loc)
    end
    -- the constructor of a class or, where that is inherited, of the first base that has one
    local seen = {}
    local function construct(classes, done)
      local class = table.remove(classes, 1)
      if best or not class then
        return done()
      end
      local key = class.file .. ':' .. class.row .. ':' .. class.col
      if seen[key] then
        return construct(classes, done)
      end
      seen[key] = true
      for _, constructor in ipairs(constructors(class, analysis.lang)) do
        consider(constructor, true)
      end
      if best or not INHERITS[langs.group(analysis.lang)] then
        return construct(classes, done)
      end
      symbols.bases(bufnr, class, function(bases)
        construct(vim.list_extend(bases, classes), done)
      end, analysis)
    end
    construct(best and {} or locs, function()
      -- only the header has it: `#define m_free free` stands for it where that is not included
      vim.iter(not best and decls or {}):each(consider)
      cb(best)
    end)
  end, true, true, analysis)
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

--- Show the signature of the call around the cursor in a floating window (treesitter only).
function M.signature_help_ts()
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

--- Show the signature of the call around the cursor: a language server when one is attached,
--- treesitter otherwise.
function M.signature_help()
  if require('nvim-treesitter-locals.lsp').has_server(api.nvim_get_current_buf(), 'textDocument/signatureHelp') then
    vim.lsp.buf.signature_help()
  else
    M.signature_help_ts()
  end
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
