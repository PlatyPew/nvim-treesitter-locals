-- Fades unused local variables and imports, and says nothing else about them. A name is faded only when it is
-- certain: nothing in the file refers to it, and every other place its word stands in is known to be something else.

local api = vim.api
local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')
local locals = require('nvim-treesitter-locals.locals')
local lsp = require('nvim-treesitter-locals.lsp')
local set, get_text = langs.set, vim.treesitter.get_node_text

local M = {}

local ns = api.nvim_create_namespace('nvim-treesitter-locals-unused')
-- As in highlight.lua: the autocmds of a buffer are what makes it enabled.
local group = api.nvim_create_augroup('NvimTreesitterLocalsUnused', { clear = true })

local DELAY = 500 -- ms without a key
local MAX_HERE = 32 * 1024 -- to analyze as much takes some 30 ms; what is larger another process does

-- What a declared name may sit in, below its declaration. No loops, parameters, `with`, `catch` or conditions.
local PATTERN = set(
  'variable_list assignment_statement expression_list pattern_list tuple_pattern list_pattern variable_declarator object_pattern'
    .. ' array_pattern pair_pattern init_declarator pointer_declarator array_declarator'
)
-- Those of them that take apart what is on the right by the place: a name nobody needs has to stand there, too.
-- (Go wants `_` for it.)
local PLACES = set('variable_list pattern_list tuple_pattern list_pattern array_pattern')
local DECLARATION = set(
  'variable_declaration lexical_declaration assignment short_var_declaration var_spec local_variable_declaration'
    .. ' let_declaration declaration'
)
local WRAPPER = set('expression_statement var_declaration var_spec_list')
-- What the statement has to stand in, so that it is not the head of an `if` or a loop.
local BLOCK =
  set('block statement_block compound_statement statement_list chunk program source_file')
local FUNCTION = set(
  'arrow_function function_expression generator_function class function_definition lambda func_literal closure_expression'
    .. ' lambda_expression struct_declaration enum_declaration union_declaration opaque_declaration'
)
local IMPORT =
  set('import_statement import_from_statement import_spec import_declaration use_declaration')
local CALL = set('call_expression try_expression await_expression macro_invocation')
local C = set('c cpp')
local ECMA = set('javascript typescript tsx')
-- Calls that may reach any variable by its name.
local DYNAMIC = set('eval exec execfile locals globals vars getlocal')
-- JSX is compiled to calls of these.
local JSX = set('React h Fragment jsx createElement')
-- The top level of the standard library of Go. The name of any other package may differ from its path.
local GO = set(
  'archive bufio bytes cmp compress container context crypto database debug embed encoding errors expvar flag fmt go hash html'
    .. ' image io iter log maps math mime net os path plugin reflect regexp runtime slices sort strconv strings structs sync'
    .. ' syscall testing text time unicode unique unsafe weak'
)
-- Modules of Rust without public traits: an unnamed trait may still be used, through its methods.
local NO_TRAITS = set('collections sync path rc cell time thread')
-- Macros of Rust known to use nothing but what they are given.
local STD_MACROS = set(
  'assert assert_eq assert_ne cfg concat dbg debug_assert debug_assert_eq debug_assert_ne env eprint eprintln format'
    .. ' format_args include_bytes include_str matches panic print println thread_local todo unimplemented unreachable vec write'
    .. ' writeln'
)

---@alias tsl.UnusedName { row: integer, col: integer, end_col: integer, name: string, import: boolean, doubt?: 'item'|'module' }

local function has_child(node, types)
  for child in node:iter_children() do
    if types[child:type()] or child:type() == 'expression_list' and has_child(child, types) then
      return true
    end
  end
  return false
end

--- The outermost pattern like `a, (b, c)` around a name.
---@return TSNode?
local function places(node)
  local out
  while node and PATTERN[node:type()] do
    out, node = PLACES[node:type()] and node or out, node:parent()
  end
  return out
end

