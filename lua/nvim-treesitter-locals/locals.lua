-- Symbol table for one syntax tree, built from the `locals` query plus the language pack.
--
-- Every identifier the query knows becomes an occurrence of exactly one symbol. A symbol is
--   local   bound inside a function/block
--   file    top-level, invisible to other files
--   export  top-level, visible to other files
--   extern  not defined in this file (free name or import)
--   member  field/method/property, matched by name
-- The result holds plain positions, never nodes, so it stays valid and can be cached and stored.

local ts = vim.treesitter
local langs = require('nvim-treesitter-locals.lang')

local M = {}

---@class tsl.Occ
---@field row integer 0-based
---@field col integer 0-based byte column
---@field end_col integer
---@field sym tsl.Symbol
---@field def? true
---@field decl? true declaration only (prototype, extern)
---@field kind? string definitions: its kind, when it differs from the symbol's; see also tsl.RefRule
---@field recv? string members: the name it is reached through (`mod` in `mod.name`) or, for a
---  definition in a class-like scope, the name of that scope
---@field own? string members: the owner told apart from others called `recv`: `t@120` for a local
---  bound at byte 120, `.b` for the last name of a chain `a.b`, `a.b` when any file gets there from a global `a`
---@field at? 'own'|'name'|'val'|'imp'|'free'|'lit' members reached through something: what `recv` is. The owner itself
---  (`self`, a name bound in the class body), a type or top-level name of this file, a value of
---  unknown type, bound by an import (`via`), bound by nothing in this file, a literal
---@field via? integer[] members: imports that bind the first name of the receiver
---@field dot? true reached with a `.` in a language that has `::` for namespaces
---@field deep? true `recv` is not the first name of its chain (`b` in `a.b.name`)
---@field imp? integer the import whose statement this occurrence stands in
---@field self? string bare names nothing in the file binds: owners whose members may be meant here,
---  innermost first, separated by spaces
---@field lex? true a member used by its bare name
---@field short? 'var'|'key' `{ x }`, both a variable and a key: which of the two this is
---@field private? true a member no other file can reach
---@field loose? true see tsl.DefRule and tsl.RefRule
---@field virtual? boolean see tsl.DefRule
---@field sets? boolean see tsl.DefRule
---@field range? integer[] {start_row, end_row} of the whole declaration, leading comments included
---@field cols? integer[] {start_col, end_col} of the same; not in the index
---@field embed? string see tsl.RefRule
---@field top? true C++: `::name`
---@field given? table<string, true> a name in a format string: the names of arguments, which it cannot be renamed to
---@field ns? string the namespace asked for, of a name found without it: `mod` for the `a` of `a::b`,
---  which is no function though `use x::a` may bring in one as well

---@class tsl.Symbol
---@field name string
---@field kind string
---@field vis 'local'|'file'|'export'|'extern'|'member'
---@field ns? string see tsl.DefRule
---@field module? true other files reach it through an import only
---@field imports? integer[] the imports that bind it
---@field scope? integer[] symbols of a function or block, imports too: {start_row, start_col, end_row,
---  end_col} they are visible in
---@field defs tsl.Occ[]
---@field refs tsl.Occ[]
---@field keys? tsl.Occ[] members: shorthand uses, where the position belongs to the variable (`{ x }`)

---@class tsl.Import
---@field path string module as written, without quotes (`a.b`, `./a/b.js`)
---@field name? string name the module, or something from it, is bound to in this file
---@field item? string what `name` is called in the module, when it was renamed on import
---@field alias? true `name` was chosen in this file, the module does not define it
---@field star? true `name` stands for the module as a whole, never for its default export
---@field tail? true `path` ends in the imported name (`a.b.C`), so the file it leads to may be that thing
---@field as? string name it is exported under again
---@field pos? integer[] {row, col, end_col} of `name`
---@field path_pos? integer[] {row, col, end_col} of `path`
---@field angled? true C: `path` is in angle brackets

---@class tsl.Bases as written, without type arguments, with `.` for `::`: `Base`, `ns.Base`, `.Base` of a call
---@field [integer] string
---@field at? integer[] {row, col, end_col} of the owner's name; not of a type parameter (`impl<T> A for T`)
---@field impls? { trait: string, scope: integer[] }[] Rust: where the `impl` of each trait is, see
---  tsl.Symbol.scope. Set when there is any `impl`, which may be far from the type
---@field several? true the file has more than one declaration of that name

---@class tsl.Top what names mean at the top level, for the analysis of a part of the file (see partial.lua)
---@field syms table<string, tsl.Symbol[]> by name, with the namespace in front
---@field members table<string, tsl.Symbol>
---@field externs table<string, tsl.Symbol>
---@field owned? table<string, tsl.Occ> members of the file itself that are seen by their bare name
---@field recv? string owner of those
---@field this? table<string, true> names for the file itself, see tsl.DefRule.this
---@field facts? table what the language pack found out about the whole file
---@field by_name? table<string, integer[]> the imports of names no occurrence stands for

---@class tsl.Space {start row, start column, end row, end column, name, whether it is a class}. The name of a
---  namespace is as written, `a::b`, with a `=` in front of what is inline, '' without one
---@field [integer] integer|string|true

---@class tsl.Analysis
---@field lang string
---@field imports tsl.Import[]
---@field exports? table<string, true> owners whose members are what the file exports (`M` in `return M`)
---@field bases table<string, tsl.Bases> owner -> the base classes its declaration names
---@field spaces? tsl.Space[] the bodies of the namespaces and named classes of C++, sorted by position
---@field symbols tsl.Symbol[]
---@field occs tsl.Occ[] sorted by position
---@field single? tsl.Index see index.single
---@field top? tsl.Top nil for a part of a file
---@field part? true only a part of the file was analyzed again, see partial.lua
---@field typed? true not quite that of the buffer, see partial.lua: the index does not have it
local Analysis = {}
Analysis.__index = Analysis

--- The occurrence covering a position.
---@param row integer
---@param col integer
---@return tsl.Occ?
function Analysis:at(row, col)
  local occs, lo, hi = self.occs, 1, #self.occs
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local o = occs[mid]
    if o.row < row or (o.row == row and o.col <= col) then
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  local o = occs[hi]
  if o and o.row == row and col < o.end_col then
    return o
  end
end

-- When several patterns capture one node, the more specific kind wins.
local RANK = { var = 1, parameter = 2, method = 4, field = 4 }
-- Kinds bound in the scope they are written in. The name of any other kind may sit inside the scope it
-- names (`function f() ... end`) and is then lifted out of it.
local STAYS = { var = true, parameter = true, field = true, import = true }
local MEMBER_NODES = { field_identifier = true, property_identifier = true }
-- First word of scope node types that own their members (`struct_specifier`, `class_declaration`).
local OWNERS = {
  class = true,
  struct = true,
  union = true,
  enum = true,
  interface = true,
  trait = true,
  impl = true,
}
-- Nodes in the head of a declaration that hold no base class; the bodies are those of class expressions.
local NO_BASE = {
  'comment',
  'annotation',
  'decorator',
  'type_arg',
  'type_param',
  'template_arg',
  '^formal_param',
  '^permits$',
  '_body$',
  '^keyword_argument$',
  '^virtual_specifier$',
  '^removed_trait_bound$',
  '^lifetime$',
  '^string',
  '^object$',
  '^where_clause$',
}
-- Node types a declaration never grows beyond when looking for its full extent.
local CONTAINER =
  '^[%a_]*block$|^[%a_]*body$|^[%a_]*_list$|^chunk$|^program$|^module$|^source_file$|^translation_unit$|^compound_statement$|^preproc_if|^preproc_el|^object$|^object_type$|^table_constructor$'
local containers = vim.split(CONTAINER, '|', { plain = true })

local known = {} ---@type table<string, boolean>

local function is_container(node_type)
  if known[node_type] == nil then
    known[node_type] = vim.iter(containers):any(function(pat)
      return node_type:find(pat) ~= nil
    end)
  end
  return known[node_type]
