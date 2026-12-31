-- nvim --clean -l scripts/build-parsers.test.lua DIR PLATFORM
-- Loads every parser of this platform and parses a snippet that needs its scanner, where it has one.
local dir, platform = arg[1], arg[2]
local snippets = {
  cpp = 'template <class T> struct A { T x; };\nauto s = R"d(raw)d";\n',
  go = 'package main\n\nfunc main() { x := `raw`; println(x) }\n',
  java = 'class A { int f(int x) { return x + 1; } }\n',
  javascript = 'const f = (x) => `a${x}b`\nlet y = 1\n',
  python = 'def f(x):\n    if x:\n        return f"a{x}b"\n',
  rust = 'fn main() { let s = r#"raw"#; /* a /* b */ */ }\n',
  tsx = 'const a = (p: P) => <div id="x">text {p.y}</div>\n',
  typescript = 'function f<T>(x: T): string { return `a${x}b` }\n',
  zig = 'const std = @import("std");\npub fn main() void {}\n',
}
local lock =
  vim.json.decode(table.concat(vim.fn.readfile('lua/nvim-treesitter-locals/parsers.json'), '\n'))
for lang in vim.spairs(lock.parsers) do
  local path = ('%s/%s-%s.so'):format(dir, lang, platform)
  assert(vim.treesitter.language.add(lang, { path = path }))
  local root = vim.treesitter.get_string_parser(snippets[lang], lang):parse()[1]:root()
  assert(not root:has_error() and root:named_child_count() > 0, lang .. ': ' .. root:sexpr())
  print('ok ' .. lang)
end
