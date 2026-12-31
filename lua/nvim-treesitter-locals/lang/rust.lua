local langs = require('nvim-treesitter-locals.lang')
local is_field = langs.is_field
local text = vim.treesitter.get_node_text

local KEYWORDS =
  'as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while abstract become box do final macro override priv try typeof unsized virtual yield'

-- what a name is climbed out of to find the attribute or `use` list it sits in
local UP = {
  token_tree = true,
  scoped_identifier = true,
  use_as_clause = true,
  use_wildcard = true,
  scoped_use_list = true,
}
-- ponytail: `None` / `MAX` in these parse like a binding; where a pattern may fail to match, upper
-- case is taken as a constant or unit variant, lower case as a binding
local CONST_PATTERN = {
  tuple_pattern = true,
  tuple_struct_pattern = true,
  slice_pattern = true,
  reference_pattern = true,
  field_pattern = true,
  match_pattern = true,
  or_pattern = true,
}

-- the attributes that name lints: `#[allow(clippy::pedantic)]`
local LINTS = langs.set('allow deny expect forbid warn')

-- what `Self` stands for: the field with the name, by item
local SELF = {
  impl_item = 'type',
  trait_item = 'name',
  struct_item = 'name',
  enum_item = 'name',
  union_item = 'name',
}

--- Name of the type, trait or inline module whose body `list` (a declaration_list) is; the whole
--- type when it does not end in a name (`[i32]`, `(A, B)`).
local function owner(list, source)
  local node = list:parent():field('type')[1] or list:parent():field('name')[1]
  local name = node and text(node, source)
  return name and (name:gsub('<.*', '')):match('[%w_]+$') or name
end

--- What `Self` stands for at `node`: the name of the `impl` type or trait around it.
local function self_type(node, source)
  local at, list, around = node:tree():root(), nil, nil
  while at and not at:equal(node) do -- down from the root: every `parent()` would start there again
    local atype = at:type()
    if atype == 'declaration_list' and (around == 'impl_item' or around == 'trait_item') then
      list = at
    end
    at, around = at:child_with_descendant(node), atype
  end
  return list and owner(list, source)
end

--- Owner of the fields in a struct literal or pattern: `A` in `m::A { x: 1 }`, and the enum in
--- `E::Closed { x: 1 }`. `body` is the struct_expression or struct_pattern; in a macro call the braces, with
--- the `path` in front of them.
local function literal_type(body, source, path)
  local name = body and not path and (body:field('name')[1] or body:field('type')[1]) -- no body in a broken file
  path = path or name and text(name, source):gsub('%s*:*<.*', '') or ''
  local enum = path:match('(%u[%w_]*)::[%w_]+$')
  local recv = enum or path:match('[%w_]+$')
  if recv == 'Self' then
    return self_type(body, source)
  end
  return recv
end

--- Name a `.` member is reached through. `.` never reaches a module, but variables and fields are
--- often named like one, so only a type name counts (a unit struct, `A.go()`): anything else
--- becomes '', which no owner or import is called.
local function dot_receiver(value, source)
  local name = value and text(value, source) or ''
  return name:find('^%u%f[%U][%w_]*$') and name or ''
end

--- Rule for a name directly under `path`, when that is made of `self` and `super` only: an item of
--- an inline module around `node`, or of the file. nil when the path leaves the file or may do so
--- (`crate`, more `super` than inline modules) and for every other path.
local function relative(node, path, source)
  local up
  for part in path:gmatch('[^:%s]+') do
    if part == 'super' then
      up = (up or 0) + 1
    elseif part == 'self' then
      up = up or 0
    else
      return nil
    end
  end
  if not up then
    return nil -- `::x`
  end
  local list = node:parent()
  while list do
    if list:type() == 'declaration_list' and list:parent():type() == 'mod_item' then
      if up == 0 then
        return { member = true, recv = owner(list, source) }
      end
      up = up - 1
    end
    list = list:parent()
  end
  return up == 0 and { scope = 'global' } or nil
