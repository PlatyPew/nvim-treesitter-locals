-- Completion of names: what is visible at the cursor in the buffer's symbol table, exported
-- symbols of the workspace, reserved words, and after a member access (`a.`) members.
-- What is being typed is read from the line text: the tree is unreliable in the middle of an edit.

local api = vim.api
local locals = require('nvim-treesitter-locals.locals')
local partial = require('nvim-treesitter-locals.partial')
local index = require('nvim-treesitter-locals.index')
local langs = require('nvim-treesitter-locals.lang')
local locations = require('nvim-treesitter-locals.locations')
local places = require('nvim-treesitter-locals.places')
local ui = require('nvim-treesitter-locals.ui')

local M = {}

---@class tsl.Completion
---@field label string
---@field kind string capture kind (`function`, `var`, `field`, ...) or `keyword`
---@field detail? string file the name comes from, relative to the project root
---@field sort integer rank, lower first
---@field at? integer[] {row, col} of a definition or use of it, in that file or else in the text of tsl.Typing

local MAX_WORKSPACE = 200 -- names taken from other files per request
local IDENT = '[%w_\128-\255]*$'
-- Receivers that mean "the object this code belongs to".
local SELF = locals.SELF
-- Languages where a single `:` reaches a member; elsewhere it is a label, a type or a slice.
local COLON = { lua = true }
-- Languages where an import without `item` is a whole module, and those where a name it does not make
-- up (`alias`) never is; elsewhere (`import store`, `use crate::store`) the path tells.
local MODULES = { lua = true, go = true, zig = true }
local ITEMS = { java = true, ecma = true }
-- Languages where the members of the class around the cursor, inherited ones too, have their bare names.
local BARE = { java = true, cpp = true }
-- Languages where a variable is of one type, and those of them where a value does not have everything that its type has.
local TYPED = langs.set('c cpp go java rust typescript tsx zig')
local VALUES = {
  cpp = langs.set('field method function var'),
  rust = langs.set('field method function'),
  zig = langs.set('field method function'),
}
local CLOSED = langs.set('c cpp go java rust') -- see `closing`

--- What is being typed at `pos`.
---@param bufnr integer
---@param pos integer[] {row, col}, 0-based
---@param lang string
---@return string? prefix nil when no name can be typed here (a number)
---@return string? sep the member access operator before the prefix
---@return string? recv the name before the operator; the path in `require('path').`; `super()` in Python
---@return string? first the name the chain in front of the operator starts with (`a` in `a.b.`)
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
  local required = head:match('%f[%w_]require%s*%(?%s*["\']([^"\']+)["\']%s*%)?$')
  local first = head:match('[%w_.:\128-\255]*$'):match('^[%w_\128-\255]+')
  required = required
    or lang == 'python' and head:find('%f[%w_.]super%s*%([^()]*%)$') and 'super()'
    or nil
  return prefix, sep, required or recv ~= '' and recv or nil, first
end

