local locals = require('nvim-treesitter-locals.locals')
local langs = require('nvim-treesitter-locals.lang')

--- Analyze `src` and describe the symbol at (row, col): "vis defs | refs" with 0-based row:col.
local function sym(lang, src, row, col)
  local parser = vim.treesitter.get_string_parser(src, lang)
  local a = locals.analyze(parser:parse()[1]:root(), src, lang)
  local occ = a:at(row, col)
  if not occ then
    return nil
  end
  local function fmt(list)
    local out = {}
    for _, o in ipairs(list) do
      out[#out + 1] = o.row .. ':' .. o.col
    end
    return table.concat(out, ' ')
  end
  return occ.sym.vis .. ' ' .. fmt(occ.sym.defs) .. ' | ' .. fmt(occ.sym.refs)
end

describe('locals.analyze', function()
  it('keeps a shadowing inner variable out of the outer symbol', function()
    local src = 'id = 1\ndef f():\n    id = 2\n    return id\nprint(id)\n'
    assert.equals('export 0:0 | 4:6', sym('python', src, 0, 0))
    assert.equals('local 2:4 | 3:11', sym('python', src, 3, 11))
  end)

  it("does not resolve a name to another function's local", function()
    local src = 'def f():\n    len = 3\n    return len\n\ndef g(xs):\n    return len(xs)\n'
    assert.equals('extern  | 5:11', sym('python', src, 5, 11))
  end)

  it('finds call sites when starting from the function name', function()
    local src = 'local function helper(a)\n  return a\nend\nprint(helper(1))\nprint(helper(2))\n'
    assert.equals('file 0:15 | 3:6 4:6', sym('lua', src, 0, 15))
  end)

  it('binds by declaration order in declare-before-use languages', function()
    local src = 'local x = 1\ndo\n  local x = x + 1\n  print(x)\nend\nprint(x)\n'
    assert.equals('file 0:6 | 2:12 5:6', sym('lua', src, 2, 12))
    assert.equals('local 2:8 | 3:8', sym('lua', src, 3, 8))
  end)

  it('keeps fields apart from locals of the same name', function()
    local src = 'local uv = 1\nprint(vim.uv, uv)\n'
    assert.equals('file 0:6 | 1:14', sym('lua', src, 0, 6))
    assert.equals('member  | 1:10', sym('lua', src, 1, 10))
  end)

  it('treats assignment to an existing variable as a reference', function()
    local src = 'local n = 0\nlocal function inc()\n  n = n + 1\nend\nG = 1\nprint(G)\n'
    assert.equals('file 0:6 | 2:2 2:6', sym('lua', src, 2, 2))
    assert.equals('export 4:0 | 5:6', sym('lua', src, 5, 6))
  end)

  it('finds the same when it analyzes a tree again', function() -- as after `:w`
    local src = 'const api = {};\napi.get = function () {};\n'
    local tree = vim.treesitter.get_string_parser(src, 'javascript'):parse()[1]
    for _ = 1, 2 do
      assert.is_true(locals.analyze(tree:root(), src, 'javascript'):at(1, 4).def)
    end
  end)

  it('raises no error for unfinished code', function()
    for _, case in ipairs({
      { 'typescript', 'x = { a, b, [{ f(g(i > s(' },
      { 'rust', 'struct A {\n    e: f,\n<T> {\n}' },
      { 'cpp', '#ifdef J\nJ\nt{J,a=[](i{i j{e' },
      { 'cpp', '/#ifdef J#J\ntypedef enum{J,a=[](i{i j{e' },
      { 'cpp', 'namespace m {\n{\nstruct P {\n  P(T    a) : x(a), y(std::move(b)), z(std::move(' },
    }) do
      local lang, src = unpack(case)
      assert.is_table(
        locals.analyze(vim.treesitter.get_string_parser(src, lang):parse()[1]:root(), src, lang)
      )
    end
  end)
end)

-- Language packs: { language, behaviour, source, row, col, expected symbol at that position }.
local CASES = {
  {
    'c',
    'local variable is not the struct field of the same name',
    'struct S { int count; };\nvoid f(struct S *s) {\n  int count = 0;\n  s->count = count;\n}\n',
    2,
    6,
    'local 2:6 | 3:13',
  },
  {
    'c',
    'goto resolves to the label, not the variable of the same name',
    'void f(void) {\n  int out = 0;\n  goto out;\nout:\n  return;\n}\n',
    2,
    7,
    'local 3:0 | 2:7',
  },
  {
    'c',
    'prototype parameter does not capture the global of the same name',
    'int add(int a, int b);\nint a;\nint g(void) { return a; }\n',
    2,
    21,
    'export 1:4 | 2:21',
  },
  {
    'c',
    'global variable is not the struct tag of the same name',
    'struct config { int v; };\nstruct config config;\nint g(void) { return config.v; }\n',
    2,
    21,
    'export 1:14 | 2:21',
  },
  {
    'c',
    'prototype inside a function body is the global function, not a local',
    'void g(void) {\n  int helper(int m);\n  helper(1);\n}\nint helper(int m) { return m; }\n',
    2,
    2,
    'export 1:6 4:4 | 2:2',
  },
  {
    'c',
    'prototype behind a `case` is the global function too',
    'void g(int n) {\n  switch (n) {\n  case 1:\n    int helper(int m);\n    helper(n);\n  }\n}\nint helper(int m) { return m; }\n',
    4,
    4,
    'export 3:8 7:4 | 4:4',
  },
  {
    'c',
    'function after one whose end the parser misses belongs to the file',
    'int first(int n) {\n  if (n) {\n    show("t", BOLD("%s") " to " BOLD("%s") "  %s", n);\n  }\n  if (n) {\n  }\n  if (n) goto out;\nout:\n  return n;\n}\nstatic int next(int n) {\n  if (n) goto out;\nout:\n  return n;\n}\nstatic int count;\nint last(int n) {\n  int inner(int m) { return next(m); }\n  return inner(count);\n}\n',
    10,
    11,
    'file 10:11 | 17:28',
  },
  {
    'c',
    'so does a variable there',
    'int first(int n) {\n  if (n) {\n    show("t", BOLD("%s") " to " BOLD("%s") "  %s", n);\n  }\n  if (n) {\n  }\n  if (n) goto out;\nout:\n  return n;\n}\nstatic int next(int n) {\n  if (n) goto out;\nout:\n  return n;\n}\nstatic int count;\nint last(int n) {\n  int inner(int m) { return next(m); }\n  return inner(count);\n}\n',
    15,
    11,
    'file 15:11 | 18:15',
  },
  {
    'c',
    'and a label belongs to its own function',
    'int first(int n) {\n  if (n) {\n    show("t", BOLD("%s") " to " BOLD("%s") "  %s", n);\n  }\n  if (n) {\n  }\n  if (n) goto out;\nout:\n  return n;\n}\nstatic int next(int n) {\n  if (n) goto out;\nout:\n  return n;\n}\nstatic int count;\nint last(int n) {\n  int inner(int m) { return next(m); }\n  return inner(count);\n}\n',
    11,
    14,
    'local 12:0 | 11:14',
  },
  {
    'c',
    'so do the types above it, in an `#if` too',
    'int first(int n) {\n  show(n;\n  if (n) {\n}\nstruct point { int x; };\n#if N > 1\nint next(struct point *p) { return p->x; }\n#endif\nstruct point last;\n',
    8,
    7,
    'export 4:7 | 6:16 8:7',
  },
  {
    'c',
    'a block behind a macro is no function that ends the one it is in',
    'int first(int n) {\nint sum = 0;\nn = (n;\neach(n) {\n}\nreturn sum;\n}\n',
    5,
    7,
    'local 1:4 | 5:7',
  },
  {
    'cpp',
    'function does not end the namespace behind a macro that it is in',
    'API_BEGIN\nnamespace widget_colors {\nenum mode { ON };\nnamespace inner {}\nint use(int n) { n = (n; }\nint next(mode m) { return m; }\n}\n',
    5,
    9,
    'member 2:5 | 5:9',
  },
  {
    'cpp',
    'a parameter stays one where a macro stands behind the struct that is returned',
    'struct point API make(int len) { return at(len); }\nint len;\nint q = len;\n',
    0,
    26,
    'local 0:26 | 0:43',
  },
  {
    'cpp',
    'function after one whose end the parser misses belongs to its namespace',
    'namespace app {\ntemplate <class T>\nint first(T n) {\n  auto f = [](int q) { return q; };\n  if (n) {\n    show(RED("a") "b" RED("c"));\n  }\n  return n;\n}\nint later(int a);\nint A::run() { return later(1); }\nint last() { return later(2); }\n}\n',
    9,
    4,
    'member 9:4 | 10:22 11:20',
  },
  {
    'cpp',
    'constructor parameter is not the member it initializes',
    'struct A {\n  int w;\n  A(int w) : w(w) {}\n  int area() { return w; }\n  int twice() { return area() * 2; }\n  ~A();\n};\nA a(1);\n',
    2,
    8,
    'local 2:8 | 2:15',
  },
  {
    'cpp',
    'local is not the qualified name std::move',
    'void f() { int move = 1; std::move(move); }\n',
    0,
    15,
    'local 0:15 | 0:35',
  },
  {
    'cpp',
    'parameter of an out-of-line method is visible in its body',
    'struct A { void f(int x); int v; static int count; };\nvoid A::f(int x) { use(x); }\nint A::count = 0;\nint count;\nA::~A() {}\n',
    1,
    23,
    'local 1:14 | 1:23',
  },
  {
    'cpp',
    'local object built with constructor arguments is an ordered local variable, not a function declaration',
    'void g(int n) {\n  use(s);\n  std::string s(n);\n  s.size();\n}\nint s;\n',
    3,
    2,
    'local 2:14 | 3:2',
  },
  {
    'cpp',
    'namespace alias defines the alias and does not define std',
    'namespace fs = std::filesystem;\nfs::path p;\nstd::string s;\n',
    0,
    15,
    'extern  | 0:15 2:0',
  },
  {
    'python',
    'attribute and keyword argument are not the parameter of the same name',
    'class A:\n    def run(self, value):\n        self.value = value\n        return helper(value=value)\n',
    1,
    18,
    'local 1:18 | 2:21 3:28',
  },
  {
    'python',
    'class field is invisible inside a method (bare name resolves to the module variable)',
    'x = 0\nclass A:\n    x = 1\n    y = x\n    def m(self):\n        return x\n',
    5,
    15,
    'export 0:0 | 5:15',
  },
  {
    'python',
    'assignments nested deep under `global` (if/for/try/with/except) bind the module variable, not a new local',
    'cache = None\ndef get():\n    global cache\n    if cache is None:\n        for c in cands:\n            try:\n                with open(c) as f:\n                    cache = f\n            except OSError:\n                cache = 0\n    return cache\n',
    7,
    20,
    'export 0:0 7:20 9:16 | 2:11 3:7 10:11',
  },
  {
    'python',
    'default parameter value is a reference to the outer name, not a parameter',
    'DEFAULT = 1\ndef f(a=DEFAULT, b: int = DEFAULT):\n    return a\n',
    0,
    0,
    'export 0:0 | 1:8 1:26',
  },
  {
    'python',
    'typed **kwargs is a parameter, not a free name',
    'def f(*args: int, **kwargs: str):\n    return args, kwargs\n',
    1,
    17,
    'local 0:20 | 1:17',
  },
  {
    'javascript',
    'constructor parameter is not the this.name field of the same name',
    'class A {\n  constructor(name) { this.name = name; }\n  size() { const size = 2; return this.size() + size + this.name; }\n}\n',
    1,
    14,
    'local 1:14 | 1:34',
  },
  {
    'javascript',
    'bare name in a method of an object literal is not the method',
    "import { run } from './m';\nconst api = {\n  run(a) { return run(a); },\n};\n",
    2,
    18,
    'extern 0:9 | 2:18',
  },
  {
    'javascript',
    'original name of an aliased import binds nothing in this file',
    "import def, { orig as alias } from './m';\nconst helper = 1;\nexport const pub = helper + def + alias;\norig;\n",
    3,
    0,
    'extern  | 3:0',
  },
  {
    'javascript',
    'var declared in a block is visible in the whole function',
    'function f(c) {\n  if (c) { var y = 1; }\n  return y;\n}\n',
    2,
    9,
    'local 1:15 | 2:9',
  },
  {
    'javascript',
    'require() binding is an import, not an export of this file',
    "const fs = require('node:fs');\nconst { join, sep: s } = require('node:path');\nfunction go() { return fs.readFileSync(join(s)); }\n",
    0,
    6,
    'extern 0:6 | 2:23',
  },
  {
    'javascript',
    'broken code whose root is an ERROR node does not throw',
    'const a: T<X, Y> = {\n  ...o,\n  k: (i, s) => {\n',
    0,
    6,
    'extern  | 0:6',
  },
  {
    'tsx',
    'JSX attribute name is the props member, not the variable of the same name',
    'function Child({ t }: { t: number }) { return null; }\nconst t = 2;\nexport const e = <Child t={t}></Child>;\n',
    2,
    24,
    'member 0:24 | 2:24',
  },
  {
    'tsx',
    'component is referenced by opening and closing tags; unexported in a module is file-private',
    'function Child({ t }: { t: number }) { return null; }\nconst t = 2;\nexport const e = <Child t={t}></Child>;\n',
    0,
    9,
    'file 0:9 | 2:18 2:32',
  },
  {
    'tsx',
    'lowercase JSX tag is not the variable of the same name',
    "import { useForm } from './f';\nexport function C({ label }) {\n  const form = useForm();\n  return <form onSubmit={form.submit}><label>{label}</label><input /></form>;\n}\n",
    2,
    8,
    'local 2:8 | 3:25',
  },
  {
    'tsx',
    'JSX namespace name parts are not variables',
    'const href = 1, svg = 2;\nconst e = <svg:rect xlink:href="a" />;\n',
    0,
    6,
    'export 0:6 | ',
  },
  {
    'tsx',
    'type parameter of a function is local to it',
    "import x from './x';\ntype P<T> = { items: T[] };\nexport function List<T>({ items }: P<T>) { return <ul>{items.length}</ul>; }\n",
    2,
    21,
    'local 2:21 | 2:37',
  },
  {
    'typescript',
    'type annotation and implements clause reach the interface declaration',
    'interface S { area(): number }\nclass K<T> implements S {\n  private name: T;\n  area() { return 1; }\n}\nconst name = 1;\nlet s: S = new K();\ns.area();\n',
    6,
    7,
    'export 0:10 | 1:22 6:7',
  },
  {
    'typescript',
    'method call links interface signature and class method as one member',
    'interface S { area(): number }\nclass K<T> implements S {\n  private name: T;\n  area() { return 1; }\n}\nconst name = 1;\nlet s: S = new K();\ns.area();\n',
    7,
    2,
    'member 0:14 3:2 | 7:2',
  },
  {
    'typescript',
    "constructor parameter property is the field reached by this.svc, apart from another method's parameter",
    'class A {\n  constructor(private readonly svc: S, svc2: S) {}\n  f(svc: S) { return this.svc ?? svc; }\n}\nenum E { A }\nconst A = E.A;\n',
    2,
    26,
    'member 1:31 | 2:26',
  },
  {
    'typescript',
    'infer name inside a function type is bound by the conditional type, not a same-named value',
    'type Ret<T> = T extends (...args: infer A) => infer U ? [A, U] : never;\nconst U = 2;\n',
    0,
    60,
    'local 0:52 | 0:60',
  },
  {
    'typescript',
    'tuple element label is not the variable of the same name',
    'const first = 1;\ntype Tup = [first: string, second?: number];\nfirst;\n',
    0,
    6,
    'export 0:6 | 2:0',
  },
  {
    'rust',
    'struct field is not the local of the same name',
    'struct P { x: i32 }\nfn f(p: P) -> i32 {\n  let x = 1;\n  p.x + x\n}\n',
    2,
    6,
    'local 2:6 | 3:8',
  },
  {
    'rust',
    'bare call inside an impl resolves to the free function, not the same-named method',
    'struct P;\nimpl P {\n  fn len(&self) -> usize { len() }\n}\nfn len() -> usize { 0 }\nfn g(p: P) { p.len(); len(); P::len(&p); }\n',
    4,
    3,
    'export 4:3 | 2:27 5:22',
  },
  {
    'rust',
    'crate::env in a body is not the parameter env',
    'mod env;\nfn f(env: i32) -> i32 {\n  crate::env::set();\n  env\n}\n',
    1,
    5,
    'local 1:5 | 3:2',
  },
  {
    'rust',
    'upper-case name in a tuple pattern refers to the constant instead of binding a new local',
    'const A: i32 = 1;\nfn f(t: (i32, i32)) -> i32 {\n  match t { (A, x) => x, _ => A }\n}\n',
    0,
    6,
    'export 0:6 | 2:13 2:30',
  },
  {
    'rust',
    'macro name, method call inside macro arguments and locals of the same names stay apart',
    'macro_rules! info { () => {} }\nfn f(v: Vec<i32>) {\n  let len = 1;\n  let info = 2;\n  info!("{}", v.len(), len, info);\n}\n',
    3,
    6,
    'local 3:6 | 4:28',
  },
  {
    'go',
    'struct field is not the local of the same name',
    'package p\ntype Point struct{ X, name int }\nfunc f(p Point) int {\n\tname := 1\n\treturn p.name + name\n}\n',
    4,
    10,
    'member 1:22 | 4:10',
  },
  {
    'go',
    'struct literal key is a field (also elided []Point{{X: X}}), map key and values stay the local',
    'package p\ntype Point struct{ X int }\nfunc f() {\n\tX := 1\n\t_ = Point{X: X}\n\t_ = map[int]int{X: X}\n\t_ = []Point{{X: X}}\n\t_ = map[int][]int{X: {X: X}}\n}\n',
    3,
    1,
    'local 3:1 | 4:14 5:17 5:20 6:17 7:19 7:23 7:26',
  },
  {
    'go',
    'shadowing := initializer refers to the outer variable',
    'package p\nfunc f() int {\n\tx := 1\n\t{\n\t\tx := x + 1\n\t\t_ = x\n\t}\n\treturn x\n}\n',
    2,
    1,
    'local 2:1 | 4:7 7:8',
  },
  {
    'go',
    'type parameters (type, receiver, func) are not the top-level type of the same name',
    'package p\ntype T int\ntype List[T any] struct{ items []T }\nfunc (l *List[T]) Push(x T) {}\nfunc Map[T any](x T) T { return x }\nvar _ T\n',
    1,
    5,
    'export 1:5 | 5:6',
  },
  {
    'go',
    'package in a parameter type is not the parameter of the same name',
    'package p\nimport "net/url"\nfunc f(url string, v url.Values) string {\n\t_ = v\n\treturn url\n}\n',
    2,
    7,
    'local 2:7 | 4:8',
  },
  {
    'java',
    'this.field is not the constructor parameter of the same name',
    'class A {\n  int count;\n  A(int count) { this.count = count; }\n  int get() { return count; }\n}\n',
    2,
    22,
    'member 1:6 | 2:22 3:21',
  },
  {
    'java',
    'method call is not the local variable of the same name',
    'class A {\n  int size() { return 1; }\n  void f() {\n    int size = size();\n    g(size, size());\n  }\n}\n',
    3,
    15,
    'member 1:6 | 3:15 4:12',
  },
  {
    'java',
    'use before a local declaration binds the field, not the later local',
    'class A {\n  int x;\n  void f() {\n    x = 1;\n    int x = 2;\n    x++;\n  }\n}\n',
    3,
    4,
    'member 1:6 | 3:4',
  },
  {
    'java',
    'label is not the variable of the same name',
    'class A { void f(int outer) {\n  outer: while (true) { if (outer > 0) break outer; else continue outer; }\n} }\n',
    1,
    2,
    'local 1:2 | 1:45 1:66',
  },
  {
    'java',
    'switch pattern variable does not leak into a later case rule (field of the same name)',
    'class A { Object c; int f(Object o) {\n  return switch (o) {\n    case String c -> c.length();\n    case Integer c -> c + 1;\n    default -> c.hashCode();\n  };\n} }\n',
    4,
    15,
    'member 0:17 | 4:15',
  },
  {
    'zig',
    'assignment in a nested block refers to the outer local instead of defining a new one',
    'var g: u8 = 0;\nfn f() void {\n    var n: u8 = 0;\n    {\n        n = 1;\n        g += n;\n    }\n    _ = n;\n}\n',
    2,
    8,
    'local 2:8 | 4:8 5:13 7:8',
  },
  {
    'zig',
    'struct field and .x initializer/access are not the local or parameter of the same name',
    'const Point = struct {\n    x: i32,\n    pub fn init(x: i32) Point {\n        return Point{ .x = x };\n    }\n    fn get(self: Point) i32 {\n        return self.x;\n    }\n};\nfn main() void {\n    const x: i32 = 5;\n    var p = Point.init(x);\n    p.x = x;\n    _ = p.get();\n}\n',
    10,
    10,
    'local 10:10 | 11:23 12:10',
  },
  {
    'zig',
    'repeated blk: labels are separate symbols and not the variable named blk',
    'fn f() u8 {\n    const blk = 1;\n    const a = blk: { break :blk blk; };\n    const b = blk: { break :blk 2; };\n    outer: for (xs) |x| { continue :outer; }\n    return a + b;\n}\n',
    3,
    14,
    'local 3:14 | 3:28',
  },
  {
    'zig',
    'if-expression payload in a container-level const is a local, not a member merged with the field of the same name',
    'const S = struct {\n    a: u8,\n    pub const Slice = if (al) |a| a else 0;\n    const W = for (xs) |q| q else 0;\n};\n',
    2,
    31,
    'local 2:31 | 2:34',
  },
  {
    'zig',
    'same-named payloads of sibling if/while expressions in one block are separate symbols',
    'fn f() void {\n    const a = if (x) |v| v else 0;\n    const b = if (y) |v| v + 1 else 1;\n    const d = while (it.next()) |v| { break v; } else 0;\n}\n',
    2,
    22,
    'local 2:22 | 2:25',
  },
  {
    'lua',
    'a local of one if branch is not visible in the other branches',
    'local x = 0\nif c then\n  local x = 1\nelseif d then\n  print(x)\nelse\n  print(x)\nend\n',
    4,
    8,
    'file 0:6 | 4:8 6:8',
  },
  {
    'lua',
    'the iterator of a for sees the outer variable, not the loop variable',
    'local v = {}\nfor _, v in pairs(v) do print(v) end\nprint(v)\n',
    0,
    6,
    'file 0:6 | 1:18 2:6',
  },
  {
    'cpp',
    'inline method is a member found by bare name in the class and through a.area()',
    'struct A {\n  int w;\n  A(int w) : w(w) {}\n  int area() { return w; }\n  int twice() { return area() * 2; }\n  ~A();\n};\nA a(1);\nint q = a.area();',
    8,
    10,
    'member 3:6 | 4:23 8:10',
  },
  {
    'cpp',
    'doubly qualified out-of-line definition defines the method declared in the class',
    'namespace geo { class Shape { int w_; public: int area(); }; }\nint geo::Shape::area() { return w_; }\n',
    1,
    16,
    'member 0:50 1:16 | ',
  },
  {
    'python',
    'parameter and return annotations resolve in the enclosing scope, not to the parameter of the same name',
    'import nodes\ndef visit(nodes: nodes.Node) -> nodes:\n    return nodes\n',
    1,
    17,
    'extern 0:7 | 1:17 1:32',
  },
  {
    'python',
    'first iterable of a comprehension is the outer name, the rest is the loop variable',
    'def f(x):\n    return [x for x in x]\n',
    0,
    6,
    'local 0:6 | 1:23',
  },
  {
    'javascript',
    'name exported after its declaration is an export',
    'function foo() {}\nconst bar = 1, baz = 2;\nexport { foo };\nexport default bar;\n',
    0,
    9,
    'export 0:9 | 2:9',
  },
  {
    'javascript',
    'var nested several blocks deep binds at its function and merges with the parameter',
    'function f(a) {\n  try { if (a) { var deep = 1; var a = 2; } } catch {}\n  return deep + a;\n}\n',
    2,
    16,
    'local 0:11 1:35 | 1:12 2:16',
  },
  {
    'typescript',
    'constructor parameter property is also visible by bare name',
    'class A {\n  constructor(private svc: S) { svc.init(); }\n  m() { return this.svc; }\n}\n',
    1,
    32,
    'member 1:22 | 1:32 2:20',
  },
  {
    'rust',
    'bare condition of a match arm behind `_` binds nothing',
    'fn f(o: E, ok: bool) {\n  match o { _ if ok => 1, x if ok => x }\n}\n',
    1,
    17,
    'local 0:11 | 1:17 1:31',
  },
  {
    'rust',
    'iterable of `for x in x` is the outer x, not the loop variable',
    'fn f(x: Vec<i32>) { for x in x { x; } }\n',
    0,
    5,
    'local 0:5 | 0:29',
  },
  {
    'rust',
    'alternatives of an or-pattern in a plain let are one symbol',
    'fn n(e: E) { let (E::A(x) | E::B(x)) = e; x; }\n',
    0,
    42,
    'local 0:23 0:33 | 0:42',
  },
  {
    'rust',
    'a name in the format string of a macro is a use of the variable, unless it is escaped or an argument',
    'fn f(a: u8, é: u8) {\n  std::println!("é{a}{{a}} {0:>a$.a$} \\u{a} {a:?}\\\n    {a }", a);\n  println!("{a}", a = a);\n  vec![write!(w, r#"{a}\\{a:x}"#, "{a}")];\n  other!("{a}");\n  info!(a = a, "{a}");\n}\n',
    0,
    5,
    'local 0:5 | 1:20 1:32 1:35 1:46 2:5 2:11 3:22 4:21 4:25 6:12 6:17',
  },
  {
    'go',
    ':= in the same scope reuses the variable',
    'package p\nfunc f() error {\n\ta, err := g()\n\tb, err := g()\n\t_, _ = a, b\n\treturn err\n}\n',
    2,
    4,
    'local 2:4 | 3:4 5:8',
  },
  {
    'go',
    'type switch operand is the outer variable, not the alias',
    'package p\nfunc f(x any) int {\n\tswitch x := x.(type) {\n\tcase int:\n\t\treturn x\n\t}\n\treturn 0\n}\n',
    1,
    7,
    'local 1:7 | 2:13',
  },
  {
    'java',
    'package name and import path segments are not symbols a bare name can bind to',
    'package util;\nimport java.util.List;\nclass A extends B { void f() { util = 1; } }\n',
    2,
    31,
    'extern  | 2:31',
  },
  {
    'java',
    'constructors and new expressions belong to the class symbol',
    'class A {\n  A(int k) { }\n  A() { this(1); }\n  static A of() { return new A(); }\n}\n',
    3,
    29,
    'export 0:6 | 1:2 2:2 3:9 3:29',
  },
  {
    'zig',
    'private container const is a member reached through its container and by bare name',
    'const Cfg = struct {\n    const max = 10;\n    fn g() u8 {\n        return max;\n    }\n};\nfn f() u8 {\n    return Cfg.max;\n}\n',
    1,
    10,
    'member 1:10 | 3:15 7:15',
  },
  {
    'javascript',
    'module.exports above unfinished code',
    'const a = 1;\nmodule.exports = { b: a };\nclass A {\n  m() {\n',
    0,
    6,
    'export 0:6 | 1:22',
  },
}

describe('language pack', function()
  it('prefers an installed locals query over its own', function()
    assert.equals(vim.treesitter.query.get('lua', 'locals'), langs.locals('lua'))
    assert.is_true(
      langs.query('lua', 'locals') ~= nil and langs.query('lua', 'locals') ~= langs.locals('lua')
    )
  end)

  for _, case in ipairs(CASES) do
    local lang, name, src, row, col, expected = unpack(case)
    it(lang .. ': ' .. name, function()
      assert.equals(expected, sym(lang, src, row, col))
      if langs.query(lang, 'locals') then -- the same without an installed query
        local installed = langs.locals
        langs.locals = function(l)
          return langs.query(l, 'locals')
        end
        local _, own = pcall(sym, lang, src, row, col)
        langs.locals = installed
        assert.equals(expected, own)
      end
    end)
  end
end)

-- What a declaration is based on: { language, source, "owner@row:col of its name: bases" }.
local BASES = {
  { 'java', 'sealed class A extends p.B<C> implements I permits P {}', 'A@0:13: p.B I' }, -- not `permits`
  { 'java', 'class A extends p.@Ann(X.class) B {}', 'A@0:6: p.B' }, -- not annotations
  { 'java', 'enum E implements I { ONE { void m() {} } }', 'E@0:5: I, ONE@0:22: E' },
  { 'typescript', 'class A /* see B */ extends C { // or D\n}', 'A@0:6: C' }, -- not comments
  { 'python', 'class A(B, mod.C, G[T], metaclass=M): pass', 'A@0:6: B mod.C G' }, -- not keyword arguments
  { 'python', 'class A(f().B, g(C).D, h[0].E, m.n.F): pass', 'A@0:6: f .B g C .D h .E m.n.F' }, -- `.B`: of what a call gives
  { 'cpp', 'struct A final : public ns::B<int>, ::a::b::C {};', 'A@0:7: ns.B a.b.C' }, -- not `final`; `ns::B` is one name
  { 'cpp', 'NS_BEGIN\nclass Alphabet : public Base { int x; };\n', 'Alphabet@1:6: Base' },
  { 'cpp', 'class API Letter : public ns::Base { int x; };\n', 'Letter@0:10: ns.Base' },
  { 'typescript', 'abstract class A extends B { abstract m(): void }', 'A@0:15: B' },
  {
    'typescript',
    'const K = class extends B {};\nconst L = class M extends B {};',
    'K@0:6: B, M@1:16: B',
  },
  { 'typescript', '@D({ a: b }) class A extends B<{ x: C }> {}', 'A@0:19: B' }, -- an object in the head
  { 'typescript', 'const K = class extends B<{ x: C }> { m() {} }', 'K@0:6: B' },
  { 'rust', 'impl fmt::Display for ns::S<X> where X: Y {}', 'S@0:26: fmt.Display' }, -- empty; only the trait
  { 'rust', 'trait S: A + ?Sized where Self: Sup, T: Q {}', 'S@0:6: A Sup' }, -- a bound on `Self` is a supertrait
  {
    'rust',
    'mod t { trait S: self::A + super::B + super::super::c::D + self::super::super::E {} }',
    'S@0:14: A B super.c.D super.E, t@0:4: ',
  }, -- as seen from the top
}

it('gives each member of an object literal, object type or table its own range', function()
  local js =
    'const h = {\n  open() {\n    a();\n  }, // note\n  // about close\n  close: () => {\n    b();\n  },\n};\n'
  for lang, src in pairs({
    javascript = js,
    typescript = js .. 'type T = {\n  one(): void;\n  two(): void;\n};\n',
    tsx = js,
    lua = 'local h = {\n  open = function()\n    a()\n  end, -- note\n  -- about close\n  close = function()\n    b()\n  end,\n}\n',
  }) do
    local a =
      locals.analyze(vim.treesitter.get_string_parser(src, lang):parse()[1]:root(), src, lang)
    local ranges = {}
    for _, occ in ipairs(a.occs) do
      ranges[occ.sym.name] = occ.sym.vis == 'member' and occ.range or nil
    end
    assert.same({
      open = { 1, 3 },
      close = { 4, 7 },
      one = lang == 'typescript' and { 10, 10 } or nil,
      two = lang == 'typescript' and { 11, 11 } or nil,
    }, ranges)
  end
end)

it(
  'gives a declaration the attributes and comments above it, and nothing of its neighbours',
  function()
    for _, case in ipairs({
      {
        'rust',
        'const M: i32 = 1; // one\n/// Doc.\n#[derive(Debug)] // why\n#[a] #[b]\nstruct A;\n#[c]\nfn f() {}\n',
        { M = { 0, 0 }, A = { 1, 4 }, f = { 5, 6 } },
      },
      {
        'typescript',
        'class A {\n  p = 1; // p\n  /** Doc. */\n  @On("x")\n  m() {}\n}\n',
        { A = { 0, 5 }, p = { 1, 1 }, m = { 2, 4 } },
      },
      {
        'c',
        '#define A 1\n#define B(x) \\\n  (x)\n\n#define C\nint d;\n',
        { A = { 0, 0 }, B = { 1, 2 }, x = { 1, 2 }, C = { 4, 4 }, d = { 5, 5 } },
      },
    }) do
      local lang, src, expected = unpack(case)
      local ranges = {}
      for _, occ in
        ipairs(
          locals.analyze(vim.treesitter.get_string_parser(src, lang):parse()[1]:root(), src, lang).occs
        )
      do
        ranges[occ.sym.name] = occ.range or ranges[occ.sym.name]
      end
      assert.same(expected, ranges)
    end
  end
)

it('names the base classes of a declaration', function()
  for _, case in ipairs(BASES) do
    local lang, src, expected = unpack(case)
    local a = assert(
      locals.analyze(vim.treesitter.get_string_parser(src, lang):parse()[1]:root(), src, lang)
    )
    local out = {}
    for owner, names in vim.spairs(a.bases) do
      local at = names.at or {}
      assert.equals(at[2] and at[2] + #owner, at[3], src)
      out[#out + 1] = ('%s@%s:%s: %s'):format(owner, at[1], at[2], table.concat(names, ' '))
    end
    assert.equals(expected, table.concat(out, ', '), src)
  end
end)

describe('unused names', function()
  local unused = require('nvim-treesitter-locals.unused')

  -- language, code: the names in it that are to be faded are those that start with `no`
  for _, case in ipairs({
    {
      'lua',
      "local no1 = require('no1')\nlocal used = 1\nlocal function f(arg)\n  local no2 -- no2\n  local b, err = g()\n  local no3, no4 = g()\n  for i, v in h() do end\n  local x\n  x = b.no2 .. used\n  local lock <close> = b\n  local fn = function() end\n  local _z = 1\nend\n---@class Doc\nlocal Doc = {}\n",
    },
    {
      'python',
      "import no1, os.path\nimport json as no2, sys as sys\nfrom __future__ import annotations\nimport List, Foo\ntry:\n  import fast\nexcept ImportError: pass\nimport lint  # noqa\nfrom a.b import (  # noqa\n  silent,\n)\nfrom ._impl import api\nfrom fixtures import db\ndef test(db): pass\nglob = 1\ndef f(arg, sleep=1):\n  no3, (no4, _) = g()\n  name, (ext, _) = g()\n  b, self.rest = name\n  c = 1\n  for i in b.no3: pass\n  x: 'List[int]' = f'{c}'\n  # type: Foo\n  return x\nclass A:\n  def __init__(self, b: int = b): field = 1; self.field = field\n",
    },
    { 'python', "import os\ndef f():\n  a = 1\n  return eval('a')\n" },
    {
      'javascript',
      "import React, { no1, a as no2, b, run } from './m';\nimport './side';\nimport * as ns from './ns';\nexport { b };\nconst no3 = require('no3');\nconst top = 1;\nexport const api = { run() { return run(); } };\nfunction f(o) {\n  const { gone, ...rest } = o;\n  let no4 = 1;\n  /** @type {ns.T} */\n  let s = sql`select ${rest}`, hidden = 1;\n  return `hidden` + s;\n}\n",
    },
    {
      'go',
      'package p\nimport (\n\t"no/no"\n\t"fmt"\n\tno1 "x.org/a"\n\t"x.org/b"\n\t_ "embed"\n)\nvar pkg = 1\nfunc f() {\n\tno2, err := g()\n\tif y := 1; err != nil { }\n\tfor i := range 3 { }\n}\n',
      { 'fmt' },
    },
    {
      'rust',
      'use std::fs as no1;\nuse std::io::Write;\nuse std::collections::{HashMap};\nuse a::b;\npub use a::c;\nmacro_rules! m { () => { b::f() } }\nfn f() {\n    let no2 = 1;\n    let (a, rx) = (1, 2);\n    a.b();\n    let guard = lock();\n    let n = 1;\n    println!("{n}");\n    #[allow(unused)]\n    let k = 1;\n}\n',
      { 'HashMap' },
    },
    { 'rust', 'use a::each_byte;\nfn f() {\n    let no1 = 1;\n    a::each!(g);\n}\n' },
    {
      'c',
      '#define USE(x) (x + macro)\nstatic int file;\nint f(int arg) {\n  int no1 = 1, *no2, macro = 1;\n  __attribute__((unused)) int gone;\n  for (int i = 0;;) { }\n  return USE(1);\n}\nint g(void) {\n  int ret = 1;\n  CHECK(1);\n}\nint h(void) {\n  int len = 1;\n#include "body.inc"\n}\nstruct { int a; } PACKED;\n',
    },
    {
      'cpp',
      'namespace n {\nvoid f() {\n  int no1 = 1;\n  std::lock_guard<std::mutex> lock(m);\n  [[maybe_unused]] int a = 1;\n}\n}\n',
    },
    {
      'java',
      'import static a.B.make;\nimport static a.B.no1;\nclass A {\n  void f() {\n    make(1);\n    this.no1();\n  }\n}\n',
    },
    {
      'java',
      'import a.b.no1;\nimport a.Doc;\nimport a.*;\n/** {@link Doc} */\nclass A {\n  int field;\n  void f(int arg) {\n    int no2 = 1;\n    @Cleanup T t = g();\n    this.no2();\n  }\n}\n',
    },
    {
      'zig',
      'const no1 = @import("no1");\npub const out = @import("out");\nconst top = 1;\nfn f() void {\n    const no2 = 1;\n}\n',
    },
    { 'lua', 'local function f()\n  local broken = 1\n  g(\nend\n' },
  }) do
    it('are told from all others in ' .. case[1], function()
      local expected = vim.iter(case[2]:gmatch('%f[%w]no%d%f[%W]')):totable()
      expected = vim.list.unique(vim.list_extend(expected, case[3] or {}))
      local found = vim
        .iter(unused.scan(case[2], case[1], '/p/file.' .. case[1]))
        :map(function(item)
          return item.name
        end)
        :totable()
      table.sort(expected)
      table.sort(found)
      assert.same(expected, found)
    end)
  end

  it('are faded after a change in normal mode, but for the one under the cursor', function()
    local buf, ns =
      vim.api.nvim_create_buf(true, false),
      vim.api.nvim_create_namespace('nvim-treesitter-locals-unused')
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'local one = 1', 'local two = 2', '' })
    vim.bo[buf].filetype = 'lua'
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    --- The faded names, once there are `count`.
    local function faded(count)
      local out
      vim.wait(3000, function()
        out = {}
        for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
          assert.equals('TSUnused', mark[4].hl_group)
          out[#out + 1] = vim.api.nvim_buf_get_text(
            buf,
            mark[2],
            mark[3],
            mark[4].end_row,
            mark[4].end_col,
            {}
          )[1]
        end
        return #out == count
      end, 20)
      return table.concat(out, ' ')
    end
    local function fire(event)
      vim.api.nvim_exec_autocmds(event, { buffer = buf })
    end
    unused.enable(buf)
    assert.equals('one two', faded(2))

    vim.api.nvim_win_set_cursor(0, { 2, 6 })
    vim.cmd('normal! iX') -- the name is another one: at once
    fire('TextChangedI')
    assert.equals('one', faded(1))
    fire('TextChanged')
    vim.wait(700)
    assert.equals('one', faded(1)) -- just written
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    fire('CursorMoved')
    assert.equals('one Xtwo', faded(2))

    local text = {}
    for i = 1, 3000 do
      text[i] = '-- a long file, which another process looks at'
    end
    vim.api.nvim_buf_set_lines(buf, 2, -1, false, vim.list_extend(text, { 'print(one)' }))
    fire('TextChanged')
    vim.wait(510)
    fire('BufEnter') -- stops that process, too
    assert.equals('Xtwo', faded(1))
    unused.disable(buf)
    assert.equals('', faded(0))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)

it('highlights on CursorHold in the buffers it is enabled for', function()
  local highlight = require('nvim-treesitter-locals.highlight')
  local ns = vim.api.nvim_create_namespace('nvim-treesitter-locals-highlight')
  local buf, other = vim.api.nvim_create_buf(false, true), vim.api.nvim_create_buf(false, true)

  --- Number of highlights in `b` after `event`, with the cursor on its variable.
  local function marks(b, event)
    vim.api.nvim_set_current_buf(b)
    vim.api.nvim_win_set_cursor(0, { 1, 6 })
    vim.api.nvim_exec_autocmds(event, { buffer = b })
    return #vim.api.nvim_buf_get_extmarks(b, ns, 0, -1, {})
  end

  for _, b in ipairs({ buf, other }) do
    vim.api.nvim_buf_set_lines(b, 0, -1, false, { 'local x = 1', 'print(x)' })
    vim.bo[b].filetype = 'lua'
    highlight.enable(b)
  end
  assert.equals(2, marks(buf, 'CursorHold'))
  assert.equals(0, marks(buf, 'CursorMoved'))

  marks(buf, 'CursorHold')
  highlight.toggle(buf)
  assert.equals(0, marks(buf, 'CursorHold'))
  assert.equals(2, marks(other, 'CursorHold')) -- still enabled there
  highlight.toggle(buf)
  assert.equals(2, marks(buf, 'CursorHold'))

  vim.api.nvim_buf_delete(buf, { force = true })
  highlight.disable(buf) -- no error once the buffer is gone
  vim.api.nvim_buf_delete(other, { force = true })
end)

describe('completion while a function is typed in', function()
  local completion, analyze = require('nvim-treesitter-locals.completion'), locals.analyze
  local full -- analyses of a whole file

  before_each(function()
    locals.analyze = function(root, source, lang, part)
      full = full + (part and 0 or 1)
      return analyze(root, source, lang, part)
    end
  end)
  after_each(function()
    locals.analyze = analyze
    vim.cmd('silent! %bwipeout!')
  end)

  --- What is offered at the `|` of `text`, in `buf` or a new buffer: 'label/kind/rank ...'
  local function complete(lang, text, buf)
    if not buf then
      buf = vim.api.nvim_create_buf(false, true)
      vim.bo[buf].filetype = lang
    end
    local lines, row, col = vim.split(text, '\n'), 0, nil
    for i, line in ipairs(lines) do
      if line:find('|', 1, true) then
        row, col = i - 1, line:find('|', 1, true) - 1
        lines[i] = line:gsub('|', '')
      end
    end
    -- only the lines that differ, as an edit would
    local old = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local first, last = 1, 0
    while first <= #lines and lines[first] == old[first] do
      first = first + 1
    end
    while last < math.min(#lines, #old) - first + 1 and lines[#lines - last] == old[#old - last] do
      last = last + 1
    end
    vim.api.nvim_buf_set_lines(
      buf,
      first - 1,
      #old - last,
      false,
      vim.list_slice(lines, first, #lines - last)
    )
    local out = {}
    completion.complete(buf, { row, col }, function(items)
      for _, item in ipairs(items) do
        out[#out + 1] = ('%s/%s/%d'):format(item.label, item.kind, item.sort)
      end
    end)
    return table.concat(out, ' '), buf
  end

  --- Complete each of `texts` in one buffer, then each in a buffer of its own, which takes a full analysis.
  local function compare(lang, texts)
    local got, buf = {}, nil
    full = 0
    for i, text in ipairs(texts) do
      got[i], buf = complete(lang, text, buf)
    end
    local count = full
    for i, text in ipairs(texts) do
      assert.equals((complete(lang, text)), got[i], text)
    end
    return count, got
  end

  -- language, file with a `$` where `words` are typed one after the other, words
  local TYPED = {
    {
      'c',
      'struct pt { int xpos; };\nint total;\nint f(struct pt *arg) {\n  int xloc;\n  $\n}\nstatic void tail(void) {\n  total = later();\n}\nint later(void);\n',
      { 'xlo', 'tot', 'arg->xp' },
    },
    {
      'cpp',
      'struct Pt { int xpos; void go(); int own; };\nint total;\nvoid Pt::go() {\n  int xloc;\n  $\n}\nvoid tail() {\n  total = 1;\n}\nint later();\nint more();\n',
      { 'xlo', 'ow', 'tot', 'this->xp' },
    },
    {
      'go',
      'package p\n\ntype Pt struct { Xpos int }\n\nvar total int\n\nfunc f(arg Pt) {\n\txloc := 1\n\t$\n}\n\nfunc later() {\n\ttotal = 1\n}\n',
      { 'xlo', 'tot', 'arg.Xp' },
    },
    {
      'java',
      'class A {\n  int total;\n  void f(int arg) {\n    int xloc;\n    $\n  }\n}\nclass B {\n  int later;\n}\n',
      { 'xlo', 'tot', 'this.to' },
    },
    {
      'javascript',
      'const api = { deep: { xpos: 1 } };\nlet total;\nfunction f(arg) {\n  let xloc;\n  $\n}\nfunction later() {\n  total = 1;\n}\n',
      { 'xlo', 'tot', 'api.deep.xp' },
    },
    {
      'lua',
      'local M = {}\nlocal total = 1\nfunction M.f(arg)\n  local xloc\n  $\nend\nfunction M.later()\n  count = total\nend\nreturn M\n',
      { 'xlo', 'tot', 'M.la' },
    },
    {
      'python',
      'class A:\n    def go(self):\n        self.xpos = 1\n\ntotal = 1\n\ndef f(arg):\n    xloc = 1\n    $\n\ndef later():\n    return total\n',
      { 'xlo', 'tot', 'arg.xp' },
    },
    {
      'rust',
      'struct Pt { xpos: i32 }\nstatic TOTAL: i32 = 1;\nfn f(arg: Pt) {\n  let xloc = 1;\n  $\n}\nfn later() {\n  f(TOTAL);\n}\n',
      { 'xlo', 'TOT', 'arg.xp' },
    },
    {
      'typescript',
      'interface Pt { xpos: number }\nlet total: Pt;\nexport function f(arg: Pt) {\n  let xloc;\n  $\n}\nfunction later() {\n  total = null;\n}\n',
      { 'xlo', 'tot', 'arg.xp' },
    },
    {
      'zig',
      'const Pt = struct { xpos: i32 };\nvar total: i32 = 1;\nfn f(arg: Pt) void {\n  const xloc = 1;\n  $\n}\nfn later() void {\n  total = 2;\n}\n',
      { 'xlo', 'tot', 'arg.xp' },
    },
  }

  it('analyzes only that function again, and offers the same', function()
    for _, case in ipairs(TYPED) do
      local lang, file, words = unpack(case)
      local texts = {}
      for _, word in ipairs(words) do
        for i = 1, #word do
          if not word:sub(i, i):find('[-:]') then
            texts[#texts + 1] = file:gsub('%$', (word:sub(1, i):gsub('%%', '%%%%')) .. '|')
          end
        end
      end
      local count, got = compare(lang, texts)
      assert.is_true(got[#got] ~= '', lang)
      if lang ~= 'java' then
        assert.equals(1, count, lang)
      end
    end
  end)

  it('knows what else changed', function()
    local lua =
      '%s\nlocal total = 1\nlocal function f(arg)\n  %s\nend\nlocal function g()\n  %s\nend\n'
    compare('lua', {
      lua:format('local last = 1', 't|', 'print(today)'),
      lua:format('local tone = 1', 't|', 'print(today)'), -- outside
      lua:format('local tone = 1', '', 'function today() end; t|'), -- the other function defines a global
      lua:format('local tone = 1', 't|', 'function today() end'),
      lua:format('local tone = 1', 'today = 1; t|', 'function today() end'), -- this one does, first
      lua:format('local tone = 1', 'local total = f; t|', 'function today() end'), -- a local hides one of the file
      lua:format('local tone = 1', 'if t| then', 'function today() end'), -- the function has no end
      lua:format('local tone = 1', 'function today() end; t|', 'print(today)'),
      lua:format('local tone = 1', 't|', 'print(today)'), -- not any more
    })
    -- the class is that of another function's attribute, the parameter is used elsewhere
    local python =
      'class A:\n    pass\n\ndef f(%s):\n    %s\n\ndef g(a):\n    f(size=1)\n    return A().si\n'
    compare('python', {
      python:format('b', 'A.x = b|'),
      python:format('siz|', 'pass'),
      python:format('size|', 'pass'),
      python:format('a', 'A.size = 1; a.s|'),
    })
    -- the parser sees no parameter, but a call names it
    python = 'def f(a, siz%s\n    def h(b):\ndef g(c):\n    f(a=1, size=c)\n'
    compare('python', { python:format('|'), python:format('e|') })
  end)

  it('lets go of the symbols of hidden buffers one has not been to for long', function()
    local first, shown = {}, nil
    for n = 1, 105 do
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'local a = 1' })
      vim.bo[buf].filetype = 'lua'
      first[n] = { buf, locals.get(buf) }
      if n == 1 then
        shown = vim.api.nvim_get_current_buf()
        vim.api.nvim_win_set_buf(0, buf)
      end
    end
    local kept = vim.tbl_map(function(at)
      return locals.get(first[at][1]) == first[at][2]
    end, { 105, 20, 1, 2 })
    assert.same({ true, true, true, false }, kept)
    vim.api.nvim_win_set_buf(0, shown)
    for _, item in ipairs(first) do
      vim.api.nvim_buf_delete(item[1], { force = true })
    end
  end)

  -- language, file with a `$` where the texts are typed one after the other, texts
  local PIECES = {
    -- a member that the function and the rest define as different kinds: the first one tells
    {
      'lua',
      'local function f()\n  vim.fil = 1\n  $\nend\nfunction vim.fil() end\n',
      { '|', 'vim.f|' },
    },
    -- a global that the function defines further down is used elsewhere
    {
      'lua',
      'local function f()\n  $\n  today = 1\nend\nlocal function g()\n  print(today)\nend\n',
      { '|', 'to|' },
    },
    -- the function that a local gets after it was declared
    {
      'lua',
      'local walk\nlocal function g()\n  walk()\nend\nfunction walk()\n  $\nend\n',
      { '|', 'wa|' },
    },
    -- objects without a name are told by their position, and this one moves to where the other was
    {
      'javascript',
      'function f() {\n$\n}\nfunction g() {\n  foo({ size: 1 });\n}\n',
      { '  foo({ m() { | } });', '\n\n\n  foo({ m() { this.s| } });' },
    },
    -- a file that is a struct: its members have their bare names
    {
      'zig',
      'const Self = @This();\ncount: i32,\nfn g(self: *Self) void {}\nfn f(x: i32) i32 {\n  $\n  return count + 1;\n}\n\n\n\n',
      { '|', 'const c|' },
    },
    -- the parameter of another function
    { 'python', 'def f():\n    g(size=1)\n    $\n\n\ndef g(size):\n    pass\n', { '|', 's|' } },
  }

  it('knows how the rest of the file and the function go together', function()
    for _, piece in ipairs(PIECES) do
      local lang, file, texts = unpack(piece)
      local count = compare(
        lang,
        vim.tbl_map(function(text)
          return (file:gsub('%$', text))
        end, texts)
      )
      assert.equals(1, count, file)
    end
    -- a base class says whose member `A.size` is
    local python =
      'class B:\n    size = 1\n\nclass A%s:\n    def m(self):\n        A.s|\n\ndef g():\n    A.size = 1\n'
    compare('python', { python:format(''), python:format('(B)') })
  end)
end)