--- The declaration of a local variable around its name.
---@return TSNode?
local function declaration(node, lang, source)
  local decl = node:parent()
  while decl and PATTERN[decl:type()] do
    if has_child(decl, FUNCTION) or has_child(decl, { rest_pattern = true }) then
      return nil
    end
    decl = decl:parent()
  end
  local around = decl and DECLARATION[decl:type()] and decl:parent()
  while around and WRAPPER[around:type()] do
    around = around:parent()
  end
  if not around or not BLOCK[around:type()] or has_child(decl, FUNCTION) then
    return nil
  end
  local whole = get_text(decl, source)
  local at = select(3, node:start()) - select(3, decl:start())
  local head, tail = whole:sub(1, at), whole:sub(at + 1)
  local before = decl:prev_named_sibling()
  if
    head:find('[@[]') -- an annotation (Java), `[[maybe_unused]]`
    or head:find('^using') -- (JavaScript)
    or head:find('^pub') -- (Zig)
    or whole:lower():find('unused')
    or whole:find('__attribute')
    or tail:find('^[%w_]+%s*<%s*close') -- (Lua)
    or before and before:type() == 'attribute_item' -- (Rust)
  then
    return nil
  end
  while lang == 'lua' and before and before:type() == 'comment' do
    if get_text(before, source):find('@class') then
      return nil -- it is there for the type
    end
    before = before:prev_named_sibling()
  end
  -- an object may be there for its destructor: what a call gives (Rust), a class (C++)
  local value = decl:field('value')[1]
  if lang == 'rust' and value and CALL[value:type()] then
    return nil
  elseif C[lang] then
    local ctype = decl:field('type')[1]
    ctype = ctype and ctype:type() or ''
    if
      lang == 'cpp'
      and not ctype:find('^primitive')
      and not ctype:find('^sized')
      and node:parent():type() ~= 'pointer_declarator'
    then
      return nil
    end
    while around and around:type() ~= 'function_definition' do
      around = around:parent()
    end
    local fn = around and around:field('declarator')[1]
    while fn and fn:type() ~= 'function_declarator' do
      fn = fn:field('declarator')[1]
    end
    -- (a struct behind a macro looks like a function, with more words behind the parameters)
    return fn and fn:named_child_count() == 2 and decl or nil
  end
  return decl
end

--- The statement of an import that is there for its name only.
---@return TSNode?
---@return string? doubt other files may take the name from this one (see tsl.UnusedName)
local function import_statement(node, name, lang, source, path)
  local stmt, inner = node:parent(), node
  while stmt and not IMPORT[stmt:type()] do
    inner, stmt = stmt, stmt:parent()
  end
  local around = stmt and stmt:parent()
  if not stmt or not around then
    return nil
  end
  local alias = node:parent():field('alias')[1]
  local item = alias and node:parent():field('name')[1]
  if item and get_text(item, source) == name then
    return nil -- `import x as x` offers it to others
  end
  if lang == 'python' then
    local from = stmt:field('module_name')[1]
    local top = around:type() == 'module'
      or around:type() == 'block' and around:parent():type() == 'function_definition'
    local module = from and get_text(from, source)
    local package = not from and inner:type() == 'dotted_name' and inner:named_child_count() > 1
    -- `from . import signals`: a file, which may be there for what it does; `from ._impl import api` makes it public
    local file = module
        and (module:find('^%.+$') or module:find('%f[%w_]_') or path:find(
          '/' .. module:gsub('%.', '/') .. '/',
          1,
          true
        ))
      or not module and vim.uv.fs_stat(vim.fs.dirname(path) .. '/' .. name .. '.py')
    -- (the tests of pytest see what conftest.py imports)
    if
      not top
      or file
      or package
      or name == 'readline'
      or path:find('__init__%.py$')
      or path:find('conftest%.py$')
      or path:find('%.pyi$')
    then
      return nil
    end
    return stmt, around:type() == 'module' and (module and 'item' or 'module') or nil
  elseif ECMA[lang] and JSX[name] then
    return nil
  elseif lang == 'rust' then
    local whole = get_text(stmt, source)
    local module = whole:match('^use%s+std::([%w_]+)::')
    if
      not whole:find('^use')
      or name:find('^%u.*%l') and not NO_TRAITS[module]
      or name:find('^%u$')
    then
      return nil
    end
  end
  return stmt
