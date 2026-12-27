-- Per-language rules ("packs") that refine what the stock `locals.scm` queries say.
-- A pack lives in `lang/<treesitter language>.lua` and returns a table; every field is optional,
-- so a language with no pack still works from its locals query alone.

---@class tsl.DefRule
---@field kind? string override the capture kind (`function`, `var`, `field`, ...)
---@field scope? 'local'|'parent'|'global' where the name is bound, relative to the innermost scope
---@field member? boolean a member name (field/method/property): matched by name, never lexically
---@field weak? boolean only a definition when the name does not already resolve (`x = 1` in Lua)
---@field private? boolean a top-level name that other files cannot see (`static`, `local`)
---@field decl? boolean declaration without a body (prototype, `extern`); real definitions win
---@field ordered? boolean override declare-before-use ordering for this definition
---@field ns? string extra namespace, for names that never clash with ordinary ones (labels)
---@field range? TSNode node covering the whole declaration (document symbols, hover)
---@field recv? string members: name of the owner (class, table), when the default is wrong

---@class tsl.RefRule
---@field member? boolean
---@field recv? string members: name it is reached through, when the default is wrong
---@field ns? string

---@class tsl.Pack
---@field query? string extra query using the `@local.*` capture names, run after the stock one
---@field imports? string query for imports: `@import.path` captures the module (`a.b`, `./a/b.js`,
---  `a::b`), optional `@import.name` captures in the same match are the names it is bound to in
---  this file (an alias, or the imported names). Without a name the whole module is imported.
---@field declare? string format for a new local variable, with `%s` for name and value
---  (`local %s = %s`); used by "extract variable"
---@field ordered? table<string, true> set for declare-before-use languages. Keys are declaration
---  node types: a variable becomes visible only after the end of such an ancestor.
---@field ordered_root? boolean whether top-level variables are ordered too
---@field member_scopes? table<string, 'member'|'both'> scope node types whose definitions are
---  members. 'both': also visible by bare name inside (Java, C++). 'member': only in the body itself.
---@field merge_exports? boolean same-named top-level symbols in different files are one symbol (C)
---@field qualified? boolean top-level symbols are also reached with member syntax (`mod.name`)
---@field group? string languages sharing a group see each other's symbols (default: the language)
---@field keywords? string space separated reserved words, rejected as new names by rename
---@field ident? string Lua pattern a new name must match (default: letters, digits, `_`)
---@field def? fun(node: TSNode, kind: string): tsl.DefRule|false|nil false: not a definition
---@field ref? fun(node: TSNode): tsl.RefRule|false|nil false: not a reference

local M = {}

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

--- A parsed query of a pack: `query` (the default) or `imports`. nil when the pack has none or
--- it does not fit the installed parser.
---@param lang string
---@param field? 'query'|'imports'
---@return vim.treesitter.Query?
function M.query(lang, field)
  field = field or 'query'
  local pack, parsed = M.get(lang), '_' .. field
  if pack[field] and pack[parsed] == nil then
    local ok, q = pcall(vim.treesitter.query.parse, lang, pack[field])
    pack[parsed] = ok and q or false
    if not ok then
      vim.notify_once(('nvim-treesitter-locals: %s %s query ignored: %s'):format(lang, field, q), vim.log.levels.WARN)
    end
  end
  return pack[parsed] or nil
end

--- True when `node` is the child of its parent stored under `field` (e.g. the `field` of `a.b`).
---@param node TSNode
---@param field string
---@return boolean
function M.is_field(node, field)
  local parent = node:parent()
  local child = parent and parent:field(field)[1]
  return child ~= nil and child:equal(node)
end

return M