end

--- Whether `path` names no item, only modules relative to this one: `crate`, `self`, `super::super`.
local function only_keywords(path)
  return path:find('%w') ~= nil
    and not path
      :gsub('^%$crate', 'crate')
      :gsub('%w+', { crate = '', self = '', super = '' })
      :find('[^:%s]')
end

--- Modules have their own namespace: the start of a path is a module before anything else of that
--- name (`fn lex` next to `mod lex;`), and then a type or an import. A lower-case name further on
--- (`crate::lex::x`) is a module only, so without `fallback`.
local function in_path(node, source, rule)
  local parent = langs.parent(node)
  local ptype = parent:type()
  local last = ptype == 'scoped_identifier'
      and (is_field(parent, 'path') or parent:parent():type() == 'use_wildcard')
      and parent
    or node
  if
    last == parent
    or is_field(node, 'path')
    or ptype == 'use_declaration'
    or ptype == 'use_wildcard'
  then
    rule = rule or {}
    local item = last:parent():type() == 'use_as_clause' -- `a::b as c`: `b` may be anything
    rule.ns, rule.fallback = 'mod', not rule.member or item or not text(node, source):find('^%l')
  end
  return rule
end

-- Macros that take a format string, and how many arguments stand in front of it at least.
-- ponytail: known by name; a string given to another macro is left, and a rename does not count it
local FORMAT = {
  assert = 1,
  assert_eq = 2,
  assert_ne = 2,
  debug_assert = 1,
  debug_assert_eq = 2,
  debug_assert_ne = 2,
  ensure = 1,
  log = 1,
  write = 1,
  writeln = 1,
}
for name in
  ('anyhow bail debug eprint eprintln error format format_args info panic print println todo trace unimplemented unreachable warn'):gmatch(
    '%S+'
  )
do
  FORMAT[name] = 0
end

--- Arguments in front of the format string of the macro called with `args`, a token_tree.
---@return integer? nil when it takes none
local function format_after(args, source)
  local bang = args:prev_sibling()
  local name = bang and bang:type() == '!' and bang:prev_sibling()
  return name and FORMAT[text(name, source):match('[%w_]+$')]
end

--- Whether `node`, directly in the arguments of a macro, is the `name` of `name = value`.
local function names_argument(node)
  local prev, next = node:prev_sibling(), node:next_sibling()
  return next ~= nil and next:type() == '=' and prev ~= nil and prev:type():find('^[,(%[{]$') ~= nil
end

--- Whether `node`, directly in the arguments of a macro or attribute, is part of a path `a::b`.
local function in_a_path(node)
  local prev, next = node:prev_sibling(), node:next_sibling()
  return prev ~= nil and prev:type() == '::' or next ~= nil and next:type() == '::'
end

--- Whether the braces behind a path in a macro call are a block, `at` being what stands before that path: those of
--- `if k == K::Open { x }` and `|| -> K { x }`, but not of `if let K { x } = k`.
local function opens_block(at, source)
  local assigned = false
  while at and not text(at, source):find('^[,;{]') and at:type() ~= '=>' do
    local word = text(at, source)
    if word == 'let' or word == 'for' then
      return assigned
    elseif word == '->' or word == 'if' or word == 'while' or word == 'match' or word == 'in' then
      return true
    end
    assigned, at = assigned or word == '=', at:prev_sibling()
  end
  return false
end

--- Rule for the name behind a `.`: a method when it is called (`x.f()`), else a field, which may have the name of a method.
---@param called boolean
---@param recv string?
---@return tsl.RefRule
local function dot_member(called, recv)
  return { member = true, recv = recv, ns = not called and 'field' or nil }
end