--- The module whose names can be typed at `pos`: that of `from m import |` or of `import { | } from 'm'`. '' where
--- the import gives a name of its own (`first as |`): one that the file uses already, if any.
---@param bufnr integer
---@param pos integer[] {row, col}, 0-based
---@param prefix string
---@param lang string
---@return string?
---@return boolean? export whether it is a list of `export`: such a name can be `default`
local function importing(bufnr, pos, prefix, lang)
  local row, module, names, export = pos[1], nil, nil, nil
  local line = api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
  local head, tail = line:sub(1, pos[2] - #prefix), line:sub(pos[2] + 1)
  -- ponytail: a list of more lines than this is not known for one
  local function lines(first, last, comment)
    return (
      table
        .concat(api.nvim_buf_get_lines(bufnr, math.max(first, 0), last, false), '\n')
        :gsub(comment .. '[^\n]*', '')
    )
  end
  if lang == 'python' then
    module, names = head:match('^%s*from%s+(%S+)%s+import%s*%(?([^()]*)$')
    if not module and head:find('^[%w_,%s\128-\255]*$') then
      local text = '\n' .. lines(row - 100, row, '#') .. '\n' .. head
      module, names = text:match('^.*\n%s*from%s+(%S+)%s+import%s*%(([%w_,%s\128-\255]*)$')
    end
  elseif
    langs.group(lang) == 'ecma' and ('}/'):find(tail:match('^[%w_$,%s\128-\255]*(.?)'), 1, true)
  then
    local text = tail:gsub('//.*', '') .. '\n' .. lines(row + 1, row + 101, '//')
    module = text:match('^[%w_$,%s\128-\255]*}%s*from%s*["\']([^"\']+)["\']')
    if module then
      text, names = ('\n' .. lines(row - 100, row, '//') .. '\n' .. head):match(
        '^(.*){([%w_$,%s\128-\255]*)$'
      )
      local keyword = text and text:match('%f[%w_$]([ie][mx]port)%f[^%w_$][%w_$%s,]*$')
      if not keyword then
        return nil
      end
      export = keyword == 'export'
      names = names:gsub('%f[%w_$]type%s+$', '')
    end
  end
  local before = names and names:match('[^,]*$') or ''
  return before:find('%sas%s+$') and '' or not before:find('%S') and module or nil, export
end

--- The package whose modules can be typed at `pos`: `a.b` in `from a.b.|` and `import a.b.|`, `..` in `from ..|`.
---@return string?
local function package(bufnr, pos, prefix, lang)
  if lang ~= 'python' then
    return nil
  end
  local head = (api.nvim_buf_get_lines(bufnr, pos[1], pos[1] + 1, false)[1] or ''):sub(
    1,
    pos[2] - #prefix
  )
  local path = head:match('^%s*from%s+([%w_.\128-\255]*%.)$')
    or head:match('^%s*import%s+[%w_.,%s\128-\255]-([%w_.\128-\255]+%.)$')
  return path and path:gsub('([^.])%.$', '%1') or nil
end

--- The folder whose files can be typed at `pos`, in the string of an import in a script: `../a/` in `from '../a/|`.
-- ponytail: nothing behind a `-` or `.` in a name (`./my-f|`): only the word at the cursor is replaced
---@return string?, integer? col of the quote
local function folder_at(bufnr, pos, lang)
  local line = langs.group(lang) == 'ecma'
      and api.nvim_buf_get_lines(bufnr, pos[1], pos[1] + 1, false)[1]
    or ''
  local head, path = line:sub(1, pos[2]):match('^(.*)["\'](%.%.?/[^"\']*)$')
  local import = head
    and (
      head:find('%f[%w_$]from%s*$')
      or head:find('%f[%w_$]import%s*%(?%s*$')
      or head:find('%f[%w_$]require%s*%(%s*$')
    )
  return import and path:match('^(.*/)[%w_\128-\255]*$') or nil, head and #head
end

--- The files and folders in `folder`, as an import in `file` names them.
---@return tsl.Completion[]
local function files_in(file, folder, prefix)
  local items, seen = {}, {}
  for name, kind in vim.fs.dir(vim.fs.normalize(vim.fs.dirname(file) .. '/' .. folder)) do
    local label = kind == 'directory' and name or name:gsub('%.d%.ts$', ''):gsub('%.[jt]sx?$', '')
    if
      vim.startswith(label, prefix)
      and not label:find('^%.')
      and not seen[label]
      and name ~= vim.fs.basename(file)
    then
      seen[label] = true
      items[#items + 1] = { label = label, kind = 'namespace', sort = 1, detail = name }
    end
  end
  table.sort(items, function(a, b)
    return a.label < b.label
  end)
  return items
end

---@class tsl.Typing the text a word was typed in, and what was found in it
---@field root TSNode
---@field own TSNode as the parser made it, see tsl.Pack.tree
---@field analysis? tsl.Analysis
---@field text string
---@field col integer of the cursor
---@field bufnr integer
---@field lang string
---@field before string the text in front of the word
---@field after string the text behind the cursor

---@class tsl.Answer what `at` of the items is about
---@field id integer
---@field typing tsl.Typing
---@field root? string
---@field files table<string, tsl.FileEntry> those that items came from

local answer ---@type tsl.Answer? the last one
local last ---@type tsl.Typing? of the last word that stands nowhere else in its file

--- Whether `word` stands in `text` anywhere but at byte `at`.
local function repeated(text, word, at)
  local from, to = text:find(word, 1, true)
  while from do
    if
      from ~= at
      and not text:find('^[%w_\128-\255]', to + 1)
      and not text:sub(from - 1, from - 1):find('[%w_\128-\255]')
    then
      return true
    end
    from, to = text:find(word, from + 1, true)
  end
  return false
end

--- What the member access at the end of `head` lacks to be a statement: without it `user.na` is a type to the parser of
--- Java, and in Go after an `if`; in Rust the next line gets in its way, and in C++ a body of nothing else is a list of values.
---@param head string the line up to the cursor
---@param lang string
---@return string
local function closing(head, lang)
  local open, block = {}, false
  for bracket in head:gsub('"[^"]*"', ''):gmatch('[()%[%]]') do
    if bracket == '(' or bracket == '[' then
      table.insert(open, 1, bracket == '(' and ')' or ']')
    else
      table.remove(open, 1)
    end
  end
  for _, word in ipairs(lang ~= 'java' and { 'if', 'for', 'while', 'switch', 'match' } or {}) do
    block = block or head:find('%f[%w_]' .. word .. '%s[^{]*$') ~= nil
  end
  return table.concat(open) .. (block and ' {}' or lang ~= 'go' and ';' or '')
end

--- Syntax tree and symbol table for completing at `pos`. With no name typed yet (`a.`) the parser
--- takes the next name in the file for the member, so one is put in for it.
--- While a word is typed they stay those of its first letters, together with the text and cursor of
--- then. They tell the same as long as the tree has the same nodes and nothing else has that name.
--- `require` is analyzed again: it makes the name of a variable that of an import.
---@return tsl.Typing
local function analyze(bufnr, pos, parser, prefix, sep)
  local text = table.concat(api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n') .. '\n'
  local at = api.nvim_buf_get_offset(bufnr, pos[1]) + pos[2]
  local tree = parser:trees()[1]
  ---@type tsl.Typing
  local typing = {
    root = tree:root(),
    own = tree:root(),
    text = text,
    col = pos[2],
    bufnr = bufnr,
    lang = parser:lang(),
    before = text:sub(1, at - #prefix),
    after = text:sub(at + 1),
  }
  local start = at - #prefix + 1
  local alone = prefix ~= ''
    and prefix ~= 'require'
    and not repeated(text, text:match('^[%w_\128-\255]+', start), start)
  if
    alone
    and last
    and last.bufnr == bufnr
    and last.lang == typing.lang
    and last.before == typing.before
    and last.after == typing.after
    and partial.same(last.own, typing.own, pos[1])
  then
    return last
  end
  local nameless = sep and prefix == ''
  local line = CLOSED[typing.lang]
      and sep
      and sep ~= '::'
      and api.nvim_buf_get_lines(bufnr, pos[1], pos[1] + 1, false)[1]
    or nil
  local close = line
      and not line:find('%S', pos[2] + 1)
      and closing(line:sub(1, pos[2]), typing.lang)
    or ''
  if nameless or close ~= '' then
    local here = { pos[1], pos[2], at }
    typing.text, typing.root =
      partial.replace(tree, text, here, here, (nameless and 'x' or '') .. close, typing.lang)
  end
  typing.root = locals.tree(typing.root, typing.text, typing.lang)
  typing.analysis =
    partial.analyze(bufnr, typing.root, typing.text, typing.lang, pos[1], pos[2] - #prefix)
  if not typing.analysis then
    local own = typing.text == text
    typing.analysis = not own and locals.analyze(typing.root, typing.text, typing.lang)
      or own and locals.get(bufnr)
      or nil
    if own or typing.lang ~= 'java' then -- (it does not help there, and asks for another analysis of the buffer)
      partial.keep(bufnr, typing.root, typing.text, typing.analysis)
    end
  end
  last = alone and typing or last
  return typing
end

--- Whether the text before `pos` is prose: a comment or a string.
local function in_text(bufnr, pos)
  local ok, node =
    pcall(vim.treesitter.get_node, { bufnr = bufnr, pos = { pos[1], math.max(pos[2] - 1, 0) } })
  local t = ok and node and node:type() or ''
  return t:find('comment') ~= nil or t:find('string') ~= nil or t:find('char') ~= nil
end

--- The braces of the struct literal in which a field can be named at `row`, `col`: right behind its `{` or a `,`.
---@param root TSNode
---@return TSNode?
local function literal_at(bufnr, root, row, col)
  while row >= 0 do
    local line = (api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''):sub(1, col)
    local at = line:find('%S%s*$')
    local node = at and root:descendant_for_range(row, at - 1, row, at)
    if node and node:type():find('comment') then
      row, col = node:start()
    elseif at then
      return line:find('^[{,]', at) and node:parent() or nil
    else
      row, col = row - 1, -1
    end
  end
end

--- Names that can be typed at a position, best first.
---@param bufnr integer
---@param pos integer[] {row, col}, 0-based byte column
---@param cb fun(items: tsl.Completion[], incomplete: boolean) `incomplete`: typing more of the name
---  can bring up names that are not in `items`
---@param dropped? fun(): boolean whether nobody wants the answer any more
function M.complete(bufnr, pos, cb, dropped)
  bufnr = bufnr == 0 and api.nvim_get_current_buf() or bufnr
  local parser = locals.parser(bufnr)
  if not parser then
    return cb({}, false)
  end
  parser:parse() -- the tree is read below
  local prefix, sep, recv, first = context(bufnr, pos, parser:lang())
  local folder, quote
  if prefix then
    folder, quote = folder_at(bufnr, pos, parser:lang())
  end
  if folder then
    -- a comment, or a string around this one, starts further left; one that is not closed is an error
    local node = parser:named_node_for_range({ pos[1], quote, pos[1], quote + 1 })
    if not node or node:type() ~= 'string' and node:type() ~= 'ERROR' then
      return cb({}, false)
    end
    return cb(files_in(index.path(bufnr), folder, prefix), false)
  elseif not prefix or in_text(bufnr, pos) then
    return cb({}, false)
  end
  local pkg = package(bufnr, pos, prefix, parser:lang())
  local module, export
  if not sep then
    module, export = importing(bufnr, pos, prefix, parser:lang())
  end
  local typing = analyze(bufnr, pos, parser, prefix, sep)
  local tree, analysis, source = typing.root, typing.analysis, typing.text
  if not analysis then
    return cb({}, false)
  end
  local pack = langs.get(analysis.lang)
  local group = langs.group(analysis.lang)
  local file = index.path(bufnr)
  local row, col, start = pos[1], typing.col, pos[2] - #prefix
  local items, seen, incomplete = {}, {}, false
  local body = pack.literal and not sep and literal_at(bufnr, tree, row, start)
  local struct = body and pack.literal(body, source)

  local function add(label, kind, sort, detail, occ)
    local new = sep and group == 'ecma' and label == 'constructor' -- (nobody writes `a.constructor(`)
    if
      not seen[label]
      and not new
      and vim.startswith(label, prefix)
      and not langs.is_operator(label)
    then
      seen[label] = true
      items[#items + 1] = {
        label = label,
        kind = kind,
        sort = sort,
        detail = detail,
        at = occ and { occ.row, occ.col },
      }
    end
  end

  --- Whether an occurrence in the buffer is the word being typed.
  local function typed(o)
    return o.row == row and o.col <= col and col <= o.end_col
  end

  --- Where a symbol of the buffer occurs, but for the word being typed: a definition if there is one.
  local function elsewhere(sym)
    for _, list in ipairs({ sym.defs, sym.refs }) do
      for _, o in ipairs(list) do
        if not typed(o) then
          return o
        end
      end
    end
  end

  --- Where a member is defined on `owner`. `here`: a symbol of the buffer; `public`: others can reach it.
  local function owned(sym, owner, here, public)
    return sym.vis == 'member'
      and vim.iter(sym.defs):find(function(def)
        return def.recv == owner
          and not (here and typed(def))
          and not (public and (def.private or sym.name:find('^#')))
      end)
  end

  --- Whether `a` is defined further up than `b`: of two symbols with one name only one is offered.
  local function above(a, b)
    local x, y = a.defs[1], b.defs[1]
    if not (x and y) then
      return y ~= nil and x == nil
    end
    return x.row < y.row or x.row == y.row and x.col < y.col
  end

  --- Defined symbols of one file; `rank(sym)` is the definition that is meant, `true` for the first or nil to leave
  --- it out, and the sort rank.
  --- Returns false when the cap on names from other files was hit.
  local taken = 0
  local values = sep == '.' and analysis.lang == 'rust' and VALUES.rust -- `x.` has no `Variant`, `CONST` or type
  local function offer(syms, rank, path, root)
    if not path then
      syms = vim.tbl_filter(function(sym)
        return sym.defs[1] and vim.startswith(sym.name, prefix)
      end, syms)
      table.sort(syms, above)
    end
    for _, sym in ipairs(syms) do
      local def, sort = nil, nil
      local apart = values
        and sym.defs[1]
        and (not values[sym.defs[1].kind or sym.kind] or sym.name:find('^%u'))
      if
        sym.defs[1]
        and not apart
        and not seen[sym.name]
        and vim.startswith(sym.name, prefix)
        and not langs.is_operator(sym.name)
      then
        def, sort = rank(sym)
      end
      if def then
        if path and taken == MAX_WORKSPACE then
          incomplete = true
          return false
        end
        taken = taken + (path and 1 or 0)
        add(
          sym.name,
          sym.defs[1].kind or sym.kind,
          sort,
          path and path:sub(#root + 2),
          def == true and sym.defs[1] or def
        )
      end
    end
    return true
  end

  --- The symbols of a file whose names start with the prefix.
  local function starting(idx, path)
    local out, all = {}, idx.files[path].names
    for i = 1, #all, 2 do
      if vim.startswith(all[i], prefix) then
        vim.list_extend(out, index.at(idx, path, all[i]))
      end
    end
    return out
  end

  --- Symbols of every other file of the language group whose name starts with the prefix.
  local function scan(idx, rank)
    incomplete = true -- the answer depends on the prefix
    for name in pairs(idx.names) do
      if not seen[name] and vim.startswith(name, prefix) then
        for path, syms in index.each(idx, name, true) do
          local same = path ~= file and langs.group(idx.files[path].lang) == group
          if same and not offer(syms, rank, path, idx.root) then
            return
          end
        end
      end
    end
  end

  --- Whether a member can be used by its bare name at the cursor.
  local function bare(def)
    local node = tree:named_descendant_for_range(def.row, def.col, def.row, def.end_col)
    while node do
      if
        (pack.scope and pack.scope(node, source) or (pack.member_scopes or {})[node:type()])
        == 'both'
      then
        local named = node
        while named and not named:field('name')[1] do
          named = named:parent()
        end
        local owner = named and vim.treesitter.get_node_text(named:field('name')[1], source)
        return owner ~= nil
          and owner:match('[^.:]*$') == def.recv
          and vim.treesitter.is_in_node_range(node, row, col)
      end
      node = node:parent()
    end
    return false
  end

  --- The classes, structs or tables whose code the cursor is in, innermost first. (A constructor names its class.)
  local function enclosing()
    local owners = {}
    for _, occ in ipairs(analysis.occs) do
      local kind = occ.range
        and occ.range[1] <= row
        and row <= occ.range[2]
        and (occ.def and (occ.kind or occ.sym.kind) or 'class')
      local owner = (kind == 'method' or kind == 'function') and occ.recv
        or (kind == 'class' or kind == 'type' or kind == 'enum') and occ.sym.name
      if owner and owner ~= owners[1] then
        table.insert(owners, 1, owner)
      end
    end
    return owners
  end

  --- Where a class of this file and all it is based on are; only the class itself without an index.
  ---@return tsl.Place[], boolean open see places.lineage
  local function places_of(idx, owner)
    if idx and idx.files[file] then
      return places.lineage(idx, file, owner, analysis.bases)
    end
    return { { file = file, name = owner } }, false
  end

  --- Offer the members of `owner`, a class of this file, and of all it is based on. `super`: only what `super`
  --- reaches, which is not the class itself (`own`) and nothing private.
  --- Returns whether what it is based on was found: not a name that only stands for a class (`export { a as b }`),
  --- and with `own` nothing outside of the project.
  local function lineage(idx, owner, sort, super)
    local places, open = places_of(idx, owner)
    local known = #places > 1 and not (super == 'own' and open)
    for i, place in ipairs(places) do
      local here = place.file == file
      known = known
        and (i == 1 or (here and analysis.bases or idx.files[place.file].bases)[place.name] ~= nil)
      offer(
        not (super == 'own' and i == 1) and (here and analysis.symbols or starting(idx, place.file))
          or {},
        function(sym)
          return owned(sym, place.name, here, super or place.name ~= owner), sort
        end,
        not here and place.file or nil,
        idx and idx.root
      )
    end
    return known
  end

  --- Offer the members at `places`; `written`: only fields, and none of these. Returns whether there are any, whatever
  --- is typed.
  ---@param places tsl.Place[]
  local function members_at(idx, places, written)
    local any, values = false, not written and VALUES[analysis.lang] or nil
    local around = not written and places[1] and enclosing()[1]
    --- Whether `def`, a member of `place` of this kind, can be named here.
    local function fits(def, kind, place, here)
      if written then
        return kind == 'field'
      elseif
        values and not values[kind] or place.enum and (kind == 'field' or kind == 'constant')
      then
        return false
      elseif here and typed(def) or def.private and not here and around ~= place.name then
        return false
      end
      return not place.range or place.range[1] <= def.row and def.row <= place.range[2]
    end
    for _, place in ipairs(places) do
      local here = place.file == file
      local hidden = group == 'go' and vim.fs.dirname(place.file) ~= vim.fs.dirname(file)
      any = any or place.enum or not here and (idx.owners[place.name] or {})[place.file] ~= nil
      -- (an embedded type is a field too: only the index holds all uses of a name)
      local indexed = idx and idx.files[place.file] and not (here and place.range)
      for _, syms in ipairs({
        here and analysis.symbols or {},
        indexed and starting(idx, place.file) or {},
      }) do
        for _, sym in ipairs(syms) do
          local function meant(def)
            return def.recv == place.name and fits(def, def.kind or sym.kind, place, here)
          end
          any = any or here and sym.vis == 'member' and vim.iter(sym.defs):any(meant)
          local open = vim.startswith(sym.name, prefix)
            and not (written or {})[sym.name]
            and not (hidden and not sym.name:find('^%u'))
          local def = open and sym.vis == 'member' and vim.iter(sym.defs):find(meant)
          local occ = def
            or open
              and (written or group == 'go')
              and vim.iter(sym.refs):find(function(ref)
                return ref.embed == place.name
              end)
          if occ then
            local kind = not written and def and (def.kind or sym.kind) or 'field'
            add(
              sym.name,
              kind,
              written and 0 or place.loose and 2 or 1,
              not here and place.file:sub(#idx.root + 2) or nil,
              (not here or syms == analysis.symbols) and occ or nil
            )
          end
        end
      end
    end
    return any
  end

  --- Offer the fields of `struct` that are not written yet. Returns whether nothing else can stand here.
  local function fields(idx)
    local written, keyed = {}, group == 'rust'
    for child in body:iter_children() do
      local r, c = child:start()
      local key = child:field('key')[1] or child:field('field')[1]
      if child:named() and not child:extra() and not (r == row and c == start) then
        if not key and group == 'go' and child:type() == 'literal_element' then
          return false -- `Conf{a, |}`: by position
        end
        written[vim.treesitter.get_node_text(key or child, source)] = true
        keyed = keyed or key ~= nil
      end
    end
    members_at(idx, places_of(idx, struct), written)
    return keyed and #items > 0
  end

  local function names(idx)
    if struct and fields(idx) then
      return
    end
    local ordered = pack.ordered ~= nil
    local visible = {}
    for _, sym in
      ipairs(vim.tbl_filter(function(sym)
        return sym.vis ~= 'member' and vim.startswith(sym.name, prefix)
      end, analysis.symbols))
    do
      local sc = sym.scope
      local inside = not sc
        or (sc[1] < row or sc[1] == row and sc[2] <= col)
          and (row < sc[3] or row == sc[3] and col <= sc[4])
      -- declare-before-use: a variable counts from its definition on
      local declared = not (
          ordered
          and (sym.kind == 'var' or sym.kind == 'constant')
          and sym.defs[1]
          and (sc or pack.ordered_root)
        )
        or vim.iter(sym.defs):any(function(def)
          return def.row < row or def.row == row and def.end_col < start
        end)
      if inside and declared and elsewhere(sym) then
        visible[#visible + 1] = sym
      end
    end
    -- innermost scope first: it shadows the same name further out
    local function depth(sym)
      return sym.scope and sym.scope[1] * 1e6 + sym.scope[2] or -1
    end
    table.sort(visible, function(a, b)
      if depth(a) ~= depth(b) then
        return depth(a) > depth(b)
      end
      return above(b, a)
    end)
    for _, sym in ipairs(visible) do
      add(sym.name, sym.kind, sym.vis == 'local' and 1 or 2, nil, elsewhere(sym))
    end
    -- where members are also reached by bare name (methods of a Java class), offer those of the
    -- scopes around the cursor
    offer(analysis.symbols, function(sym)
      return sym.vis == 'member' and elsewhere(sym) and vim.iter(sym.defs):find(bare), 2
    end)
    for _, owner in ipairs(BARE[analysis.lang] and enclosing() or {}) do
      lineage(idx, owner, 2)
    end
    if idx and prefix ~= '' then
      scan(idx, function(sym)
        return sym.vis == 'export', 3
      end)
    end
    for word in (not module and pack.keywords or group == 'ecma' and 'default' or ''):gmatch('%S+') do
      add(word, 'keyword', 4)
    end
  end

  --- Offer the members of `owner`. Those in other files count unless the buffer defines `owner`
  --- itself: two files may both have a table `M`.
  local function members_of(idx, owner)
    local found, defined = false, false
    for _, sym in ipairs(analysis.symbols) do
      found = found or owned(sym, owner, true)
      defined = defined or sym.name == owner and sym.vis ~= 'extern' and #sym.defs > 0
    end
    offer(analysis.symbols, function(sym)
      return owned(sym, owner, true), 1
    end)
    if idx and (pack.merge_exports or not defined) then
      for path in pairs(idx.owners[owner] or {}) do
        if path ~= file and langs.group(idx.files[path].lang) == group then
          found = true
          offer(starting(idx, path), function(sym)
            return owned(sym, owner, false, true), 1
          end, path, idx.root)
        end
      end
    end
    return found
  end

  --- Offer what `import` brings in: the members of the imported item, or the top-level names of
  --- the module. False when that is a value of unknown type.
  local function imported(idx, import)
    local item = import.item or not import.alias and import.name or nil
    local files, rest = index.resolve_path(idx, file, import.path)
    local last = import.path:match('[^./:]*$')
    -- `import store` is the module even when it holds a `store`
    local whole = not item
      or not import.item
        and (MODULES[analysis.lang] or not ITEMS[group] and last == item and #rest == 0)
    local function has(path, name)
      return vim.iter(index.at(idx, path, name) or {}):any(function(sym)
        return sym.vis ~= 'extern' and #sym.defs > 0
      end)
    end
    if
      not whole
      and not vim.iter(vim.tbl_keys(files)):any(function(path)
        return has(path, item)
      end)
    then
      local module, left = index.resolve_path(idx, file, import.path .. '/' .. item) -- `from package import module`
      if next(module) and #left == 0 then
        files, whole = module, true
      elseif not next(files) and pack.merge_exports then
        -- `using ns::Class`: the path is a namespace, found by its name
        -- ponytail: in every file of the project, not only the included ones
        files = {}
        for path in pairs(idx.names[last] or {}) do
          files[path] = path ~= file and has(path, last) and has(path, item) or nil
        end
      end
    end
    if not next(files) then
      return true -- an external library
    end
    local known = false
    for path in pairs(files) do
      local entry, syms = idx.files[path], index.syms(idx, path)
      if not whole then
        local function member(sym)
          return owned(sym, item, false, true), 1
        end
        known = vim.iter(syms):any(member) or known
        offer(syms, member, path, idx.root)
      elseif langs.group(entry.lang) == group then
        known = true
        local exports = entry.exports or {}
        local owners = vim.list_extend({ 'exports' }, vim.tbl_keys(exports))
        local unknown = entry.lang == 'lua' and #owners == 1
        offer(syms, function(sym)
          if sym.vis == 'member' then
            return unknown or vim
              .iter(owners)
              :map(function(owner)
                return owned(sym, owner) or nil
              end)
              :next(),
              1
          end
          local hidden = entry.lang == 'go' and not sym.name:find('^%u') or exports[sym.name]
          return pack.qualified and sym.vis == 'export' and not hidden, 1
        end, path, idx.root)
      end
    end
    return known or item ~= nil and members_of(idx, item) -- exported again from another file
  end

  local function members(idx)
    local owner = SELF[recv] and enclosing()[1]
    if TYPED[analysis.lang] and sep ~= '::' and not owner then
      local known = false
      local definition = require('nvim-treesitter-locals.definition') -- (here: start-up has no use for it)
      definition.type_definition(bufnr, { row, start }, function(places, open)
        known = members_at(idx, places) and not open
      end, typing, idx)
      if known then
        return
      end
    end
    if owner then
      members_of(idx, owner)
      lineage(idx, owner, 1)
      -- (`util.inherits(A, B)` gives a function that makes objects more than is seen here)
      local class = group == 'ecma'
        and idx
        and vim.iter(analysis.symbols):any(function(sym)
          return sym.name == owner
            and vim.iter(sym.defs):any(function(def)
              return (def.kind or sym.kind) == 'class'
            end)
        end)
      if class and not select(2, places_of(idx, owner)) then
        return
      end
    elseif not SELF[recv] and not values then -- (Rust: what is in front of a `.` is no module)
      -- what the pack makes of the receiver can say more than its text: the type of a variable
      local occ = analysis:at(row, start)
      local seen_as = occ and occ.recv
      local own = recv == 'super()' and enclosing()[1]
      local base = recv == 'super' and ITEMS[group] and seen_as
      if (own or base) and lineage(idx, own or base, 1, own and 'own' or 'base') then
        return
      end
      local unknown = false
      for _, name in ipairs(recv and { recv, seen_as } or { seen_as }) do
        for _, import in ipairs(analysis.imports) do
          if import.name == name then
            local known = not idx or imported(idx, import)
            members_of(nil, name)
            -- what `super` reaches there is not known: it may be what a method of this file overrides
            unknown = (own or base)
              and (not idx or not next((index.resolve_path(idx, file, import.path))))
            if known and not unknown then
              return
            end
          end
        end
        if not unknown and members_of(idx, name) then
          return
        end
      end
      if
        vim.iter(analysis.imports):any(function(import)
          return import.name == first
            and first ~= recv
            and (not idx or not next(index.resolve(idx, file, import.path)))
        end)
      then
        return -- `os.path.`: nothing of the project
      end
      -- a module by its name, unless the name is something else here
      local other = vim.iter(analysis.symbols):any(function(sym)
        return sym.name == recv and sym.vis ~= 'extern' and #sym.defs > 0
      end)
      if idx and recv and not other and next(index.resolve(idx, file, recv)) then
        imported(idx, { path = recv, name = recv, alias = true })
        return
      end
    end
    if sep == '::' and not owner then
      return -- a path names a type or module, and this one is not of the project
    end
    offer(analysis.symbols, function(sym)
      -- a field or method bound in its class body (C++) is a member as well
      local member = sym.vis == 'member'
        or sym.vis == 'local' and (sym.kind == 'field' or sym.kind == 'method')
      return member and elsewhere(sym), 2
    end)
    if idx and not SELF[recv] then
      scan(idx, function(sym)
        return sym.vis == 'member', 3
      end)
    end
  end

  --- The files of the module `path`, as written in `from`.
  local function files_of(idx, from, path)
    local files, rest = index.resolve_path(idx, from, path)
    if analysis.lang == 'python' and path:find('^%.') and not next(files) then -- a folder without an __init__.py
      local dots, name = path:match('^(%.+)(.*)$')
      local dir = vim.fs.dirname(from) .. '/' .. ('../'):rep(#dots - 1) .. name:gsub('%.', '/')
      files = vim.uv.fs_stat(dir) and { [vim.fs.normalize(dir) .. '/?.py'] = true } or files
    end
    return #rest == 0 and files or {}
  end

  --- The folder of the Python package `path` that the file `at` belongs to, if it is one, and whether it has an
  --- __init__.py: without one it stands for all files in it.
  local function folder_of(at, path)
    local init = vim.fs.basename(at):find('^__init__%.') ~= nil
    return analysis.lang == 'python'
      and (init or index.module_name(at) ~= path:match('[^.]*$'))
      and vim.fs.dirname(at) .. '/',
      init
  end

  --- Offer the modules and packages in a folder.
  local function modules(idx, folder)
    for other in pairs(idx.files) do
      local inside = other ~= file and vim.startswith(other, folder) and other:find('%.pyi?$')
      local name = inside and other:sub(#folder + 1):gsub('%.pyi?$', '/'):match('^([^/.]+)/')
      if name and name ~= '__init__' then
        add(name, 'namespace', 1, other:sub(#idx.root + 2))
      end
    end
  end

  --- Whether a script has a default export: `export default a`, `export { a as default }`.
  -- ponytail: read from the text, a comment or string may look the same
  local function has_default(at)
    local text = '\n' .. table.concat(locations.read_lines(at, nil, 0, 1e7), '\n')
    return text:find('\n%s*export%s+default%f[^%w_$]') ~= nil
      or vim.iter(text:gmatch('\n%s*export%s*(%b{})')):any(function(list)
        return list:find('%f[%w_$]default%s*[,}]') ~= nil
      end)
  end

  --- Offer what can be imported by name from the module `path`, as written in `from`. False when the project does
  --- not have that module.
  -- ponytail: `export { a as b }` offers `a` as well, and `import { a } from 'm'; export { a }` nothing: the index
  -- does not hold what such a list names.
  local function exports(idx, from, path, seen)
    local files = files_of(idx, from, path)
    for at in pairs(files) do
      local entry, folder, init = idx.files[at], folder_of(at, path)
      if not seen[at] and (init or not folder) then
        seen[at] = true
        local detail = at:sub(#idx.root + 2)
        local function exported(row) -- what stands behind the `export` at the start of a line
          return (locations.read_lines(at, nil, row, row)[1] or ''):match('^%s*export%s*([%w*]+)')
        end
        local syms = starting(idx, at)
        offer(syms, function(sym)
          if at == file and vim.iter(sym.defs):all(typed) then
            return nil
          elseif group ~= 'ecma' then
            return sym.vis == 'export' or init and sym.imports ~= nil, 1
          elseif sym.vis == 'member' then
            return owned(sym, 'exports'), 1
          elseif
            (entry.exports or {})[sym.name]
            and (exported(sym.defs[1].row) or 'default') == 'default'
          then
            return nil
          end
          return sym.vis == 'export' and (sym.module or sym.ns == 'module') and true, 1
        end, at, idx.root)
        for _, sym in ipairs(syms) do -- `export { a } from './m'`
          if
            sym.ns == 'module'
            and vim.iter(sym.imports or {}):any(function(i)
              return not entry.imports[i].as
            end)
          then
            add(sym.name, sym.kind, 1, detail, sym.defs[1] or sym.refs[1])
          end
        end
        if
          group == 'ecma'
          and from == file
          and vim.startswith('default', prefix)
          and has_default(at)
        then
          add('default', 'keyword', 4, detail)
        end
        for _, import in ipairs(entry.imports) do
          if not import.name and (group ~= 'ecma' or exported(import.path_pos[1]) == '*') then
            exports(idx, at, import.path, seen)
          end
        end
      end
      if folder and from == file and not seen[folder] then
        seen[folder] = true
        modules(idx, folder)
      end
    end
    return next(files) ~= nil
  end

  local function run(idx, stale)
    -- while the index is read, there is one of these for each key
    if dropped and dropped() then
      return
    end
    if pkg then
      local folders = {}
      for at in pairs(idx and files_of(idx, file, pkg) or {}) do
        folders[folder_of(at, pkg) or ''] = true
      end
      for folder in pairs(folders) do
        if folder ~= '' then
          modules(idx, folder)
        end
      end
    elseif module == '' then
      for _, sym in ipairs(analysis.symbols) do
        if
          sym.vis == 'extern'
          and not sym.defs[1]
          and vim.iter(sym.refs):any(function(ref)
            return not ref.imp
          end)
        then
          add(sym.name, sym.kind, 1)
        end
      end
      if export then
        add('default', 'keyword', 4)
      end
    elseif module then
      if not (idx and exports(idx, file, module, {})) then -- a package from outside: what the file uses of it
        incomplete = prefix == ''
        if prefix ~= '' then
          names(nil)
        end
      end
    elseif sep then
      members(idx)
    else
      names(idx)
    end
    incomplete = incomplete or stale == true
    table.sort(items, function(a, b)
      if a.sort ~= b.sort then
        return a.sort < b.sort
      end
      return a.label < b.label
    end)
    local files = {}
    for _, item in ipairs(items) do
      local path = item.at and item.detail and idx.root .. '/' .. item.detail
      if path then
        files[path] = idx.files[path]
      end
    end
    answer = {
      id = (answer and answer.id or 0) + 1,
      typing = typing,
      root = idx and idx.root,
      files = files,
    }
    cb(items, incomplete)
  end

  local root = module ~= ''
    and (sep or module or pkg or struct or prefix ~= '' or BARE[analysis.lang])
    and index.root(bufnr)
  if root then
    -- (a partial analysis defines the same for others as the full one before it)
    local typed = not partial.behind and bufnr or nil
    partial.behind = false
    index.update(root, run, nil, typed, true)
  else
    run(nil)
  end
end

--- Whether nothing but the word at the cursor, on one line, changed in a buffer since.
---@param typing tsl.Typing
---@return boolean
local function unchanged(typing)
  if not api.nvim_buf_is_loaded(typing.bufnr) then
    return false
  end
  local text = table.concat(api.nvim_buf_get_lines(typing.bufnr, 0, -1, false), '\n') .. '\n'
  local before, after = #typing.before, #typing.after
  return #text >= before + after
    and vim.startswith(text, typing.before)
    and vim.endswith(text, typing.after)
    and not text:sub(before + 1, #text - after):find('\n', 1, true)
end

--- What hover shows for an item of the last answer.
---@param item lsp.CompletionItem
---@param cb fun(doc: lsp.MarkupContent?) nil when there is no definition, or it may have moved since
local function document(item, cb)
  local id, row, col = unpack(item.data or {})
  local from = answer
  if not from or id ~= from.id or not unchanged(from.typing) then
    return cb(nil)
  end
  local typing, file = from.typing, item.detail and from.root .. '/' .. item.detail
  local known = setmetatable({ typed = true }, { __index = typing.analysis })
  require('nvim-treesitter-locals.symbols').hover(
    typing.bufnr,
    { row, col, name = item.label, file = file, entry = from.files[file] },
    function(hover)
      cb(hover and unchanged(typing) and ui.markdown(hover) or nil)
    end,
    known
  )
end

-- capture kind -> LSP CompletionItemKind
local KINDS = {
  method = 2,
  ['function'] = 3,
  field = 5,
  var = 6,
  parameter = 6,
  class = 7,
  type = 7,
  interface = 8,
  import = 9,
  namespace = 9,
  enum = 13,
  keyword = 14,
  constant = 21,
  macro = 21,
  typeparam = 25,
}

M.lsp = {
  capabilities = {
    completionProvider = { triggerCharacters = { '.', ':', '>', '/' }, resolveProvider = true },
  },
  handlers = {
    ['textDocument/completion'] = function(bufnr, params, reply, dropped)
      local pos = { params.position.line, params.position.character }
      -- a trigger character that is not a member access (`a > b`, `x: int`) completes nothing
      local triggered = params.context and params.context.triggerKind == 2
      local parser = triggered and locals.parser(bufnr)
      local lang = parser and parser:lang()
      if
        triggered
        and not (
          lang
          and (
            select(2, context(bufnr, pos, lang))
            or folder_at(bufnr, pos, lang)
            or package(bufnr, pos, '', lang)
          )
        )
      then
        return reply(nil)
      end
      M.complete(bufnr, pos, function(items, incomplete)
        reply({
          isIncomplete = incomplete,
          items = vim.tbl_map(function(item)
            local data = item.at and { answer.id, item.at[1], item.at[2] }
            return {
              label = item.label,
              kind = KINDS[item.kind] or 6,
              detail = item.detail,
              sortText = item.sort .. item.label,
              data = data,
            }
          end, items),
        })
      end, dropped)
    end,
    ['completionItem/resolve'] = function(_, item, reply)
      document(item, function(doc)
        reply(vim.tbl_extend('force', item, { documentation = doc }))
      end)
    end,
  },
}

return M
