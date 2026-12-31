local langs = require('nvim-treesitter-locals.lang')
local is_field = langs.is_field

local CONTAINERS = {
  struct_declaration = 'both',
  enum_declaration = 'both',
  union_declaration = 'both',
  opaque_declaration = 'both',
}

local text = vim.treesitter.get_node_text

--- Whether `value` is `@This()`.
local function is_this(value, source)
  return value ~= nil and value:type() == 'builtin_function' and text(value, source) == '@This()'
end

local last = {} ---@type { root: TSNode?, alias: string?, all: table<string, true>? } the tree `file_alias` read last, and what it found

--- Name bound to the file itself, `L` in `const L = @This();` at the top level, the first one, and all of them.
-- Asked for every top-level function and field, so the scan is remembered. The root is kept, not its
-- id: a freed tree can leave its id to the next one.
local function file_alias(root, source)
  if last.root and last.root:equal(root) then
    return last.alias, last.all
  end
  last = { root = root, all = {} }
  for child in root:iter_children() do
    if child:type() == 'variable_declaration' then
      local value = child:named_child(child:named_child_count() - 1)
      if is_this(value, source) then
        local name = text(child:named_child(0), source)
        last.alias, last.all[name] = last.alias or name, true
      end
    end
  end
  return last.alias, last.all
end

--- Name members declared by `decl` are reached through: `S` for `const S = struct {...};` and for
--- `fn S(comptime T: type) type { return struct {...}; }`, the alias of the file at the top level.
--- '' without one: the core would take the keyword before the name (`pub`) for a receiver.
local function owner(decl, source)
  local node = decl:parent()
  if not node:parent() then
    return file_alias(node, source) or ''
  end
  while node do
    local ntype = node:type()
    local name = ntype == 'variable_declaration' and node:named_child(0)
      or (ntype == 'function_declaration' or ntype == 'container_field') and node:field('name')[1]
    if name and name:type() == 'identifier' then
      return text(name, source)
    end
    node = node:parent()
  end
  return ''
end

--- Whether top-level function `decl` is a method of the file: `fn f(l: *L)`, `fn f(s: @This())`.
--- The type decides, not the name `self`: `fn reset(self: *Foo)` is a plain function.
local function is_file_method(decl, source)
  if decl:parent():parent() then
    return false
  end
  for child in decl:iter_children() do
    if child:type() == 'parameters' then
      local param = child:named_child(0)
      local ptype = param and param:field('type')[1]
      while ptype and (ptype:type() == 'pointer_type' or ptype:type() == 'nullable_type') do
        ptype = ptype:named_child(ptype:named_child_count() - 1) -- `L` of `*align(4) const L`
      end
      local name = ptype and text(ptype, source)
      return name ~= nil
        and (name == '@This()' or select(2, file_alias(decl:parent(), source))[name] == true)
    end
  end
  return false
end