end

local function within(row, col, range)
  return (row > range[1] or row == range[1] and col >= range[2])
    and (row < range[3] or row == range[3] and col < range[4])
end

--- Names in a file that certainly nothing uses.
---@param analysis tsl.Analysis
---@param root TSNode the tree it was made from
---@param lines string[]
---@param path string
---@return tsl.UnusedName[] doubt: unless another file takes this item or module from this one (Python)
function M.find(analysis, root, lines, path)
  local lang = analysis.lang
  local source = table.concat(lines, '\n') .. '\n'
  local found, words = {}, {}
  local function add(name, def, stmt, sym, doubt, pattern)
    if
      (lines[stmt:start() + 1] .. lines[def.row + 1] .. lines[stmt:end_() + 1]):lower():find('noqa')
    then
      return
    end
    local import = not sym or sym.kind == 'import' or sym.imports ~= nil -- (`local m = require('m')`)
    found[#found + 1] = {
      row = def.row,
      col = def.col,
      end_col = def.end_col,
      name = name,
      sym = sym,
      import = import,
      doubt = doubt,
      own = import and { stmt:range() } or nil,
      pattern = pattern,
      -- (a macro of Rust may use what is imported where it is called)
      range = sym and not (import and lang == 'rust') and sym.scope or { 0, 0, #lines, 0 },
    }
    words[name] = {}
  end
  -- the files of `mod name;` can see private imports
  local shared = lang == 'rust' and ('\n' .. source):find('\n%s*[%w()]*%s*mod%s+[%w_]+%s*;')
  for _, sym in ipairs(analysis.symbols) do
    local def = #sym.defs == 1 and #sym.refs == 0 and sym.defs[1]
    local import = sym.kind == 'import'
    if
      def
      and not def.decl
      and sym.name:find('^[%a\128-\255][%w_\128-\255]*$')
      and sym.kind ~= 'function'
      and not (C[lang] and sym.name:find('^[%u%d_]+$')) -- `struct { .. } PACKED;`
      and (
        sym.vis == 'local'
        or import and sym.vis == 'extern'
        or lang == 'lua' and sym.vis == 'file'
      )
    then
      local node = root:named_descendant_for_range(def.row, def.col, def.row, def.end_col)
      local stmt, doubt = node and declaration(node, lang, source), nil
      if node and not stmt and import and not shared then
        stmt, doubt = import_statement(node, sym.name, lang, source, path)
      end
      local up = stmt
      while
        up
        and not (import and IMPORT[stmt:type()])
        and not up:type():find('^class')
        and not up:type():find('^declaration_list')
      do
        if up:has_error() and (up:parent() or sym.vis ~= 'local') then
          stmt = nil
          break
        end
        up = up:parent()
      end
      if stmt then
        add(sym.name, def, stmt, sym, doubt, places(node:parent()))
      end
    end
  end
  for _, import in ipairs(lang == 'go' and analysis.imports or {}) do
    local pos, name = import.pos, import.name
    if
      pos
      and not import.alias
      and GO[import.path:match('^[^/]+')]
      and lines[pos[1] + 1]:sub(pos[2] + 1, pos[3]) == name
    then
      local node = root:named_descendant_for_range(pos[1], pos[2], pos[1], pos[3])
      add(name, { row = pos[1], col = pos[2], end_col = pos[3] }, node, nil)
    end
  end
  if #found == 0 then
    return found
  end

  -- every place their words stand in, once through the text
  local dynamic, macro, foreign = {}, false, false
  local cpp = C[lang]
  local macros = {} -- those of the file
  for name in source:gmatch(cpp and '#%s*define%s+([%w_]+)' or 'macro_rules!%s*([%w_]+)') do
    macros[name] = true
  end
  for i, line in ipairs(lines) do
    macro = cpp and (line:find('^%s*#') ~= nil or macro and lines[i - 1]:find('\\%s*$') ~= nil)
    for col, word, stop in line:gmatch('()([%a_\128-\255][%w_\128-\255]*)()') do
      if
        lang == 'rust'
        and line:find('^!%s*[%(%[{]', stop)
        and not macros[word]
        and not STD_MACROS[word]
      then
        foreign = true -- a macro of another file: may name what is imported here
      end
      if cpp and word:find('^%u[%u%d_]+$') and not macros[word] and line:find('^%s*[(;]', stop) then
        dynamic[#dynamic + 1] = { i - 1, col - 1 } -- a macro of another file: may use `ret`
      elseif cpp and word == 'include' and macro then
        dynamic[#dynamic + 1] = { i - 1, col - 1 } -- so may code that is included in a function
      elseif words[word] then
        table.insert(words[word], { i - 1, col - 1, macro })
      elseif DYNAMIC[word] and line:find('^%s*%(', stop) then
        dynamic[#dynamic + 1] = { i - 1, col - 1 }
      end
    end
  end

  --- Whether the word at `at` may be a use of `item`.
  local function uses(item, at)
    local row, col = at[1], at[2]
    if row == item.row and col == item.col or item.own and within(row, col, item.own) then
      return false
    elseif at[3] then
      return true -- in a macro
    elseif not within(row, col, item.range) then
      return false
    end
    local occ = analysis:at(row, col)
    local other = occ and occ.sym ~= item.sym and not occ.lex and occ.sym.vis
    if other == 'local' and item.import and lang == 'python' then
      return true -- a parameter of a test may ask pytest for what is imported
    end
    if
      other == 'member'
      and item.import
      and lang == 'java'
      and not lines[row + 1]:sub(1, col):find('%.%s*$')
    then
      return true -- `make()` with `import static a.B.make;`
    end
    if other == 'member' or other == 'local' or other == 'file' and lang == 'lua' then
      local node = (lang == 'rust' or item.import)
          and root:named_descendant_for_range(row, col, row, col + #item.name)
        or nil
      while node do
        if node:type() == 'token_tree' or item.import and node:type() == 'ERROR' then
          return true
        end
        node = node:parent()
      end
      return false
    end
    if item.import and lang ~= 'lua' and lang ~= 'zig' then
      return true -- also in a comment, which may hold types
    end
    local node = root:descendant_for_range(row, col, row, col + #item.name)
    return not node or not node:type():find('comment')
  end
  local unused = {} ---@type table<string, table<string, true>> the names, by the pattern they stand in
  found = vim.tbl_filter(function(item)
    local used = foreign and item.import
      or vim.iter(dynamic):any(function(at)
        return within(at[1], at[2], item.range)
      end)
      or vim.iter(words[item.name]):any(function(at)
        return uses(item, at)
      end)
    if not used and item.pattern then
      local id = item.pattern:id()
      unused[id] = unused[id] or { _ = true }
      unused[id][item.name] = true
    end
    return not used
  end, found)
  local out = {}
  for _, item in ipairs(found) do
    local names = item.pattern
      and get_text(item.pattern, source):gmatch('[%a_\128-\255][%w_\128-\255]*')
    if
      not names
      or vim.iter(names):all(function(name)
        return unused[item.pattern:id()][name]
      end)
    then
      out[#out + 1] = {
        row = item.row,
        col = item.col,
        end_col = item.end_col,
        name = item.name,
        import = item.import,
        doubt = item.doubt,
      }
    end
  end
  return out
end

--- The same for a text, as worker.lua does it.
---@param text string
---@param lang string
---@param path string
function M.scan(text, lang, path)
  local root = locals.parse(text, lang)
  local analysis = locals.analyze(root, text, lang)
  return analysis and M.find(analysis, root, vim.split((text:gsub('\n$', '')), '\n'), path) or {}
end

--- Whether another file of the project may take `name` from the Python file `path`.
local function reexported(idx, path, name)
  local module, package = index.module_name(path), vim.fs.basename(vim.fs.dirname(path))
  for other, entry in pairs(idx.files) do
    for _, import in ipairs(other ~= path and entry.lang == 'python' and entry.imports or {}) do
      if
        import.path:match('[^.]*$') == module
        and (not import.name or (import.item or import.name) == name)
      then
        return true -- (`from m import *` has no name)
      end
    end
  end
  for other, syms in index.each(idx, name) do
    local imports = other ~= path and idx.files[other].lang == 'python' and idx.files[other].imports
    for _, sym in ipairs(imports and syms or {}) do
      for _, ref in ipairs(sym.vis == 'member' and sym.refs or {}) do -- `m.name`, `package.name`
        local from = { ref.recv }
        for _, n in ipairs(ref.via or {}) do
          vim.list_extend(from, { imports[n].path, imports[n].item or imports[n].name })
        end
        for _, at in ipairs(from) do
          at = at:match('[^.]*$')
          if at == module or at == package then
            return true
          end
        end
      end
    end
  end
  return false
end

---@class tsl.Unused what is known of an enabled buffer
---@field timer? uv.uv_timer_t
---@field process? vim.SystemObj looks at it
---@field tick? integer when it was looked at last; nil: once more, please
---@field names table<integer, string> by extmark
local state = {} ---@type table<integer, tsl.Unused>

local function clear(bufnr)
  api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
  state[bufnr].names = {}
end

local function draw(bufnr, found)
  clear(bufnr)
  local own, at =
    state[bufnr], api.nvim_win_get_buf(0) == bufnr and api.nvim_win_get_cursor(0) or { 0, 0 }
  for _, item in ipairs(found) do
    if at[1] == item.row + 1 and at[2] >= item.col and at[2] <= item.end_col then
      own.tick = nil -- it may just have been written: when the cursor has left it
    else
      local id = api.nvim_buf_set_extmark(bufnr, ns, item.row, item.col, {
        end_col = item.end_col,
        hl_group = 'TSUnused',
        priority = vim.hl.priorities.diagnostics,
        invalidate = true, -- gone with its text
        undo_restore = false,
      })
      own.names[id] = item.name
    end
  end
end

local function inserting()
  return api.nvim_get_mode().mode:find('[iR]') ~= nil
end

--- Draw what was found when the buffer was at `tick`, but nothing another file may use.
---@param found tsl.UnusedName[]
local function show(bufnr, tick, path, found)
  local function draw_but(used)
    if not state[bufnr] or not api.nvim_buf_is_loaded(bufnr) then
      return
    elseif inserting() then
      state[bufnr].tick = nil -- again, when that is over
    elseif api.nvim_buf_get_changedtick(bufnr) == tick then
      draw(
        bufnr,
        vim.tbl_filter(function(item)
          return not item.doubt or not used(item)
        end, found)
      )
    end
  end
  local root = vim.iter(found):any(function(item)
    return item.doubt
  end) and index.root(bufnr)
  if not root then
    return draw_but(function(item)
      return item.doubt == 'item'
    end)
  end
  index.update(root, function(idx)
    draw_but(function(item)
      return reexported(idx, path, item.name)
    end)
  end, nil, nil, true)
end

local function update(bufnr)
  local tick, own = api.nvim_buf_get_changedtick(bufnr), state[bufnr]
  own.tick = tick
  local parser = locals.supported(bufnr) and locals.parser(bufnr)
  if
    not parser
    or index.large(bufnr)
    or lsp.has_server(bufnr, 'textDocument/diagnostic')
    or lsp.has_server(bufnr, 'textDocument/definition')
  then
    return clear(bufnr)
  end
  local lines, path = api.nvim_buf_get_lines(bufnr, 0, -1, false), index.path(bufnr)
  if api.nvim_buf_get_offset(bufnr, #lines) > MAX_HERE then
    local process
    process = index.work(
      { unused = { table.concat(lines, '\n') .. '\n', parser:lang(), path } },
      function(output)
        if own.process == process then -- (else it was stopped)
          own.process = nil
          local ok, found = pcall(vim.mpack.decode, output)
          show(bufnr, tick, path, ok and type(found) == 'table' and found or {})
        end
      end
    )
    own.process = process
    if process then
      return
    end
  end
  local analysis = locals.get(bufnr)
  show(
    bufnr,
    tick,
    path,
    analysis
        and M.find(
          analysis,
          locals.tree(parser:trees()[1]:root(), bufnr, analysis.lang),
          lines,
          path
        )
      or {}
  )
end

local function stop(bufnr)
  local timer, process = state[bufnr].timer, state[bufnr].process
  if timer and not timer:is_closing() then
    timer:close()
  end
  if process then
    process:kill('sigterm')
    state[bufnr].tick = nil
  end
  state[bufnr].timer, state[bufnr].process = nil, nil
end

--- Look at the buffer once no key was pressed for a moment.
local function later(bufnr)
  stop(bufnr)
  state[bufnr].timer = vim.defer_fn(function()
    state[bufnr].timer = nil
    if not api.nvim_buf_is_loaded(bufnr) or inserting() then
      return -- until it is left
    elseif api.nvim_get_mode().mode ~= 'n' then
      later(bufnr)
    elseif state[bufnr].tick ~= api.nvim_buf_get_changedtick(bufnr) then
      update(bufnr)
    end
  end, DELAY)
end

--- Take back what is faded on the line of the cursor and no longer the name that it was.
local function check(bufnr)
  local row = api.nvim_win_get_cursor(0)[1] - 1
  for _, mark in
    ipairs(
      next(state[bufnr].names)
          and api.nvim_buf_get_extmarks(bufnr, ns, { math.max(row - 1, 0), 0 }, { row, -1 }, {})
        or {}
    )
  do
    local line = api.nvim_buf_get_lines(bufnr, mark[2], mark[2] + 1, false)[1] or ''
    local name = state[bufnr].names[mark[1]]
    if
      line:match('^[%w_\128-\255]+', mark[3] + 1) ~= name
      or line:sub(1, mark[3]):find('[%w_\128-\255]$')
    then
      api.nvim_buf_del_extmark(bufnr, ns, mark[1])
    end
  end
end

--- Fade unused local variables and imports in a buffer.
---@param bufnr? integer
function M.enable(bufnr)
  bufnr = (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
  M.disable(bufnr) -- enabled before
  state[bufnr] = { names = {} }
  local function on(events, callback)
    api.nvim_create_autocmd(events, { group = group, buffer = bufnr, callback = callback })
  end
  on({ 'InsertLeave', 'BufEnter' }, function()
    later(bufnr)
  end)
  on({ 'TextChanged', 'TextChangedI', 'TextChangedP' }, function(args)
    check(bufnr)
    if args.event == 'TextChanged' then
      later(bufnr)
    end
  end)
  on('CursorMoved', function()
    if state[bufnr].timer or not state[bufnr].tick then
      later(bufnr)
    end
  end)
  on({ 'LspAttach', 'LspDetach' }, function()
    state[bufnr].tick = nil
    later(bufnr)
  end)
  on('BufReadPost', function() -- read again
    clear(bufnr)
    state[bufnr].tick = nil
    later(bufnr)
  end)
  on('BufWipeout', function()
    M.disable(bufnr)
  end)
  later(bufnr)
end

--- Stop that in a buffer, and show its names as before.
---@param bufnr? integer
function M.disable(bufnr)
  bufnr = (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
  if not state[bufnr] then
    return
  end
  stop(bufnr)
  clear(bufnr)
  state[bufnr] = nil
  api.nvim_clear_autocmds({ group = group, buffer = bufnr })
end

return M