end

-- Nodes in front of a declaration that belong to it (Rust; TypeScript has those of a method there).
local ATTRIBUTES = { attribute_item = true, decorator = true }

local lists = {} ---@type table<string, { nodes: TSNode[], at: table<string, integer> }> of the tree that is being analyzed

--- The nodes in `parent`, and the number of each by id. From one to the one before it, `prev_sibling()` would go
--- through all of them again: slow where there are thousands of comments.
local function children(parent)
  local list = lists[parent:id()]
  if not list then
    list = { nodes = {}, at = {} }
    for child in parent:iter_children() do
      list.nodes[#list.nodes + 1] = child
      list.at[child:id()] = #list.nodes
    end
    lists[parent:id()] = list
  end
  return list
end

--- Rows of the whole declaration around a definition, pulling in comments and attributes directly above.
---@param node TSNode
---@param exact? boolean `node` is the declaration already
---@return integer[]
---@return { [1]: integer, [2]: integer, error: boolean } cols {start_col, end_col}; `error`: all of an error, not only it
local function decl_range(node, exact)
  -- down from the root: every `parent()` would start there again
  local at, decl, parent = not exact and node:tree():root() or nil, node, nil
  while at and not at:equal(node) do
    local below = at:child_with_descendant(node)
    if decl == node or is_container(at:type()) then
      decl, parent = below or node, at
    end
    at = below
  end
  node = decl
  local sr, sc, er, ec = node:range()
  er = ec == 0 and er > sr and er - 1 or er -- a `#define` ends with its line break
  local prev, list, n = node:prev_sibling(), nil, nil
  while
    prev
    and (ATTRIBUTES[prev:type()] or prev:type():find('comment'))
    and select(3, prev:range()) >= sr - 1
  do
    list = list or children(parent or node:parent())
    n = (n or list.at[prev:id()]) - 1
    local before, start, start_col = list.nodes[n], prev:range()
    local row, col = (before or prev):end_()
    if before and row == start and col > 0 and not ATTRIBUTES[before:type()] then
      break -- behind other code: `a = 1, -- about a`
    end
    sr, sc, prev = start, start_col, before
  end
  return { sr, er }, { sc, ec, error = node:type() == 'ERROR' }
end

--- Whether `item` is (inside) the `name`/`declarator` child of the node of the scope it sits in.
local function names_scope(scope, item)
  -- looked up once: an enum can hold thousands of definitions
  scope.heads = scope.heads
    or vim.list_extend(
      vim.list_extend({}, scope.node:field('name')),
      scope.node:field('declarator')
    )
  for _, head in ipairs(scope.heads) do
    if select(3, head:start()) <= item.s and item.e <= select(3, head:end_()) then
      return true
    end
  end
  return false
end

-- Receivers that mean "the object this code belongs to".
M.SELF = { self = true, this = true, Self = true, cls = true }
local SELF = M.SELF
-- First names of a module path (`super::x`): never the object `self`.
local MODULE = { crate = true, super = true, self = true }
local NAME = '^[%a_$#\128-\255][%w_$\128-\255]*$'
local TYPES = { class = true, type = true, interface = true, enum = true, namespace = true }

local grammars = {} ---@type table<string, string>

--- Whether the grammar of a language has a symbol like `word`: `shorthand_` (asked first, because
--- `parent()` is not free), `"::"`.
local function grammar_has(lang, word)
  grammars[lang] = grammars[lang] or vim.inspect(ts.language.inspect(lang).symbols)
  return grammars[lang]:find(word, 1, true) ~= nil
end

--- Whether a node is variable and key at once: `{ x }` in JavaScript, `S { x }` in Rust.
local function is_shorthand(node)
  local parent = langs.parent(node)
  return (node:type():find('^shorthand_') or parent and parent:type():find('^shorthand_')) ~= nil
end

--- Whether a node type is a path of names (`a.b`, `a::b`), told by the usual grammar names.
local function is_path(ntype)
  for _, word in ipairs({
    'dot_index',
    '^attribute$',
    'member',
    '^field_',
    'selector',
    'scoped',
    'qualified',
    'nested',
  }) do
    if ntype:find(word) then
      return true
    end
  end
  return false
end

--- The node before `node` in the same parent, but for comments: they may stand between the lines of a chain.
---@param node TSNode?
---@return TSNode?
local function before(node)
  repeat
    node = node:prev_sibling()
  until not node or not node:type():find('comment', 1, true)
  return node
end

--- The expression left of the `.` before a member name; its first name; its last name, when it is
--- nothing but names. A literal gives 'literal' for its first name.
---@param node TSNode
---@param source integer|string
---@return TSNode? left, string? first, string? last, string? sep
local function receiver(node, source)
  local sep = before(node)
  local stype = sep and sep:type()
  local left = sep and (stype == 'optional_chain' or stype:find('^[.:>?-]+$')) and before(sep)
  if node:type() == 'string_fragment' then -- `left['name']` (JavaScript)
    left, stype = node:parent():parent():field('object')[1], '.'
  end
  if not left then
    return nil, nil, nil, stype
  end
  if left:type() == 'field_access' and left:child(left:child_count() - 1):type() == 'this' then
    left = left:child(0) --[[@as TSNode]] -- Java `Outer.this.name`
  end
  while left:type():find('_type$') do -- Zig reads `*const a.T` as `(*const a).T`
    local inner = left:child(left:child_count() - 1)
    if
      not inner
      or not inner:named()
      or not inner:prev_sibling()
      or inner:prev_sibling():named()
    then
      break
    end
    left = inner
  end
  local function name(n)
    local text = n:named() and ts.get_node_text(n, source):gsub('^%$crate$', 'crate') -- (in a macro of Rust)
    return text and text:find(NAME) and text or nil
  end
  if left:child_count() == 0 then -- by far the most common
    local first = name(left)
    return left,
      first
        or left:type():find('string') and 'literal'
        or left:type():find('number') and 'literal'
        or nil,
      first,
      stype
  end
  local text = left
  while text and text:type():find('^parenthesized') do -- Lua: `('%d'):format(x)`
    text = text:named_child(0)
  end
  while text and text:child_count() > 0 and not text:type():find('string') do
    text = text:child(0)
  end
  if text and text:type():find('string') then
    return left, 'literal', nil, stype
  end
  local leaf, last = left, left ---@type TSNode, TSNode?
  while leaf:child_count() > 0 do
    leaf = leaf:child(0) --[[@as TSNode]]
  end
  while last and last:child_count() > 0 do
    local path = is_path(last:type())
      or last:type() == node:parent():type() and not last:type():find('^bracket')
    last = path and last:named_child(last:named_child_count() - 1) or nil
  end
  return left, name(leaf), last and name(last), stype
end

--- Sort by position, what is outside first.
---@param spaces tsl.Space[]
---@return tsl.Space[]
function M.sort(spaces)
  table.sort(spaces, function(a, b)
    if a[1] ~= b[1] then
      return a[1] < b[1]
    end
    return a[2] < b[2]
  end)
  return spaces
end

--- The path `a::b` in front of a name in Rust, `left` being its end: in a macro call the parser makes no paths.
--- nil when it is only one name, or starts with a type or something else than a name.
---@param left TSNode
---@param source integer|string
---@return string?
local function written_path(left, source)
  local path, at =
    ts.get_node_text(left, source),
    left:parent():type() == 'token_tree' and left:prev_sibling() or nil
  while at and at:type() == '::' do
    local name = at:prev_sibling()
    path = (name and ts.get_node_text(name, source) or '') .. '::' .. path
    at = name and name:prev_sibling()
  end
  path = path:gsub('%s', ''):gsub('^%$crate%f[^%w_]', 'crate')
  return path:find('^[%l_][%w_]*::[%w_:]+$') and path or nil
end

--- Add the names in `node`, a part of the head of a class, to `out`: `a.b` for the path `a::b`, and `.b`
--- for one of something computed (`f().b`), which nothing follows.
---@param node TSNode
---@param source integer|string
---@param out string[]
local function base_names(node, source, out)
  local ntype, count = node:type(), node:named_child_count()
  for _, pat in ipairs(NO_BASE) do
    if ntype:find(pat) then
      return
    end
  end
  local names = count == 0 and { ts.get_node_text(node, source):match(NAME) } or {}
  for i = 0, ntype:find('^subscript') and 0 or count - 1 do -- (`Base[T]`)
    base_names(node:named_child(i) --[[@as TSNode]], source, names)
  end
  if is_path(ntype) and count > 0 and names[1] then
    local left = node:named_child(0):type()
    local computed = not is_path(left)
      and (left:find('expression$') or left == 'call' or left == 'subscript')
    if computed or #names > count then
      names[#names] = '.' .. names[#names]
    else
      names = { table.concat(names, '.') }
    end
  end
  vim.list_extend(out, names)
end

--- A path written at `node` as it would be at the top of the file (Rust): without the `super` that only
--- leaves an inline module.
---@param node TSNode
---@param path string
---@return string
local function from_top(node, path)
  local up = node:parent()
  while up do
    if up:type() == 'mod_item' then
      path = path:gsub('^self%.super%.', 'super.'):gsub('^super%.', 'self.')
    end
    up = up:parent()
  end
  return (path:gsub('^self%.', ''))
end

--- The tree to analyze for the one the parser made of a text.
---@param root TSNode
---@param source integer|string buffer or text the tree was parsed from
---@param lang string
---@return TSNode
function M.tree(root, source, lang)
  local tree = langs.get(lang).tree
  if tree and type(source) == 'number' then
    source = table.concat(vim.api.nvim_buf_get_lines(source, 0, -1, false), '\n') .. '\n'
  end
  return tree and tree(root, source --[[@as string]], lang) or root
end

---@param text string
---@param lang string
---@return TSNode
function M.parse(text, lang)
  return M.tree(ts.get_string_parser(text, lang):parse()[1]:root(), text, lang)
end

--- Build the symbol table of a tree.
---@param root TSNode
---@param source integer|string buffer or text the tree was parsed from
---@param lang string
---@param part? tsl.Part analyze only these rows, which hold whole children of `root`
---@return tsl.Analysis? nil when the language has no locals query, or when all of the file is needed after all
function M.analyze(root, source, lang, part)
  local stock = langs.locals(lang)
  if not stock then
    return nil
  end
  lists = {}
  local pack, shorthand, colons =
    langs.get(lang), grammar_has(lang, 'shorthand_'), grammar_has(lang, '"::"')

  local first, stop = part and part.first, part and part.last + 1
  local function outside(node)
    local row = part and node:start()
    return part and (row < first or row >= stop)
  end
  if pack.facts and part then
    pack.facts(root, part.top.facts)
  end

  -- 1. Collect captures. Keyed by node id: one node is often captured by several patterns.
  local scope_nodes, defs, refs, phrases = {}, {}, {}, {}
  local function collect(query, boost)
    for _, match, metadata in query:iter_matches(root, source, first, stop) do
      local where
      for k, v in pairs(metadata) do
        if type(k) == 'string' and k:find('^definition%..*%.scope$') then
          where = v
        end
      end
      for id, nodes in pairs(match) do
        local cap = query.captures[id]
        for _, node in ipairs(nodes) do
          local nid = node:id()
          if outside(node) then -- also matched when only a part of the pattern is in these rows
          elseif cap == 'local.scope' then
            scope_nodes[nid] = node
          elseif cap == 'local.reference' then
            refs[nid] = node
          elseif cap == 'local.references' then
            phrases[nid] = node
          elseif
            vim.startswith(cap, 'local.definition') and cap ~= 'local.definition.associated'
          then
            local kind = cap:match('^local%.definition%.([^.]+)') or 'var'
            local rank = (RANK[kind] or 3) + boost
            local d = defs[nid]
            if not d then
              defs[nid] = { node = node, kind = kind, rank = rank, where = where }
            else
              d.where = d.where or where
              if rank > d.rank then
                d.kind, d.rank = kind, rank
              end
            end
          end
        end
      end
    end
  end
  collect(stock, 0)
  local extra = langs.query(lang)
  if extra then
    collect(extra, 10)
  end

  -- 2. Scope tree. The root scope always exists and spans everything.
  local root_scope = { node = root, s = -1, e = math.huge, syms = {} }
  local scopes, scope_by_id = {}, { [root:id()] = root_scope }
  local spaces = {} ---@type tsl.Space[]
  for nid, node in pairs(scope_nodes) do
    local verdict, called
    if pack.space then
      local name, body, class = pack.space(node, source)
      if name then
        local space = { body:range() }
        space[5], space[6] = name, class
        spaces[#spaces + 1] = space
      end
    end
    if pack.scope then
      verdict, called = pack.scope(node, source)
    end
    local member = verdict or (pack.member_scopes or {})[node:type()]
    if nid ~= root:id() and verdict ~= false then
      local _, _, s, _, _, e = node:range(true)
      local scope = { node = node, s = s, e = e, syms = {}, member = member, called = called }
      scopes[#scopes + 1], scope_by_id[nid] = scope, scope
    end
  end
  table.sort(scopes, function(a, b)
    if a.s ~= b.s then
      return a.s < b.s
    end
    return a.e > b.e
  end)

  --- The function or block in which the parser could not read some code and missed the end, so that the
  --- function `sc` in `scope` ends it: the outermost that is indented no less.
  local function ended(scope, sc)
    if scope.node:type() == 'template_declaration' then
      return nil -- that of the function itself
    end
    local col, out = select(2, sc.node:start()), nil
    while scope ~= root_scope and not scope.member and scope.node:has_error() do
      local stype = scope.node:type()
      local whole = stype == 'function_definition' or stype == 'template_declaration'
      local head = (whole and scope.node or scope.node:parent()):field('declarator')[1]
      if head and head:type() == 'identifier' then
        break -- the body of no function: `MACRO namespace app {`
      end
      if col == 0 or whole and col <= select(2, scope.node:start()) then
        out = scope
      end
      scope = scope.parent
    end
    return out and pack.defines(sc.node, pack, source) and out or nil
  end
  --- The first of the declarations right above `node`: they stand behind the missed end, which is a `}`.
  local function first_below(node)
    local col, first, prev = select(2, node:start()), node, node
    while prev do
      node, prev = prev, prev:prev_sibling()
      local ntype = prev and prev:type() or ''
      if ntype:find('declaration$') or ntype == 'type_definition' or ntype:find('_specifier$') then
        if select(2, prev:start()) > col then
          break
        end
        first = prev
      elseif ntype ~= 'comment' and ntype ~= ';' and not ntype:find('^preproc') then
        local branch = node:parent() -- of an `#if`, behind its condition
        if
          not branch:type():find('^preproc')
          or prev and prev:named() and prev:prev_sibling():prev_sibling()
        then
          break
        end
        prev = branch
      end
    end
    return first
  end
  local broken = pack.defines and root:has_error()
  for id in pairs(pack.ends or {}) do
    pack.ends[id] = nil
  end

  -- 3. Give every definition/reference its innermost scope with one sweep in source order.
  local items = {}
  local function add_item(node, d)
    local row, col, s, erow, ecol, e = node:range(true)
    if row == erow and e > s then
      items[#items + 1] = {
        node = node,
        d = d,
        row = row,
        col = col,
        end_col = ecol,
        s = s,
        e = e,
        name = ts.get_node_text(node, source),
      }
    end
  end
  for nid, d in pairs(defs) do
    d.also_ref = refs[nid] ~= nil
    add_item(d.node, d)
  end
  for nid, node in pairs(refs) do
    if not defs[nid] then
      add_item(node)
    end
  end
  for _, node in pairs(phrases) do
    local row, col, s = node:range(true)
    local whole = ts.get_node_text(node, source)
    -- strings in it are no names; behind a dot stands a member of something unknown
    local text, given
    if pack.words then
      text, given = pack.words(node, whole, source)
    end
    text = text or whole:gsub('(["\']).-%1', function(str)
      return (' '):rep(#str)
    end)
    local line, newline = 1, whole:find('\n', 1, true)
    for at, name in text:gmatch('%f[%w_.\128-\255]()([%a_\128-\255][%w_\128-\255]*)') do
      while newline and newline < at do
        row, col, line = row + 1, 0, newline + 1
        newline = whole:find('\n', line, true)
      end
      if not langs.is_keyword(pack, name) then
        local from, start = s + at - 1, col + at - line
        items[#items + 1] = {
          node = node,
          row = row,
          col = start,
          end_col = start + #name,
          s = from,
          e = from + #name,
          name = name,
          given = given,
        }
      end
    end
  end
  table.sort(items, function(a, b)
    return a.s < b.s
  end)
  do
    local top, next_scope = root_scope, 1
    for i, item in ipairs(items) do
      while scopes[next_scope] and scopes[next_scope].s <= item.s do
        local sc = scopes[next_scope]
        while top.e < sc.e do
          top = top.parent
        end
        local out = broken and ended(top, sc)
        if out then
          local row, col, at = first_below(sc.node):start()
          while top ~= out.parent do
            top.stop = { row, col }
            pack.ends[top.node:id()] = { at = at, node = out.node }
            top = top.parent
          end
          for k = next_scope - 1, 1, -1 do
            if scopes[k].s < at then
              break
            end
            scopes[k].parent = scopes[k].parent.s < at and top or scopes[k].parent
          end
          for k = i - 1, 1, -1 do
            if items[k].s < at then
              break
            end
            items[k].scope = items[k].scope.s < at and top or items[k].scope
          end
        end
        sc.parent, top, next_scope = top, sc, next_scope + 1
      end
      while top.e < item.e do
        top = top.parent
      end
      item.scope = top
    end
  end

  -- languages where members are reached by bare name (Java, C++): a free name may be an inherited one
  local implicit = vim.tbl_contains(vim.tbl_values(pack.member_scopes or {}), 'both')
  local symbols, occs, members, externs, shorts = {}, {}, {}, {}, {}
  if part then -- what the rest of the file defines, once it is asked for
    root_scope.syms, root_scope.recv, root_scope.owned =
      part.syms(symbols), part.top.recv, setmetatable({}, { __index = part.top.owned })
    root_scope.this = part.top.this
    members, externs = part.members(symbols), part.externs(symbols)
  end
  local this_names = vim.tbl_extend('force', {}, root_scope.this or {}) ---@type table<string, true> see tsl.DefRule.this
  local bound = {} ---@type table<integer, tsl.Symbol> what the names seen so far mean, by position

  local owner_id ---@type fun(name: string, scope: table, pos: integer): string?

  --- `{ x }` in JavaScript defines the member `x` like `{ x: x }`: what is known about it.
  local function key_of_literal(item, rule)
    local row, col = item.node:parent():start()
    local recv = rule and rule.key or '@' .. row .. ':' .. col -- a literal without a name
    return {
      def = true,
      range = decl_range(item.node),
      recv = recv,
      own = owner_id(recv, item.scope, item.s),
      sets = rule and rule.sets,
    }
  end

  local function new_symbol(name, kind, vis, ns)
    local sym = { name = name, kind = kind, vis = vis, ns = ns, defs = {}, refs = {} }
    symbols[#symbols + 1] = sym
    return sym
  end

  ---@param rule? tsl.RefRule
  local function add_occ(sym, item, def, reach, rule)
    local occ = reach or {}
    occ.row, occ.col, occ.end_col, occ.sym, occ.given =
      item.row, item.col, item.end_col, sym, item.given
    if def then
      occ.def, occ.decl, occ.range, occ.private =
        true, def.decl or nil, def.range, def.private or nil
      occ.virtual, occ.sets, occ.cols = def.virtual, def.sets, def.cols
      -- same-named members can be different things (`M.get` a function, `{ get = 1 }` a field)
      occ.kind = def.kind ~= sym.kind and def.kind or nil
      sym.defs[#sym.defs + 1] = occ
    else
      sym.refs[#sym.refs + 1] = occ
    end
    occs[#occs + 1] = occ
    bound[item.s] = sym
    if
      shorthand
      and not item.exported
      and sym.vis ~= 'member'
      and (rule and rule.short or is_shorthand(item.node))
    then
      shorts[#shorts + 1] = {
        occ,
        item.node:type() == 'shorthand_property_identifier' and key_of_literal(item, rule) or nil,
        item,
        (rule or item.rule or {}).key,
      }
    end
    return occ
  end

  local function member_symbol(name, kind, ns)
    local key = ns and (ns .. ':' .. name) or name
    local sym = members[key]
    if not sym then
      sym = new_symbol(name, kind or 'field', 'member', ns)
      members[key] = sym
    end
    return sym
  end

  --- The symbol of `list` (same name, same scope) visible at byte `pos`.
  local function visible(list, pos)
    local best
    for _, sym in ipairs(list or {}) do
      if not sym.from then
        best = best or sym
      elseif sym.from <= pos and (not best or not best.from or sym.from > best.from) then
        best = sym
      end
    end
    return best
  end

  --- Innermost visible symbol for a name used at byte `pos` inside `scope`, and the scope it is in.
  --- `types`: only a type; `path`: something that can stand before `::`, never a variable or function
  --- (in Rust a 'parameter' is that of a type).
  local function lookup(scope, key, pos, types, path)
    local s = scope
    while s do
      local sym = visible(s.syms[key], pos)
      if
        sym
        and (
          types and not TYPES[sym.kind]
          or path
            and (sym.kind == 'var' or sym.kind == 'parameter' and lang ~= 'rust' or sym.kind == 'function' or sym.kind == 'namespace' and sym.ns ~= 'mod')
        )
      then
        sym = nil
      end
      -- members of a 'member' scope (a Python class body) are not visible in nested scopes, those of an `impl` nowhere
      if
        sym
        and not (s.member == 'member' and (s ~= scope or lang == 'rust') and sym.vis == 'member')
      then
        return sym, s
      end
      s = s.parent
    end
  end

  --- `name` as an owner of members used at `pos`: with its position when it is a local, because
  --- another function may have a table or class of that name.
  function owner_id(name, scope, pos)
    local s = scope
    while s do
      local sym
      for _, candidate in ipairs(s.syms[name] or {}) do -- `local t = { x = 1 }`: `t` is not visible yet
        if candidate.from and candidate.s0 <= pos and pos < candidate.from then
          sym = candidate
        end
      end
      sym = sym or visible(s.syms[name], pos)
      if sym then
        return sym.vis == 'local' and (name .. '@' .. sym.s0) or nil
      end
      s = s.parent
    end
  end

  --- Name of the class-like thing whose body `scope` is.
  local function owner_name(scope)
    if scope.recv == nil then
      local owner = scope.called or scope.node:field('name')[1] or scope.node:field('type')[1] -- `impl Type`
      -- (`namespace a::b {`)
      local name = owner and owner:type() == 'nested_namespace_specifier' and '[%w_]+$'
        or '^[%w_$]+'
      scope.recv = owner and ts.get_node_text(owner, source):match(name) or false
    end
    return scope.recv or nil
  end

  local function is_owner(scope)
    return scope ~= root_scope
      and (scope.member or OWNERS[scope.node:type():gsub('^abstract_', ''):match('^%a+')])
  end

  --- Owner of the object the code in `scope` belongs to.
  local function enclosing_owner(scope)
    while scope do
      if scope.recv or is_owner(scope) then
        return owner_name(scope)
      end
      scope = scope.parent
    end
  end

  --- Owners whose members a bare name in `scope` may be, innermost first (see tsl.Occ.self).
  local function implicit_owners(scope)
    if scope.implicit == nil then
      local outer = scope.parent and implicit_owners(scope.parent)
      if scope.member == 'both' and not scope.recv then -- a namespace body with out-of-line definitions only
        local name = scope.called
          or scope.node:field('name')[1]
          or scope.node:parent():field('name')[1]
        scope.recv = name and ts.get_node_text(name, source):match('[%w_$]+$')
      end
      local own = (scope.member == 'both' or scope.outside or scope == root_scope) and scope.recv
      scope.implicit = own and (outer and own .. ' ' .. outer or own) or outer
    end
    return scope.implicit
  end

  --- The class-like thing or file that `left.name` is certainly a name of: for `@This()`, and for `Self` after
  --- `const Self = @This();` (Zig).
  local function this_scope(item, left, name)
    local scope
    if name then
      local at = this_names[name] and select(2, lookup(item.scope, name, item.s))
      scope = at and at.this and at.this[name] and at
    elseif left:byte_length() == #pack.this and ts.get_node_text(left, source) == pack.this then
      scope = item.scope
    end
    while scope and scope ~= root_scope and scope.member ~= 'both' do
      scope = scope.parent
    end
    return scope or nil
  end

  --- How a member name is reached: `recv` and what goes with it, as fields for its occurrence.
  --- `head` (the symbol of the first name) and `left` (byte range) are dropped once imports are known, `this`
  --- (see `this_scope`) before.
  ---@param item table
  ---@param given string? the owner the pack knows
  ---@param path string? see tsl.DefRule
  local function reached(item, given, path)
    local left, first, last, sep = receiver(item.node, source)
    local whole_path = lang == 'rust' and left and sep == '::' and written_path(left, source) or nil
    first = whole_path and whole_path:match('^[%w_]+') or first
    local r = { recv = given or last, dot = colons and left and sep ~= '::' or nil }
    local own_name = SELF[first]
    if pack.this then
      local alias = left and left:child_count() == 0 and first or not left and given or nil
      r.this = (alias or left and not first) and this_scope(item, left, alias) or nil
      own_name = own_name and first ~= 'Self' -- any type can be called that
    end
    if given == '' or lang == 'lua' and given and given:find('^@') then
      r.at = 'val' -- the pack knows it to be a value
    elseif left and sep == '::' and MODULE[first] and (not given or given == last) then
      r.at, r.path = 'imp', whole_path or ts.get_node_text(left, source):gsub('^%$', '') -- `super::name`, `$crate::name`
    elseif first == 'literal' then
      r.at = 'lit'
    elseif not left and not given then
      r.at = 'val'
      if implicit and not sep and item.node:parent():type():find('invocation') then
        r.self = implicit_owners(item.scope) -- a call `name()` of a method (Java)
      end
    else
      if left then
        r.left = { select(3, left:start()), select(3, left:end_()) }
      end
      local name = left and first or not left and given
      -- (`order::name` in Java stands behind a value)
      local path = left and sep == '::' and langs.parent(item.node):type() ~= 'method_reference'
      -- the first name was judged already, and may be looked up from further out than `item`:
      -- `def f(cfg: cfg.Cfg)`
      local head = left and not path and bound[r.left[1]] or nil
      local seen = head and head.name == name
      if not seen then
        head = name
          and (
            path and lookup(item.scope, 'mod:' .. name, item.s)
            or lookup(item.scope, name, item.s, nil, path)
          )
      elseif head == externs[name] then
        head = nil
      end
      r.head = head or name and externs[name] or nil
      if own_name and (given and given ~= last or first == last) then
        local whole = given and given ~= last -- the pack knows better
        r.recv = whole and given
          or first == last and (left:child_count() == 0) and enclosing_owner(item.scope)
          or r.recv
        r.at = r.recv ~= first and 'own' or 'val'
        r.own = r.at == 'own' and owner_id(r.recv, item.scope, item.s) or nil
        r.self = whole and enclosing_owner(item.scope) or nil -- where the pack only guessed a base class
      elseif left and given and given ~= last then
        r.at, r.own = 'own', owner_id(given, item.scope, item.s)
      elseif not name or not r.recv then
        r.at = 'val' -- `f().name`
      else
        local deep = whole_path ~= nil or left ~= nil and left:child_count() > 0
        -- (`super.a.b`; `super.b` of a base class the pack does not know)
        local is_local = own_name or first == 'super' or head and head.vis == 'local'
        r.deep = deep or nil
        if deep then
          r.own = '.' .. r.recv
        elseif seen then
          r.own = head and head.vis == 'local' and name .. '@' .. head.s0 or nil
        elseif not path or head and head.vis == 'local' then
          r.own = owner_id(name, item.scope, item.s)
        end
        r.at = not head and not is_local and 'free'
          or not is_local and (deep or TYPES[head.kind] or not left) and 'name'
          or head and is_local and (path or TYPES[head.kind]) and 'name'
          or 'val'
        r.path = r.at == 'free' and whole_path or nil -- `other_crate::a::name`
      end
    end
    if path then
      r.at, r.deep = 'free', path:find('.', 1, true) and true or nil
      r.own = r.deep and path or nil
      r.recv = path:match('[^.]*$')
    end
    return r
  end

  --- Byte from which an ordered variable is visible: the end of its declaration.
  local function visible_from(item)
    local node = item.node:parent()
    for _ = 1, 6 do
      if not node or node:equal(item.scope.node) then
        break
      end
      if pack.ordered[node:type()] then
        return select(6, node:range(true))
      end
      node = node:parent()
    end
    return item.e
  end

  local function key_of(item, rule)
    return rule.ns and (rule.ns .. ':' .. item.name) or item.name
  end

  --- Scope a definition is bound in, and whether it was lifted out of the scope it names.
  local function binding(item, rule)
    local where = rule.scope or item.d.where
    if
      not where
      and not STAYS[rule.kind or item.d.kind]
      and item.scope ~= root_scope
      and names_scope(item.scope, item)
    then
      where = 'parent'
    end
    if type(where) == 'userdata' then -- a node: its scope, or the nearest one around it
      local node = where
      while node and not scope_by_id[node:id()] do
        node = node:parent()
      end
      return node and scope_by_id[node:id()] or root_scope, false
    elseif rule.weak and not rule.scope then
      return rule.weak == 'scope' and item.scope or root_scope, false
    elseif where == 'global' then
      return root_scope, false
    elseif where == 'parent' then
      return item.scope.parent or item.scope, item.scope ~= root_scope
    end
    return item.scope, false
  end

  local forwards = false -- whether there is a definition with `forward`
  local function define(item, rule)
    local name, kind = item.name, rule.kind or item.d.kind
    local key = key_of(item, rule)
    local bind, lifted = binding(item, rule)
    if rule.this then
      bind.this = bind.this or {}
      bind.this[name], this_names[name] = true, true
    end

    -- a lifted name (`function f`) is declared by the whole scope node it names
    local def = { decl = rule.decl, kind = kind }
    def.range, def.cols =
      decl_range(rule.range or lifted and item.scope.node or item.node, rule.range and true)

    local is_member = rule.member or rule.member == nil and MEMBER_NODES[item.node:type()]
    if is_member or (bind.member and rule.member ~= false) then
      local sym = member_symbol(name, kind, rule.ns)
      def.private, def.virtual, def.sets = rule.private, rule.virtual, rule.sets
      local reach = reached(item, rule.recv, rule.path)
      if not reach.left then
        local body = is_owner(bind)
          or implicit and bind == root_scope and item.node:parent():parent() == root -- a file that is a struct (Zig)
        if body and not reach.recv then
          reach.recv = owner_name(bind) -- a member declared in a class-like body
        end
        if reach.recv and not rule.path then
          reach.own = owner_id(reach.recv, item.scope, item.s)
        end
        if body and reach.recv and not bind.recv then
          bind.recv = reach.recv
        end
      end
      if lifted and reach.recv and not is_owner(item.scope) then -- the body of a method
        -- (`void A::f() {}` can stand in a namespace; `{ f() {} }` in JavaScript does not see its members)
        item.scope.recv = reach.recv
        item.scope.outside = pack.group ~= 'ecma'
          and (not is_owner(bind) or reach.recv ~= owner_name(bind))
      end
      if (not is_member or rule.lexical) and not bind.syms[key] then
        bind.syms[key] = { sym }
        bind.owned = bind.owned or {}
        bind.owned[key] = reach
      end
      -- only `x.name = v` reaches the name through something
      reach.loose = rule.loose or nil
      reach.at, reach.self, reach.head =
        rule.path and 'free' or reach.left and reach.at == 'val' and 'val' or nil,
        nil,
        reach.left and reach.head
      return add_occ(sym, item, def, reach)
    end

    local list = bind.syms[key] or {}
    bind.syms[key] = list
    local ordered = rule.ordered
    if ordered == nil then
      ordered = pack.ordered ~= nil
        and (kind == 'var' or kind == 'constant')
        and (bind ~= root_scope or pack.ordered_root == true)
    end
    local from = ordered and (rule.from or visible_from(item)) or nil
    local sym
    for _, s in ipairs(list) do
      -- unordered definitions of a name are one symbol; so are alternatives of one pattern
      if s.from == from then
        sym = s
        break
      end
    end
    local vis = kind == 'import' and 'extern'
      or bind ~= root_scope and 'local'
      or rule.private and 'file'
      or 'export'
    if not sym then
      sym = new_symbol(name, kind, vis, rule.ns)
      if bind ~= root_scope then
        sym.scope = { bind.node:range() }
        if bind.stop then
          sym.scope[3], sym.scope[4] = bind.stop[1], bind.stop[2]
        end
      end
      sym.from, sym.s0 = from, item.s
      list[#list + 1] = sym
    elseif sym.vis == 'extern' and vis ~= 'extern' then
      sym.kind, sym.vis = kind, vis -- defined here as well as imported
    end
    sym.module = rule.module or sym.module
    local occ = add_occ(sym, item, def)
    sym.forward = rule.forward and occ or nil
    forwards = forwards or rule.forward
  end

  --- Definitions of a member by owner.
  local by_owner = {}
  local function owned_defs(sym)
    if not by_owner[sym] then
      by_owner[sym] = {}
      for _, def in ipairs(sym.defs) do
        by_owner[sym][def.recv or ''] = def
      end
    end
    return by_owner[sym]
  end

  local function refer(item, rule)
    local name = item.name
    local function add(sym, reach)
      reach.embed, reach.loose, reach.kind = rule.embed, rule.loose or nil, rule.kind
      reach.decl = (rule.range or rule.embed) and rule.decl or nil
      if rule.range then
        reach.range, reach.cols = decl_range(rule.range, true)
      end
      return add_occ(sym, item, nil, reach, rule)
    end
    if
      implicit
      and rule.range
      and item.scope ~= root_scope
      and enclosing_owner(item.scope) ~= name
    then
      -- the body of a constructor outside of its class; the `A` of `A::A` may have asked already
      item.scope.recv, item.scope.outside, item.scope.implicit = name, true, nil
    end
    local is_member = rule.member or rule.member == nil and MEMBER_NODES[item.node:type()]
    if is_member then
      -- with `fallback`: only when a member of the namespace is known, like a bare name
      local ns = rule.ns and (not rule.fallback or members[rule.ns .. ':' .. name]) and rule.ns
        or nil
      local reach = reached(item, rule.recv, rule.path)
      local this = reach.this
      reach.this = nil
      local declared = this and this.syms[name]
      if declared and declared[1].vis ~= 'member' then
        return add_occ(declared[1], item)
      elseif this and (declared or (this.recv or '') ~= '') then
        local owned = declared and this.owned[name]
        reach.recv, reach.at, reach.deep, reach.self =
          owned and owned.recv or this.recv, 'own', nil, nil
        reach.own = owned and owned.own
        if not owned then -- a field
          reach.own = owner_id(reach.recv, this, this.s)
        end
        return add(member_symbol(name, nil, ns), reach)
      end
      -- `Self.init()` where the file is the struct `Self` (Zig) is a top-level name of the file
      local own = reach.recv
        and reach.recv == root_scope.recv
        and not reach.deep
        and not reach.own
        and root_scope.syms[name]
      if own and own[1].vis ~= 'member' then
        return add_occ(own[1], item)
      end
      return add(member_symbol(name, nil, ns), reach)
    end
    local start = item.scope
    if rule.scope == 'parent' then
      start = start.parent or start
    elseif rule.scope == 'global' then
      start = root_scope
    end
    local key = key_of(item, rule)
    local sym, scope = lookup(start, key, item.s, rule.types)
    local bare = not sym and rule.ns and rule.fallback
    if bare then
      key = name
      sym, scope = lookup(start, key, item.s, nil, rule.ns == 'mod') -- (`config: config::Config`)
    end
    if implicit and (not sym or scope == root_scope) and members[key] then
      -- a method defined outside of its class (C++) sees the members before the names of the file
      for owner in (implicit_owners(start) or ''):gmatch('%S+') do
        local defs = owned_defs(members[key])
        if defs[owner] and (not rule.types or TYPES[defs[owner].kind or members[key].kind]) then
          return add(members[key], { recv = owner, own = defs[owner].own, at = 'own', lex = true })
        end
      end
    end
    local reach = {}
    if not sym then
      sym = externs[key]
      if not sym then
        sym = new_symbol(name, 'var', 'extern', key ~= name and rule.ns or nil)
        externs[key] = sym
      end
      reach.self = implicit and implicit_owners(start) or nil
    elseif sym.vis == 'member' then
      local owned = scope.owned[key]
      reach = { recv = owned.recv, own = owned.own, at = 'own', lex = true }
    elseif rule.export then
      item.exported = true -- `module.exports = { name }` exports the variable under its name
      if sym.vis == 'file' then
        sym.vis, sym.module = 'export', true -- `export { name }` after the declaration
      end
    end
    reach.ns = bare and rule.ns == 'mod' and 'mod' or nil
    reach.top = lang == 'cpp' and rule.scope == 'global' or nil
    add(sym, reach)
  end

  -- 4. Definitions first (names may be used before they are defined), then weak definitions and
  --    references in source order.
  local later = {}
  for _, item in ipairs(items) do
    if item.d then
      local rule = pack.def and pack.def(item.node, item.d.kind, item.name, source)
      if rule == false then
        -- not a definition after all: a reference if the query also said so, else nothing
        item.skip = not item.d.also_ref
        item.d = nil
      else
        item.rule = rule or {}
        item.name = item.rule.name or item.name
        local scope = item.rule.scope
        if part and type(scope) == 'userdata' and scope:parent() and outside(scope) then
          item.skip, item.d = true, nil -- the parameter of another function (`x` of `f(x=1)` in Python)
        end
      end
    end
    if item.d and not item.rule.weak then
      define(item, item.rule)
    elseif not item.skip then
      later[#later + 1] = item
    end
  end
  for _, item in ipairs(later) do -- a local that is given something else too: no function is its definition
    local rule = item.rule
    local sym = forwards
      and rule
      and not rule.unset
      and (rule.kind or item.d.kind) ~= 'function'
      and lookup(item.scope, key_of(item, rule), item.s)
    if sym then
      sym.forward = nil
    end
  end
  for _, item in ipairs(later) do
    local rule = item.rule
    if rule then -- weak definition: a use of the name when it is already visible
      local key = key_of(item, rule)
      local sym
      if rule.weak == 'scope' then
        sym = visible(binding(item, rule).syms[key], item.s)
      else
        sym = lookup(item.scope, key, item.s)
      end
      if sym then
        if sym.later then
          return nil -- this one stands first and is the definition; the one below is a use of it
        end
        local kind = rule.kind or item.d.kind
        local forward = kind == 'function'
          and (sym.forward or sym.defs[1] and sym.defs[1].decl and sym.defs[1])
        if forward then
          forward.decl = true
        end
        add_occ(sym, item, forward and { kind = kind, range = decl_range(item.node) } or nil)
      else
        define(item, rule)
      end
    else
      local r = pack.ref and pack.ref(item.node, item.name, source)
      if r ~= false then
        refer(item, r or {})
      end
    end
  end

  table.sort(occs, function(a, b)
    if a.row ~= b.row then
      return a.row < b.row
    end
    return a.col < b.col
  end)

  -- 5. The base classes in the head of a class-like declaration.
  local bases, heads = {}, {} ---@type table<string, tsl.Bases>, table<string, string>
  for _, scope in ipairs(vim.tbl_filter(is_owner, scopes)) do
    local decl = scope.node
    if is_container(decl:type()) then
      decl = decl:parent()
    end
    local impl = decl:type() == 'impl_item'
    local name = decl:field(impl and 'type' or 'name')[1]
    if not name and decl:type() == 'class' and decl:parent():type() == 'variable_declarator' then
      name = decl:parent():field('name')[1] -- `const A = class {}`
    end
    local body = decl:equal(scope.node) and decl:field('body')[1] or scope.node
    -- (`impl T for A` is a scope as well as its body)
    if not decl:equal(body) and (name and not impl or not decl:equal(scope.node)) then
      local start = select(3, (name or decl):start())
      name = name or scope.called
      local inner = name
      while inner do -- `A` of `ns::A<T>`, `&A`
        name, inner =
          inner, inner:field('name')[1] or inner:field('type')[1] or inner:field('trait')[1]
      end
      local text = name and ts.get_node_text(name, source) or ''
      -- the members may know it by a longer name (`Outer.A`), or by that of an object in the head
      local own = owner_name(scope)
      if text:find('^[%w_$]+$') and (not own or own:match('[^.]*$') ~= text) then
        own = text
      end
      local new = decl:type() == 'object_creation_expression' -- Java: `new A() { ... }`
      if own and (new or not own:find('^@')) then
        local found = {}
        if impl then
          for _, trait in ipairs(decl:field('trait')) do
            base_names(trait, source, found)
          end
        elseif decl:type() == 'enum_constant' then -- Java: a constant with a body extends its enum
          found[1] = enclosing_owner(scope.parent)
        elseif new then
          base_names(decl:field('type')[1], source, found)
        else
          for child in decl:iter_children() do
            local from = select(3, child:start())
            if child:named() and start < from and from < select(3, body:start()) then
              base_names(child, source, found)
              for _, bound in
                ipairs(child:type() == 'where_clause' and child:named_children() or {})
              do
                local left, right = bound:field('left')[1], bound:field('bounds')[1]
                if left and right and ts.get_node_text(left, source) == 'Self' then -- Rust: a supertrait
                  base_names(right, source, found)
                end
              end
            end
          end
        end
        local names = bases[own] or {}
        names.several = names.several or not impl and heads[own] and heads[own] ~= decl:id() or nil
        heads[own] = not impl and decl:id() or heads[own]
        for _, base in ipairs(found) do
          base = (impl or decl:type() == 'trait_item') and from_top(decl, base) or base
          if
            base ~= own:match('[^.]*$')
            and not langs.is_keyword(pack, base)
            and not vim.list_contains(names, base)
          then
            names[#names + 1] = base
          end
        end
        if impl then
          names.impls = names.impls or {}
          names.impls[#names.impls + 1] = found[1]
              and { trait = from_top(decl, found[1]), scope = { decl:range() } }
            or nil
        end
        local params = impl and decl:field('type_parameters')[1]
        local generic = params
          and vim.iter(params:iter_children()):any(function(param)
            return ts.get_node_text(param, source):match('^[%w_]+') == text
          end)
        if not names.at and not generic and text:find(NAME) then
          local row, col, _, end_col = name:range()
          names.at = { row, col, end_col }
        end
        bases[own] = names
      end
    end
  end

  local analysis = setmetatable(
    {
      lang = lang,
      symbols = symbols,
      occs = occs,
      imports = {},
      bases = bases,
      spaces = spaces[1] and M.sort(spaces),
    },
    Analysis
  )
  analysis.top = not part
      and {
        syms = root_scope.syms,
        members = members,
        externs = externs,
        owned = root_scope.owned,
        this = root_scope.this,
        recv = root_scope.recv or nil,
        facts = pack.facts and pack.facts(root),
      }
    or nil
  -- 6. Imports: read them, find the symbols they bind, then the members reached through those.
  local imports, exports = analysis.imports, nil
  local import_query = langs.query(lang, 'imports')
  if import_query then
    local named = {} -- by position of the path: some statement binds a name to it
    local through = {} -- `const T = m.T;`: what is known of it, and where `m` stands
    for _, match, metadata in import_query:iter_matches(root, source, first, stop) do
      local path, item, names, seen, as, angled, module = nil, nil, {}, nil, nil, nil, nil
      for id, nodes in pairs(match) do
        local cap = import_query.captures[id]
        for _, node in ipairs(nodes) do
          local row, col, s, erow, ecol, e = node:range(true)
          -- a name computed by the query (`#gsub!`) is the end of its node
          local text = metadata[id] and metadata[id].text or ts.get_node_text(node, source)
          if node:type() == 'preproc_arg' then -- C: the rest of the line, a comment too
            text = text:match('^"[^"]*"') or text:match('^<[^>]*>') or text
            ecol, e = col + #text, s + #text
          end
          local at = { row, math.max(ecol - #text, col), ecol, s = s, e = e }
          if outside(node) then -- as above
          elseif cap == 'import.path' then
            path, seen = text:gsub('^["\'<`]', ''):gsub('["\'>`]$', ''), at
            angled = text:find('^<') and true or nil
          elseif cap == 'import.name' or cap == 'import.alias' then
            names[#names + 1] = { text = text, pos = at, alias = cap == 'import.alias' or nil }
          elseif cap == 'import.item' then
            item = { text = text, pos = at }
          elseif cap == 'import.module' then
            module = at
          elseif cap == 'import.as' then
            as = text
          elseif cap == 'export' then
            exports = exports or {}
            local occ -- the first member in a table without a name tells its owner
            for _, o in ipairs(node:child_count() > 0 and occs or {}) do
              local after = o.row > row or o.row == row and o.col >= col
              if after and o.def and o.sym.vis == 'member' and o.row <= erow then
                occ = o
                break
              end
            end
            exports[occ and occ.recv or text:match(NAME) or ''] = true
          end
        end
      end
      if module then
        through[#through + 1] = {
          module,
          {
            name = names[1].text,
            item = item.text,
            alias = true,
            pos = names[1].pos,
            item_pos = item.pos,
          },
        }
      end
      for i = 1, path and math.max(#names, 1) or 0 do
        local name = names[i]
        local want = item or name
        -- (`a.B` in Java's `import static a.B.*` binds no name)
        named[seen.s] = named[seen.s] or name ~= nil and not name.text:find('.', 1, true)
        imports[#imports + 1] = {
          path = path,
          name = name and name.text,
          item = item and item.text,
          as = as,
          tail = want and seen.s <= want.pos.s and want.pos.e <= seen.e or nil,
          alias = name and (name.alias or item ~= nil) or nil,
          star = metadata['import.star'] and true or nil,
          pos = name and name.pos,
          path_pos = seen,
          angled = angled,
          item_pos = item and item.pos,
        }
      end
    end
    -- `import { a } from './m'` also matches the pattern for `import './m'`
    for i = #imports, 1, -1 do
      if not imports[i].name and named[imports[i].path_pos.s] then
        table.remove(imports, i)
      end
    end
    for _, alias in ipairs(through) do
      local import = alias[2]
      local occ, own =
        analysis:at(alias[1][1], alias[1][2]), analysis:at(import.pos[1], import.pos[2])
      local def = occ and occ.sym.kind == 'import' and #occ.sym.defs == 1 and occ.sym.defs[1]
      local from = def
        and vim.iter(imports):find(function(other)
          return other.pos and other.pos[1] == def.row and other.pos[2] == def.col
        end)
      if from and not from.item and own and #own.sym.defs == 1 then
        import.path = from.path
        if own.sym.vis == 'file' then -- (else `pub`: the file offers it to others)
          own.sym.kind, own.sym.vis = 'import', 'extern'
        end
        imports[#imports + 1] = import
      end
    end
  end
  analysis.exports = exports

  local by_name = {} -- names no occurrence stands for: `a.b.C`, the package of an unaliased Go import
  local own = imports -- those in these rows, by number
  if part then
    imports, own = part.imports(imports)
    if not imports then
      return nil
    end
    analysis.imports = imports
    by_name = setmetatable({}, { __index = part.top.by_name })
  else
    analysis.top.by_name = by_name
  end
  --- `list` with import `i`, in a new table: that of the whole file stays as it is.
  local function with(list, i)
    return vim.list_contains(list or {}, i) and list
      or vim.list_extend(vim.list_slice(list or {}), { i })
  end
  for i, import in vim.spairs(own) do
    local occ, sym
    for _, node in pairs({ { import.item, import.item_pos }, { import.name, import.pos } }) do
      local text, pos = node[1], node[2]
      local o = pos and analysis:at(pos[1], pos[3] - 1)
      if o and o.end_col == pos[3] and o.sym.name == text:match('[^.]*$') then
        o.imp = i
        occ = text == import.name and o.sym.name == text and o.sym.vis ~= 'member' and o or nil
      end
    end
    sym = occ and occ.sym or import.name and externs[import.name]
    if sym then
      sym.imports = with(sym.imports, i)
    elseif import.name then
      by_name[import.name] = with(by_name[import.name], i)
    end
  end

  --- The last import written inside the expression `left`: `require('m').name`.
  ---@param left integer[] start and end byte
  ---@return integer? i, integer? rest bytes of `left` after the path
  local function in_place(left)
    local found, last
    for i, import in pairs(own) do
      local pos = import.path_pos
      if
        pos
        and left[1] <= pos.s
        and pos.e <= left[2]
        and (not last or pos.s > last.s or pos.s == last.s and i < found)
      then
        found, last = i, pos
      end
    end
    return found, last and left[2] - last.e
  end

  local function import_path(path) -- `super::name`, `other_crate::a::name`: as if `super` or `other_crate::a` had been imported
    if not by_name[path] then
      imports[#imports + 1] = { path = path, name = path, alias = true }
      by_name[path] = { #imports }
    end
  end
  for _, names in vim.spairs(bases) do
    for _, base in ipairs(names) do
      if base:find('^super%.') then -- not always the path as it is written, see `from_top`
        import_path((base:match('^(.+)%.'):gsub('%.', '::')))
      end
    end
  end
  local keys = {}
  for _, short in ipairs(shorts) do
    local occ, def, owner = short[1], short[2], short[4]
    if not occ.imp then
      occ.short = 'var'
      local sym, key =
        member_symbol(occ.sym.name, nil, lang == 'rust' and 'field' or nil),
        def or owner and reached(short[3], owner) or { at = 'val' }
      key.row, key.col, key.end_col, key.sym, key.short = occ.row, occ.col, occ.end_col, sym, 'key'
      -- not in `occs`: the position belongs to the variable
      keys[#keys + 1] = not def and key or nil
      sym.keys = sym.keys or {}
      table.insert(def and sym.defs or sym.keys, key)
    end
  end
  for _, occ in ipairs(vim.list_extend(keys, occs)) do
    if occ.path then
      import_path(occ.path)
      occ.via = by_name[occ.path]
    elseif
      occ.sym.vis == 'member'
      and not occ.lex
      and not (lang == 'lua' and occ.at == 'free' and occ.own and occ.own:find('^[^.]+%.'))
    then
      -- (with a whole path as `own`, the last name of it is no import)
      local whole = occ.recv and by_name[occ.recv]
      occ.via = whole or occ.head and occ.head.imports or nil
      if whole or occ.via and occ.recv and occ.at ~= 'own' then
        occ.at = 'imp'
      elseif not occ.via and occ.left and occ.left[2] - occ.left[1] > 4 then
        local i, rest = in_place(occ.left)
        if i then -- the path stands at the end of the call, or the call is the start of a chain
          occ.via = { i }
          if occ.recv or rest <= 3 then -- (else a value the module made: `require('m').new():name()`)
            occ.at, occ.deep = 'imp', rest > 3 or nil
          end
        end
      end
    end
    occ.head, occ.left, occ.path = nil, nil, nil
  end
  for _, import in ipairs(imports) do
    import.item_pos = nil
  end
  return analysis
end

local headers = {} ---@type table<integer, {tick: integer, parser: vim.treesitter.LanguageTree}>

--- The parser of a buffer. For a `.h` file that is not in the language Neovim takes it for, one of
--- our own: the buffer's belongs to the highlighter.
-- ponytail: that one parses the whole text again after every change; an incremental one has to
-- follow the edits of the buffer (`nvim_buf_attach`).
---@param bufnr integer
---@return vim.treesitter.LanguageTree?
function M.parser(bufnr)
  local lang = require('nvim-treesitter-locals.index').header_lang(bufnr)
  if lang and lang ~= ts.language.get_lang(vim.bo[bufnr].filetype) then
    local tick, own = vim.api.nvim_buf_get_changedtick(bufnr), headers[bufnr]
    if not own or own.tick ~= tick or own.parser:lang() ~= lang then
      local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n') .. '\n'
      own = { tick = tick, parser = ts.get_string_parser(text, lang) }
      headers[bufnr] = own
    end
    return own.parser
  end
  local ok, parser = pcall(ts.get_parser, bufnr, nil, { error = false })
  return ok and parser or nil
end

--- Whether the buffer's language has a parser and a locals query.
---@param bufnr integer
---@return boolean
function M.supported(bufnr)
  local parser = M.parser(bufnr)
  return parser ~= nil and langs.locals(parser:lang()) ~= nil
end

local MAX_CACHED = 100 -- a symbol table may take 1 MB or more: hidden buffers beyond that are analyzed again when needed
local cache = {} ---@type table<integer, {tick: integer, used: integer, [string]: tsl.Analysis|false}>
local uses = 0

--- Symbol table of a buffer, cached until the buffer changes.
--- With `pos` ({row, col}, 0-based) the tree under that position is used, so injected languages
--- (a `<script>` block, a fenced code block) work; without it the buffer's main tree.
---@param bufnr integer
---@param pos? integer[]
---@return tsl.Analysis?
function M.get(bufnr, pos)
  if bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local parser = M.parser(bufnr)
  if not parser then
    return nil
  end
  local ltree, tree = parser, nil
  if pos then
    parser:parse({ pos[1], 0, pos[1] + 1, 0 })
    local range = { pos[1], pos[2], pos[1], pos[2] }
    ltree = parser:language_for_range(range)
    if ltree ~= parser and ltree:lang() == parser:lang() then
      ltree = parser -- the language injected into itself (Rust macro arguments): one file, one table
    end
    tree = ltree:tree_for_range(range)
  else
    parser:parse()
  end
  tree = tree or ltree:trees()[1]
  if not tree then
    return nil
  end
  local root = tree:root()

  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local entry = cache[bufnr]
  if not entry or entry.tick ~= tick then
    local count, oldest = 0, nil
    for b, other in pairs(cache) do
      if not vim.api.nvim_buf_is_valid(b) then
        cache[b], headers[b] = nil, nil
      elseif b ~= bufnr then
        count = count + 1
        oldest = (not oldest or other.used < cache[oldest].used)
            and #vim.fn.win_findbuf(b) == 0
            and b
          or oldest
      end
    end
    if oldest and count >= MAX_CACHED then
      cache[oldest], headers[oldest] = nil, nil
    end
    entry = { tick = tick }
    cache[bufnr] = entry
  end
  uses = uses + 1
  entry.used = uses
  local key = ltree:lang() .. select(3, root:range(true))
  if entry[key] == nil then
    -- the text, not the buffer: a name read from that costs more the longer its line is (minified files)
    local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n') .. '\n'
    entry[key] = M.analyze(M.tree(root, text, ltree:lang()), text, ltree:lang()) or false
  end
  return entry[key] or nil
end

return M