--- What `node`, directly in the braces `tree` of a macro call, is as the field of a struct literal or pattern:
--- `x` in `S { x: 1 }` or `S { x }`. nil when it is none.
---@return tsl.RefRule?
local function literal_field(node, tree, source)
  local before, after = node:prev_sibling(), node:next_sibling()
  before, after = before and before:type(), after and after:type()
  if
    tree:child(0):type() ~= '{'
    or before ~= '{' and before ~= ','
    or after ~= ':' and after ~= ',' and after ~= '}'
  then
    return nil
  end
  local path, at = '', tree:prev_sibling()
  while
    at
    and (at:type() == '::' or path:find('^:') or path == '')
    and text(at, source):find('^[%w_:]+$')
  do
    path, at = text(at, source) .. path, at:prev_sibling()
  end
  if after ~= ':' then
    local name = path:match('%f[%w_]%u%w*$')
    local literal = name and (#name == 1 or name:find('%l')) and text(node, source):find('^[%l_]') -- not `MAX { x }`, `enum E { A }`
    return literal
        and not opens_block(at, source)
        and { short = true, key = literal_type(tree, source, path) }
      or nil
  end
  local recv = literal_type(tree, source, path)
  return { member = true, recv = recv or '', loose = not recv, ns = 'field' } -- `json!({ x: 1 })`, `S<T> { x: 1 }`
end

--- The text of a string in the arguments of a macro with blanks around the variables it captures: `x`
--- and `w` in `"{x:>w$}"`.
---@return string, table<string, true>? given the names of arguments: `y` in `println!("{x} {y}", y = 1)`
local function captured(node, str, source)
  if not str:find('{[%a_\128-\255]') and not str:find('$', 1, true) then
    return '' -- by far the most common
  end
  local args = node:parent()
  local after = format_after(args, source)
  if not after then
    return ''
  end
  local given, commas, format = {}, 0, nil
  for child in args:iter_children() do
    local ctype = child:type()
    if ctype == ',' then
      commas = commas + 1
    elseif format and ctype == 'identifier' and names_argument(child) then
      given[text(child, source)] = true -- `println!("{x}", x = 1)`, not the field of `info!(x = 1, "{x}")`
    elseif not format and commas >= after and ctype:find('string_literal$') then
      local prev, next = child:prev_sibling(), child:next_sibling()
      format = prev and prev:type():find('^[,(%[{]$') and next and next:type():find('^[,)%]}]$')
      if format and not child:equal(node) then
        return ''
      end
    end
  end
  if not format then
    return ''
  end
  local function blank(s)
    return (' '):rep(#s)
  end
  if node:type() == 'string_literal' then
    str = str
      :gsub('\\.', function(escape)
        return escape == '\\u' and escape or blank(escape)
      end)
      :gsub('\\u%b{}', blank)
  end
  local out, size = {}, 0
  local function add(at, name)
    if not given[name] then
      out[#out + 1] = (' '):rep(at - 1 - size) .. name
      size = at - 1 + #name
    end
  end
  for at, arg, spec_at, spec in str:gsub('{{', blank):gmatch('{()([^{}:]*)()([^{}]*)}') do
    local name = arg:match('^([%a_\128-\255][%w_\128-\255]*)%s*$')
    if name then
      add(at, name)
    end
    for from, count in spec:gmatch('()([%a_\128-\255][%w_\128-\255]*)%$') do
      add(spec_at + from - 1, count)
    end
  end
  return table.concat(out), given
end

--- `(#use-path! @path)`: the path as it is written at the top of the file, with what stands in front of
--- the `use` lists around it, and without the `super` that only leaves an inline module.
vim.treesitter.query.add_directive('use-path!', function(match, _, source, pred, metadata)
  local node = match[pred[2]][1]
  local path, up = text(node, source), node:parent()
  while up do
    local ptype = up:type()
    local prefix = ptype == 'use_list' and up:parent():field('path')[1]
    if prefix then
      path = text(prefix, source) .. '::' .. path
    elseif ptype == 'mod_item' then
      path = path:gsub('^super', 'self'):gsub('^self::super', 'super')
    end
    up = up:parent()
  end
  path = path:gsub('::%*$', '')
  -- `use Enum::A`: a type, not a crate or a file
  metadata[pred[2]] = { text = path:find('^%u') and 'self::' .. path or path }
end, { force = true })

-- What may stand in a macro call for its content to be read as items.
local ITEMS = langs.set(
  'associated_type attribute_item block_comment const_item empty_statement enum_item extern_crate_declaration foreign_mod_item function_item'
    .. ' function_signature_item impl_item inner_attribute_item line_comment macro_definition macro_invocation mod_item static_item struct_item trait_item'
    .. ' type_item union_item use_declaration'
)

--- The braces, not empty, of the macro calls that stand in a file or in the body of an item. Found by the text:
--- to go through all nodes takes long in a file with thousands of comments.
---@param root TSNode
---@param code string
---@return TSNode[]
local function item_calls(root, code)
  local out, row, line = {}, 0, 1
  for at in code:gmatch('!%s*(){') do
    local above = code:sub(line, at):match('^.*\n')
    if above then
      row, line = row + select(2, above:gsub('\n', '')), line + #above
    end
    local args = root:named_descendant_for_range(row, at - line, row, at - line + 1)
    local call = args and args:type() == 'token_tree' and args:child_count() > 2 and args:parent()
    local list = call and call:type() == 'macro_invocation' and call:parent()
    if list and (list:type() == 'declaration_list' or list:equal(root)) then
      out[#out + 1] = args
    end
  end
  return out
end

--- Whether the parser could read all of `node` but what is in the bodies of functions, where somebody may be typing.
local function readable(node)
  if not node:has_error() then
    return true
  elseif node:type() == 'ERROR' or node:missing() then
    return false
  end
  local body = node:type() == 'function_item' and node:field('body')[1]
  return vim.iter(node:iter_children()):all(function(child)
    return body and child:equal(body) or readable(child)
  end)
end

local function only_items(code)
  return vim
    .iter(vim.treesitter.get_string_parser(code, 'rust'):parse()[1]:root():iter_children())
    :all(function(node)
      local call = node:type() == 'expression_statement'
        and node:child(0):type() == 'macro_invocation' -- `m!(x);`
      return (call or ITEMS[node:type()] ~= nil) and readable(node)
    end)
end

local last = { sound = {} } -- the last answer of `open_calls`: most files are asked for several times, and while typing

--- The tree of a file in which `cfg! { fn f() {} }`, a macro call that holds nothing but items, is read like
--- `cfg!{}  fn f() {}  `, so that they are items of what is around the call. Every byte keeps its place.
-- ponytail: `foo!{` without a blank on either side of the brace is left as it is
---@param own TSNode
---@param text string
---@return TSNode
local function open_calls(own, text)
  if not text:find('!%s*{') or last.text == text and last.own:id() == own:id() then
    return last.text == text and last.root or own
  end
  local root, code, sound, more = own, text, {}, true
  while more do -- once more for a call in a call
    local parts, done, tree = {}, 0, root:tree()
    more = false
    for _, args in ipairs(item_calls(root, code)) do
      local row, col, from, end_row, end_col, to = args:range(true)
      local close = code:find('^[ \t]', from) and from + 1 or code:match('^%s-()[ \t]', from + 2)
      local inside = code:sub(from + 2, to - 1)
      if sound[inside] == nil then
        sound[inside] = last.sound[inside] == nil and only_items(inside)
          or last.sound[inside]
          or false
      end
      if close and sound[inside] then
        local lead = close == from + 1 and 1 or 0
        local open = from + 1 - lead
        vim.list_extend(
          parts,
          {
            code:sub(done + 1, open - 1),
            '{',
            code:sub(open + 1, close - 1),
            '}',
            code:sub(close + 1, to - 1),
            ' ',
          }
        )
        done, more = to, more or inside:find('!%s*{') ~= nil
        tree = tree:edit(from - lead, to, to, row, col - lead, end_row, end_col, end_row, end_col)
      end
    end
    if done > 0 then
      code = table.concat(parts) .. code:sub(done + 1)
      local parser = vim._create_ts_parser('rust')
      parser:set_included_ranges(tree:included_ranges(true))
      root = parser:parse(tree, code, true):root()
    end
  end
  last = { own = own, text = text, root = root, sound = sound }
  return root
end

---@type tsl.Pack
return {
  tree = open_calls,
  query = [[
    ; items with generics or parameters the stock query leaves at file level
    [(trait_item) (union_item) (type_item) (mod_item) (function_signature_item) (function_type)] @local.scope
    ; the body, not the item, is the member scope: `impl<T>` parameters stay lexical
    (impl_item body: (declaration_list) @local.scope)
    (trait_item body: (declaration_list) @local.scope)

    (static_item name: (identifier) @local.definition.var)
    (type_item name: (type_identifier) @local.definition.type)
    (union_item name: (type_identifier) @local.definition.type)
    (trait_item name: (type_identifier) @local.definition.interface)
    (associated_type name: (type_identifier) @local.definition.type)
    (function_signature_item name: (identifier) @local.definition.function)
    (type_parameter name: (type_identifier) @local.definition.parameter)
    (const_parameter name: (identifier) @local.definition.parameter)
    (lifetime_parameter (lifetime (identifier) @local.definition.parameter))
    (loop_expression (label (identifier) @local.definition.label))
    (for_expression (label (identifier) @local.definition.label))
    (while_expression (label (identifier) @local.definition.label))
    (block (label (identifier) @local.definition.label))

    ; pattern bindings
    (field_pattern name: (shorthand_field_identifier) @local.definition.var)
    (field_pattern pattern: (identifier) @local.definition.var)
    (slice_pattern (identifier) @local.definition.var)
    (reference_pattern (identifier) @local.definition.var)
    (ref_pattern (identifier) @local.definition.var)
    (mut_pattern (identifier) @local.definition.var)
    (captured_pattern . (identifier) @local.definition.var)
    (match_pattern . (identifier) @local.definition.var)
    (or_pattern (identifier) @local.definition.var)
    ; `use a::{b::c}` binds `c`
    (use_list (scoped_identifier name: (identifier) @local.definition.import))
    (extern_crate_declaration alias: (identifier) @local.definition.import)

    ; `println!("{x}")`
    (token_tree [(string_literal) (raw_string_literal)] @local.references)
  ]],
  words = captured,
  -- the path is the one in front of the name: `use a::b` is `use a::{b}`, and `b` may be a file, an
  -- item of `a`, or both
  imports = [[
    ((scoped_identifier path: (_) @import.path name: (identifier) @import.name) @_use
      (#has-parent? @_use use_declaration use_list) (#use-path! @import.path))
    ((use_as_clause path: (scoped_identifier path: (_) @import.path name: (identifier) @import.item) alias: (identifier) @import.name)
      (#use-path! @import.path))
    ((scoped_use_list path: (_) @import.path list: (use_list [
      (identifier) @import.name
      (use_as_clause path: (identifier) @import.item alias: (identifier) @import.name)
      (use_as_clause path: (self) alias: (identifier) @import.alias)
    ])) (#use-path! @import.path))
    (use_declaration argument: (use_list [
      (identifier) @import.path @import.name
      (use_as_clause path: (identifier) @import.path alias: (identifier) @import.alias)
    ]))
    ; `use a::b::{self}` binds `b`
    ((scoped_use_list path: [
      (identifier) @import.path @import.name
      (scoped_identifier name: (identifier) @import.name) @import.path
    ] list: (use_list (self))) (#use-path! @import.path))
    (use_declaration argument: (identifier) @import.path @import.name)
    (use_declaration argument: (use_as_clause path: (identifier) @import.path alias: (identifier) @import.alias))
    ((use_wildcard (_) @import.path) (#use-path! @import.path))
    ((use_list (use_wildcard . "*") @import.path) (#use-path! @import.path)) ; `use a::{self, *}`
    (mod_item name: (identifier) @import.path @import.name !body)
    (extern_crate_declaration name: (identifier) @import.path @import.name !alias)
    (extern_crate_declaration name: (identifier) @import.path alias: (identifier) @import.alias)
  ]],
  -- a binding is visible after its `let` statement / `if let` condition
  ordered = { let_declaration = true, let_condition = true },
  member_scopes = { declaration_list = 'member', mod_item = 'both' },
  -- `module::name` reaches a top-level item of module.rs; items of two files are never one symbol
  qualified = true,
  -- methods of what is in most programs: Option, Result, Vec, slices, strings, iterators, maps, numbers, cells, atomics,
  -- paths, durations. Left out: what types of a project often have as well (`next`, `poll`, `lock`, `send`, `insert`, `remove`)
  builtin_methods = langs.set(
    'abs all and_then any append as_bytes as_deref as_deref_mut as_millis as_mut as_mut_ptr as_mut_slice as_nanos as_ptr as_ref'
      .. ' as_secs as_slice as_str binary_search borrow borrow_mut capacity ceil chain chars checked_add checked_div checked_mul'
      .. ' checked_sub chunks clear clone cloned cmp collect compare_exchange compare_exchange_weak components concat contains contains_key'
      .. ' copied copy_from_slice count dedup downcast downcast_mut downcast_ref drain elapsed ends_with entry enumerate eq err exists'
      .. ' expect expect_err extend extend_from_slice fetch_add fetch_and fetch_or fetch_sub file_name filter filter_map find find_map'
      .. ' first flat_map flatten floor fold for_each get get_or_init get_or_insert_with hash inspect into into_boxed_slice into_iter'
      .. ' into_owned into_string is_dir is_empty is_err is_file is_none is_none_or is_ok is_ok_and is_some is_some_and iter iter_mut join'
      .. ' keys last len lines load map map_err map_or map_or_else map_while max max_by_key min min_by_key ok ok_or ok_or_else or_default'
      .. ' or_else or_insert or_insert_with parse partial_cmp partition path peekable pop pop_front position product push push_back'
      .. ' push_front push_str reduce repeat replace resize retain rev rposition saturating_add saturating_mul saturating_sub scan skip'
      .. ' skip_while sort sort_by sort_by_key sort_unstable splice split_at split_once split_whitespace starts_with step_by store'
      .. ' strip_prefix strip_suffix sum swap swap_remove take take_while then_some to_owned to_path_buf to_string to_vec transpose trim'
      .. ' trim_end trim_start truncate try_from try_into unwrap unwrap_err unwrap_or unwrap_or_default unwrap_or_else unzip values'
      .. ' values_mut wake_by_ref will_wake windows with_capacity wrapping_add wrapping_sub zip'
  ),
  keywords = KEYWORDS,

  -- the type or trait around `Self`
  stands_for = function(node, bufnr)
    local item = node and text(node, bufnr) == 'Self' and node or nil
    while item and not SELF[item:type()] do
      item = item:parent()
    end
    local name = item and item:field(SELF[item:type()])[1]
    local inner = name
    while inner do -- `A` of `m::A<T>`, `&A`
      name, inner =
        inner, inner:field('name')[1] or inner:field('type')[1] or inner:field('trait')[1]
    end
    return name and { name:start() }
  end,

  def = function(node, kind, name, source)
    local parent = langs.parent(node)
    local ptype = parent:type()
    local rule = {}
    local binder = parent -- what the pattern around a binding belongs to
    while kind == 'var' and binder:type():find('_pattern$') do
      binder = binder:parent()
    end
    local btype = binder:type()
    local irrefutable = btype == 'let_declaration' and not binder:field('alternative')[1]
      or btype == 'parameter'
      or btype == 'closure_parameters'
      or btype == 'for_expression'
    if
      ptype == 'tuple_struct_pattern' and is_field(node, 'type')
      or ptype == 'match_pattern' and is_field(node, 'condition') -- `_ if ok => 1`
      or kind == 'var'
        and (ptype == 'scoped_identifier' or CONST_PATTERN[ptype] and not irrefutable and name:find(
          '^%u'
        ))
    then
      return false -- `Some(x)`, `if let a::B = x`, `(None, x)`: the queries take these for bindings
    elseif ptype == 'label' or ptype == 'lifetime' then
      return { ns = ptype, private = true }
    elseif kind == 'parameter' then
      return { private = true } -- private: only at file level when the parser lost the item around it
    elseif ptype == 'macro_definition' then
      return { ns = 'macro' }
    elseif ptype == 'enum_variant' then
      return { member = true }
    elseif ptype == 'field_declaration' then
      return { ns = 'field' }
    elseif ptype == 'mod_item' then
      if not parent:field('body')[1] then
        return { kind = 'import', scope = 'parent', member = false, ns = 'mod' } -- `mod name;` stands for name.rs
      end
      rule.ns = 'mod'
    elseif kind == 'import' then
      if
        ptype == 'extern_crate_declaration'
        and is_field(node, 'name')
        and parent:field('alias')[1]
      then
        return false -- `extern crate a as b` binds `b`
      end
      -- `use super::x;` in an inline module: the item of this file itself, visible there anyway
      local path = ptype == 'scoped_identifier' and parent:field('path')[1]
        or ptype == 'use_list' and parent:parent():field('path')[1]
      path = path and text(path, source)
      if path and path:find('super', 1, true) and relative(node, path, source) then
        return false
      end
      return { member = false } -- inside an inline `mod`: visible there, not an item of it
    elseif kind == 'var' then
      local key = node:type() == 'shorthand_field_identifier'
          and literal_type(parent:parent(), source)
        or nil -- `S { x }`
      if btype == 'let_condition' and binder:parent():type() == 'if_expression' then
        -- plain `if let`: bound in the block, so neither the scrutinee nor `else` sees it
        return {
          scope = binder:parent():field('consequence')[1],
          ordered = false,
          private = true,
          key = key,
        }
      end
      -- parameters, match arms and items are visible in their whole scope; a `for` pattern from
      -- the loop body on, a `let` after itself
      local body = btype == 'for_expression' and binder:field('body')[1]
      rule = {
        ordered = btype == 'let_declaration'
          or btype == 'let_condition'
          or btype == 'for_expression',
        from = body and select(3, body:start()) or nil,
        private = btype ~= 'const_item' and btype ~= 'static_item',
        key = key,
      }
    elseif ptype == 'function_signature_item' then
      rule.decl = true
    end
    -- an item of an `impl`/`trait` body belongs to the type or trait: the body has no name
    local list = parent:parent()
    if list and list:type() == 'declaration_list' then
      rule.recv = owner(list, source)
    end
    -- items reach other files through `use` or a path only: a `Result` nothing binds is the one of std.
    -- (a macro is the exception, `#[macro_export]` and `#[macro_use]` need no `use`)
    rule.module = true
    return rule
  end,

  literal = function(body, source)
    local name = body:type() == 'field_initializer_list' and body:parent():field('name')[1]
    local path = name and text(name, source):gsub('%s*:*<.*', '') or ''
    if path == 'Self' then
      return self_type(body, source)
    end
    -- ponytail: not `E::A { }`: the fields of all variants belong to the enum
    return path ~= '' and not path:find('%u[%w_]*::[%w_]+$') and path:gsub('%s*::%s*', '.') or nil
  end,

  ref = function(node, name, source)
    if langs.is_keyword({ keywords = KEYWORDS }, name) or name == '_' then
      return false -- `Self`, `'static`, keywords inside macro arguments
    end
    local parent = langs.parent(node)
    local ptype = parent:type()
    local top = parent
    while UP[top:type()] do
      top = top:parent()
    end
    if
      top:type() == 'attribute'
      and not (ptype == 'token_tree' and in_a_path(node) and not LINTS[text(top:child(0), source)])
    then
      return false -- `#[cfg(test)]`, `#[test]` never name an item of the file, unlike `#[serde(with = a::b)]`
    elseif ptype == 'scoped_identifier' or ptype == 'scoped_type_identifier' then
      if is_field(node, 'name') then
        local path = parent:field('path')[1]
        path = path and text(path, source) or ''
        if parent:parent():type() == 'macro_invocation' then -- `crate::m!()`, `other_crate::m!()`
          return only_keywords(path) and { ns = 'macro' }
            or { ns = 'macro', member = true, recv = path:match('[%w_]+$') }
        end
        return in_path(
          node,
          source,
          relative(node, path, source)
            or {
              member = true,
              recv = path == 'Self' and self_type(node, source) or path:match('[%w_]+$'),
            }
        )
      end
    elseif ptype == 'field_expression' and is_field(node, 'field') then
      local value = parent:field('value')[1]
      local around = parent:parent()
      local called = around:type() == 'call_expression' and is_field(parent, 'function')
        or around:type() == 'generic_function'
      return dot_member(
        called,
        value:type() == 'self' and self_type(node, source) or dot_receiver(value, source)
      )
    elseif ptype == 'field_initializer' and is_field(node, 'field') then
      return { member = true, recv = literal_type(parent:parent():parent(), source), ns = 'field' }
    elseif ptype == 'shorthand_field_initializer' then
      return { key = literal_type(parent:parent():parent(), source) }
    elseif ptype == 'field_pattern' and is_field(node, 'name') then
      return { member = true, recv = literal_type(parent:parent(), source), ns = 'field' }
    elseif ptype == 'extern_crate_declaration' then
      return { ns = 'mod' } -- never an item of this file
    elseif ptype == 'type_binding' then
      return is_field(node, 'name') and { member = true } or nil -- `Iterator<Item = T>`
    elseif ptype == 'label' or ptype == 'lifetime' then
      return { ns = ptype }
    elseif ptype == 'macro_invocation' then
      return is_field(node, 'macro') and { ns = 'macro' } or nil
    elseif ptype == 'token_tree' then
      local prev, next = node:prev_sibling(), node:next_sibling()
      local sep, after = prev and prev:type(), next and next:type()
      if sep == '.' then
        -- `println!("{}", v.len())`
        local recv = prev:prev_sibling()
        local called = after == 'token_tree' and next:child(0):type() == '(' or after == '::'
        return dot_member(
          called,
          recv and recv:type() == 'self' and self_type(node, source) or dot_receiver(recv, source)
        )
      elseif sep == '::' then
        local recv, path = prev:prev_sibling(), ''
        while prev and (prev:type() == '::' or only_keywords(text(prev, source))) do
          path, prev = text(prev, source) .. path, prev:prev_sibling()
        end
        if after == '!' and only_keywords(path) then
          return { ns = 'macro' }
        end
        local rule = relative(node, path, source)
          or {
            member = true,
            recv = recv and text(recv, source) == 'Self' and self_type(node, source) or nil,
          }
        rule.ns = after == '!' and 'macro' or nil
        local beyond = after == '::' and next:next_sibling()
        if beyond and beyond:type() ~= '<' then -- (`L::go::<u8>()`)
          rule.ns, rule.fallback = 'mod', not rule.member or not name:find('^%l')
        end
        return rule
      elseif after == '::' then
        return { ns = 'mod', fallback = true }
      elseif names_argument(node) and format_after(parent, source) then
        return false -- `x` of `println!("{x}", x = y)`
      end
      local field = literal_field(node, parent, source)
      if field then
        return field
      end
      -- ponytail: no `fallback`: it would bind `vec![]` to a local `vec`, not only to an import
      return after == '!' and { ns = 'macro' } or nil -- `m!(inner!(x))`
    end
    -- first name of an element of `use a::{b as c, d::e}`: `b` and `d` live in `a`, not in this file
    local prefix = top:type() == 'use_list' and top:parent():field('path')[1]
    if prefix then
      prefix = text(prefix, source)
      return in_path(
        node,
        source,
        relative(node, prefix, source) or { member = true, recv = prefix:match('[%w_]+$') }
      )
    end
    return in_path(node, source)
  end,
}
