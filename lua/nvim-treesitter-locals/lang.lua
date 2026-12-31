-- Per-language rules ("packs") that refine what the stock `locals.scm` queries say.
-- A pack lives in `lang/<treesitter language>.lua` and returns a table; every field is optional,
-- so a language with no pack still works from its locals query alone.

---@class tsl.DefRule
---@field kind? string override the capture kind (`function`, `var`, `field`, ...)
---@field name? string override the text of the node: a C++ operator, however it is spaced
---@field scope? 'local'|'parent'|'global'|TSNode where the name is bound, relative to the innermost
---  scope; a node binds it in the scope of that node (JS `var` in its function)
---@field member? boolean a member name (field/method/property): matched by name, never lexically.
---  false keeps a definition lexical inside a member scope (a class's type parameter).
---@field lexical? boolean with member = true: also visible by bare name in its scope
---@field weak? boolean|'scope' only a definition when the name does not already resolve (`x = 1`
---  in Lua, bound at the top level); 'scope': when not already defined in its own scope (Go `:=`)
---@field from? integer ordered definitions: byte offset from which the name is visible
---@field private? boolean a name other files cannot see (`static`, `local`, a member that is not `pub`)
---@field module? boolean a top-level name other files see through an import only (`export const x`),
---  in a language where some top-level names are global
---@field decl? boolean declaration without a body (prototype, `extern`); real definitions win
---@field forward? boolean a variable without a value: a function that a weak definition gives it is its definition,
---  when no other gives it anything else
---@field unset? boolean a weak definition that gives no value: `f = nil`
---@field ordered? boolean override declare-before-use ordering for this definition
---@field ns? string extra namespace, for names that never clash with ordinary ones (labels). It holds
---  across files too, but for `module` and `import`: the names of a file as others see them. One with
---  an `@` in it (`self@120`) names something only this file knows.
---@field range? TSNode node covering exactly the whole declaration (document symbols, hover)
---@field recv? string members: name of the owner (class, table), when the default is wrong
---@field loose? boolean members: set on an object of unknown type, so it may be the member of any class
---@field path? string members: how any file reaches the owner through a global (`vim.fn`)
---@field sets? boolean members: a key of a literal with a type, whose own member is the definition when it is known
---@field key? string `S { x }` in a pattern of Rust, which also uses a member: name of its owner
---@field this? boolean a name for what tsl.Pack.this is there
---@field virtual? boolean members: false for a method that overrides nothing (`static`, but not in Python), true
---  for a record component, which is a method too, and in C++ for what says `virtual` or `override`

---@class tsl.RefRule
---@field member? boolean
---@field scope? 'parent'|'global' resolve from the enclosing scope (a default value, a decorator)
---  or from the top level (`crate::name`)
---@field fallback? boolean with ns: a name not found in that namespace is looked up without it
---@field export? boolean the reference exports the name (`export { name }`)
---@field recv? string members: name it is reached through, when the default is wrong
---@field path? string see tsl.DefRule
---@field ns? string
---@field key? string `{ name }` in JavaScript, which also defines a member, and `S { name }` in Rust: name of its owner
---@field sets? boolean with key: see tsl.DefRule
---@field short? boolean both a variable and a key, where the parser does not say so: `S { x }` in a macro call of Rust
---@field types? boolean names a type: a variable of that name does not hide it (C++ `struct stat`)
---@field loose? boolean members: a string (`x['name']`) or a key in a macro call, which may be no name of the project at all
---@field embed? string the type is also a member of this owner, under its own name (Go)
---@field range? TSNode the reference names a function without being its definition: the whole
---  declaration of a constructor, which belongs to the symbol of its class
---@field kind? 'constructor'|'destructor'|'argument' the first two with range; the last: a keyword argument in the call
---  of a class, a parameter if that has a constructor (Python)
---@field decl? boolean with range: a prototype; with embed: the owner is an interface, which has the methods
---  of the type, but no member of its name

---@class tsl.Pack
---@field query? string extra query using the `@local.*` capture names, run after the stock one;
---  `@local.references` makes one of every word in a node (a type written as a string)
---@field query_newer? string patterns added to `query` when the parser is new enough for them
---@field words? fun(node: TSNode, str: string, source: integer|string): string, table<string, true>? `str`, the text of a node
---  captured as `@local.references`, with blanks for every byte that belongs to no name in it (default: no strings),
---  and the names that would mean something else in there (see tsl.Occ.given)
---@field imports? string query for imports: `@import.path` captures the module (`a.b`, `./a/b.js`,
---  `a::b`), optional `@import.name` captures in the same match are the names it is bound to in
---  this file (an alias, or the imported names), optional `@import.item` the original name of a
---  renamed import (`orig` in `import { orig as alias }`), and `@import.alias` instead of
---  `@import.name` for a name made up in this file (`import * as m`, a default import). Without a
---  name everything in the module is imported. `@import.as` is the name others know it under
---  (`b` in `export { a as b } from './m'`). `@export` captures the table a file returns or
---  exports as a whole (`M` in `return M`): importers reach the members of that one.
---  `(#set! import.star)`: the name stands for the module, not for its default export
---  (`import * as m`).
---  `@import.module` instead of the path: a name in this file that an import binds to a module, for a
---  top-level name that is only another one for `@import.item` in there (`const T = m.T;` in Zig).
---@field tree? fun(root: TSNode, text: string, lang: string): TSNode the tree to analyze for the one the parser made of a text, with every
---  name at its place, when that one leaves out something
---@field scope? fun(node: TSNode, source: integer|string): false|'member'|'both'|nil, TSNode? judge a
---  scope of the stock query: false drops it, 'member'/'both' as in member_scopes; then the name of it, where
---  no node has it in its field `name`
---@field space? fun(node: TSNode, source: integer|string): string?, TSNode?, true? for a scope of the stock query that is a
---  namespace or class: see tsl.Analysis.spaces
---@field ordered? table<string, true> set for declare-before-use languages. Keys are declaration
---  node types: a variable becomes visible only after the end of such an ancestor.
---@field ordered_root? boolean whether top-level variables are ordered too
---@field member_scopes? table<string, 'member'|'both'> scope node types whose definitions are
---  members. 'both': also visible by bare name inside (Java, C++). 'member': only in the body itself.
---@field dir_package? boolean the files of a directory are one module, seeing each other's names (Go)
---@field interface? fun(root: TSNode, name: string, source: string): table<string, string>?, string[]? the methods the
---  interface `name` lists, with their parameters and results as written, and what it embeds, '' for what is no name. For a
---  language whose types do not say what they implement (Go)
---@field packages? boolean an import path without a `/` names a package, never a file by its name
---@field globals? boolean false: a top-level name reaches other files through imports only, so a name
---  nothing in a file binds is a builtin and never the one another file defines
---@field merge_exports? boolean same-named top-level symbols in different files are one symbol (C)
---@field builtin_methods? table<string, true|'field'> methods (and fields) of the types that come with the language: `x.name`
---  on something of unknown type is most likely one
---@field colon_methods? boolean those are, only behind a `:`
---@field empty_bases? table<string, true> base classes outside of the project that define no methods
---@field known_bases? table<string, table<string, true>> those that define only these
---@field object_members? table<string, true> methods every class has from the language itself
---@field qualified? boolean top-level symbols are also reached with member syntax (`mod.name`)
---@field this? string the expression for the class-like thing around it, or the file (`@This()` in Zig)
---@field group? string languages sharing a group see each other's symbols (default: the language)
---@field keywords? string space separated reserved words, rejected as new names by rename
---@field ident? string Lua pattern a new name must match (default: letters, digits, `_`)
---@field construct? fun(node: TSNode): TSNode?, TSNode? for the name (`D` in `new D(1)`) or keyword (`this(1)`) that calls a
---  constructor: the name of the class, and the arguments
---@field facts? fun(root: TSNode, known?: table): table what the `def` hook found out for the `ref` hook, for a part of
---  the file to be analyzed; `known`: as it was found in the whole file, a moment ago
---@field defines? fun(node: TSNode, pack: tsl.Pack, source: integer|string): boolean for a scope in a function: whether it
---  may be a function of the file, in a language that has none in functions: the parser missed an end above it then
---@field ends? table<string, { at: integer, node: TSNode }> with defines, filled by the analysis: by id of a scope with
---  such an end the byte it ends at, and the outermost scope that ends there
---@field stands_for? fun(node: TSNode?, bufnr: integer): integer[]? position of the name that a keyword stands for (`Self`)
---@field documented? fun(node: TSNode, source: integer): integer[][] where the comment above the function has the parameter
---  at `node` once more: row, column
---@field in_docs? fun(text: string, lang: string, name: string, member: boolean): integer[][], integer where the types in
---  documentation comments of a file name `name` of its top level (row, column), and how often they may
---@field def? fun(node: TSNode, kind: string, name: string, source: integer|string): tsl.DefRule|false|nil
---  false: not a definition (still a reference when the query captured it as one too)
---@field literal? fun(body: TSNode, source: integer|string): string? owner of the fields that can be named in
---  `body`, the braces of a struct literal; nil when `body` is none or its type is not known
---@field owner? fun(node: TSNode, source: integer|string): string? what the fields of the struct at `node` belong to
---@field ref? fun(node: TSNode, name: string, source: integer|string): tsl.RefRule|false|nil
---  false: not a reference

local M = {}

-- Neovim does not know which parsers these filetypes use; plugins that install parsers tell it.
for ft, lang in pairs({ javascriptreact = 'javascript', typescriptreact = 'tsx' }) do
  if vim.treesitter.language.get_lang(ft) == ft then
    vim.treesitter.language.register(lang, ft)
  end
end

local packs = {} ---@type table<string, tsl.Pack>

---@param lang string
---@return tsl.Pack
function M.get(lang)
  local pack = packs[lang]
  if not pack then
    local ok, res = pcall(require, 'nvim-treesitter-locals.lang.' .. lang)
    if not ok and not tostring(res):find('not found', 1, true) then
      error(res)
    end
    pack = ok and res or {}
    packs[lang] = pack
  end
  return pack
end

--- The group a language shares symbols in (see tsl.Pack.group).
---@param lang string
---@return string
function M.group(lang)
  return M.get(lang).group or lang
end

--- Whether `word` is reserved in the language.
---@param pack tsl.Pack
---@param word string
---@return boolean
function M.is_keyword(pack, word)
  return (' ' .. (pack.keywords or '') .. ' '):find(' ' .. word .. ' ', 1, true) ~= nil
end

--- Whether `name` can name something in the language.
---@param pack tsl.Pack
---@param name string
---@return boolean
function M.is_name(pack, name)
  return name:find(pack.ident or '^[%a_\128-\255][%w_\128-\255]*$') ~= nil
end

--- Whether `name` is that of an operator function in C++ (`operator==`, `operator bool`), which is not
--- used by name.
---@param name string
---@return boolean
function M.is_operator(name)
  return name:find('^operator[^%w_$]') ~= nil
end

--- Text of a query in `locals/`, preceded by the one it names in a first line `; inherits: <name>`.
---@param name string
---@return string?
local function own_text(name)
  local path =
    vim.api.nvim_get_runtime_file('lua/nvim-treesitter-locals/locals/' .. name .. '.scm', false)[1]
  if not path then
    return nil
  end
  local text = table.concat(vim.fn.readfile(path), '\n')
  local base = text:match('^; inherits: ([%w_]+)')
  return base and own_text(base) .. '\n' .. text or text
end

local queries = {} ---@type table<string, vim.treesitter.Query|false> by language and field

--- A parsed query of a language: `query` (the default) or `imports` of its pack, or `locals`, the
--- plugin's own locals query. nil when there is none or it does not fit the installed parser.
--- Cached per language: packs may share one table.
---@param lang string
---@param field? 'query'|'imports'|'locals'
---@return vim.treesitter.Query?
function M.query(lang, field)
  field = field or 'query'
  local key, pack = lang .. ':' .. field, M.get(lang)
  if queries[key] == nil then
    queries[key] = false -- also when there is no text, so that its file is looked for only once
    local text
    if field == 'locals' then
      text = own_text(lang)
    else
      text = pack[field]
    end
    local newer = field == 'query' and pack.query_newer
    if text and newer and pcall(vim.treesitter.query.parse, lang, newer) then
      text = text .. newer
    end
    if text then
      local ok, q = pcall(vim.treesitter.query.parse, lang, text)
      queries[key] = ok and q or false
      if not ok then
        vim.notify_once(
          ('nvim-treesitter-locals: %s %s query ignored: %s'):format(lang, field, q),
          vim.log.levels.WARN
        )
      end
    end
  end
  return queries[key] or nil
end

--- The locals query the plugin brings for each language with a pack, because a bare parser (bundled
--- with Neovim, or downloaded by parsers.lua) comes without one. nil when there is none or it does
--- not fit the parser.
---@param lang string
---@return vim.treesitter.Query?
function M.own_locals(lang)
  return M.query(lang, 'locals')
end

--- The locals query of a language: the installed one, else the plugin's own. The plugin's are
--- deliberately not in a `queries/` directory, where they could come before an installed one on the
--- runtimepath.
---@param lang string
---@return vim.treesitter.Query?
function M.locals(lang)
  -- an installed query written for another version of the grammar throws
  local ok, q = pcall(vim.treesitter.query.get, lang, 'locals')
  if not ok then
    vim.notify_once(
      ('nvim-treesitter-locals: installed %s locals query ignored: %s'):format(lang, q),
      vim.log.levels.WARN
    )
  end
  return ok and q or M.own_locals(lang)
end

--- A set of the space separated `words`, to look node types or names up in.
---@param words string
---@return table<string, true>
function M.set(words)
  local set = {}
  for word in words:gmatch('%S+') do
    set[word] = true
  end
  return set
end

local child, parent ---@type TSNode?, TSNode?

--- `node:parent()`, which is slow in a node with many children, for one that is asked for several times in a row.
---@param node TSNode
---@return TSNode?
function M.parent(node)
  if node ~= child then
    child, parent = node, node:parent()
  end
  return parent
end

--- True when `node` is the child of its parent stored under `field` (e.g. the `field` of `a.b`).
---@param node TSNode
---@param field string
---@return boolean
function M.is_field(node, field)
  local around = M.parent(node)
  local first = around and around:field(field)[1]
  return first ~= nil and first:equal(node)
end

--- Whether `node` has a child of one of the given types, such as a keyword: the `class` of
--- `enum class`, a `pub`.
---@param node TSNode
---@param one string node type
---@param other? string
---@return boolean
function M.has(node, one, other)
  for i = 0, node:child_count() - 1 do -- (faster than `iter_children` for so few)
    local ctype = node:child(i):type()
    if ctype == one or ctype == other then
      return true
    end
  end
  return false
end

return M