---@type tsl.Pack
return {
  query = [[
    [(union_declaration) (opaque_declaration) (function_signature) (switch_case) (catch_expression)
     (errdefer_statement) (else_clause) (labeled_statement) (labeled_type_expression)
     (if_expression) (for_expression) (while_expression) (switch_expression)] @local.scope

    (error_set_declaration (identifier) @local.definition.field)
    (variable_declaration (identifier) @local.definition.import
      [(builtin_function (builtin_identifier) @_f)
       (field_expression object: (builtin_function (builtin_identifier) @_f))]
      (#eq? @_f "@import"))
  ]],
  -- `const x = @import("x.zig");`, `const T = @import("m.zig").T;` (also `const U = ...T;`).
  -- An import used in place (`@import("m.zig").f()`, `_ = @import("m.zig");`) goes by its own
  -- text, see `ref`.
  imports = [[
    (variable_declaration (identifier) @import.alias
      [(builtin_function (builtin_identifier) @_f (arguments . (string (string_content) @import.path)))
       (field_expression
         object: (builtin_function (builtin_identifier) @_f (arguments . (string (string_content) @import.path)))
         member: (identifier) @import.item)]
      (#eq? @_f "@import"))
    ((builtin_function (builtin_identifier) @_f (arguments . (string (string_content) @import.path))) @import.alias
      (#eq? @_f "@import") (#not-has-parent? @import.alias variable_declaration))
    ; `const T = m.T;`, where `m` is an import
    ; ponytail: at the top level only, where it cannot be a copy of a variable; not through two names (`m.sub.T`)
    (source_file (variable_declaration "const" . (identifier) @import.alias . "=" .
      (field_expression object: (identifier) @import.module member: (identifier) @import.item)) (#not-eq? @import.item ""))
    ; `const Self = @This();`: the file is that struct
    (source_file (variable_declaration (identifier) @export . (builtin_function (builtin_identifier) @_f)
      (#eq? @_f "@This")))
  ]],
  ordered = { variable_declaration = true },
  member_scopes = CONTAINERS,
  -- a signature with a name is the head of a function in unfinished code, parsed as a field or
  -- an initializer: its parameters must reach the statements after it
  scope = function(node)
    if node:type() == 'function_signature' and node:field('name')[1] then
      return false
    end
  end,
  qualified = true,
  this = '@This()',
  packages = true, -- `@import("std")`
  keywords = 'addrspace align allowzero and anyframe anytype asm break callconv catch comptime const continue defer else enum errdefer error export extern fn for if inline linksection noalias noinline nosuspend opaque or orelse packed pub resume return struct suspend switch test threadlocal try union unreachable var volatile while',

  def = function(node, kind, name, source)
    local parent = node:parent()
    local ptype = parent:type()
    if name == '_' then
      return false -- the discard (`_ = x;`, `|_, tag|`) is no name: the ref hook drops it
    elseif ptype == 'variable_declaration' then
      local kw = node:prev_sibling()
      if not kw or (kw:type() ~= 'const' and kw:type() ~= 'var') then
        return false -- `x = 1;` and the value of `const a = b;` are plain uses
      end
      local this = is_this(parent:named_child(parent:named_child_count() - 1), source)
      local rule = {
        private = not langs.has(parent, 'pub'),
        decl = langs.has(parent, 'extern'),
        range = parent,
        this = this,
      }
      if CONTAINERS[parent:parent():type()] then
        rule.recv = owner(parent, source)
        if rule.private and (kind == 'import' or this) then
          -- an alias used by bare name in its container, not a member that links with every other
          -- container's `Self`
          rule.member, rule.ordered = false, false
        end
      end
      return rule
    elseif ptype == 'function_declaration' then
      local rule = {
        private = not langs.has(parent, 'pub'),
        decl = not parent:field('body')[1],
        range = parent,
      }
      if is_file_method(parent, source) then
        rule.member, rule.lexical = true, true -- the file is a struct: called as `self.f()`
      end
      if rule.member or CONTAINERS[parent:parent():type()] then
        rule.recv = owner(parent, source)
      end
      return rule
    elseif ptype == 'container_field' then
      -- the stock query also defines the type
      return is_field(node, 'name')
        and { member = true, range = parent, recv = owner(parent, source) }
    elseif ptype == 'error_set_declaration' then
      return { member = true, recv = owner(parent, source) }
    elseif ptype == 'parameter' then
      -- private, ordered: at the top level while its function is unfinished (see `scope`), where
      -- it shadows a top-level name instead of merging with it
      return { private = true, ordered = true, range = parent }
    elseif ptype == 'payload' then
      -- `const v = if (opt) |x| x else 0;`: visible inside the declaration
      return { ordered = false, private = true }
    elseif ptype == 'block_label' then
      return { ns = 'label', kind = 'label' }
    end
  end,

  ref = function(node, name, source)
    local parent = node:parent()
    local ptype = parent:type()
    if name == '_' then
      return false
    elseif ptype == 'field_expression' then
      if not is_field(node, 'member') then
        return nil
      end
      local rule = { member = true } -- `a.b`, `.b`
      local object = parent:field('object')[1]
      local otype = object and object:type()
      local whole = not object and parent
      while whole do -- `const a: T = try .init(x);`
        local around = whole:parent()
        local wtype = around:type()
        if wtype == 'variable_declaration' then
          local type_node = around:field('type')[1]
          rule.recv = type_node and type_node:type() == 'identifier' and text(type_node, source)
            or nil
        end
        whole = (
          wtype == 'try_expression' or wtype == 'call_expression' and is_field(whole, 'function')
        ) and around
      end
      if otype == 'call_expression' then
        -- `List(u8).init`: a type function (capitalised by convention) names its container
        local callee = object:field('function')[1]
        local member = callee and callee:type() == 'field_expression' and callee:field('member')[1]
        -- ponytail: only `std` is known to lie outside the project; `ref` cannot see what other
        -- names at the head of a chain are bound to, the core would have to check that.
        if callee and not (member and vim.startswith(text(callee, source), 'std.')) then
          rule.recv = text(member or callee, source):match('^%u[%w_]*$')
        end
      elseif otype == 'builtin_function' then
        -- `@import("m.zig").Thing`: looked up in that file, imported under this very text
        local called = text(object, source)
        rule.recv = vim.startswith(called, '@import') and called or nil
      end
      return rule
    elseif ptype == 'error_type' then
      return { member = true } -- `error.Bad`
    elseif ptype == 'break_label' then
      return { ns = 'label' }
    elseif ptype == 'asm_output_item' or ptype == 'asm_input_item' then
      if not node:prev_named_sibling() then
        return false -- `[ret] "={r0}" (x)`: `ret` names an operand of the template
      end
    end
  end,
}
