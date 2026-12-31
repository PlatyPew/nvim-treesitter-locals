local symbols = require('nvim-treesitter-locals.symbols')

local FILES = {
  ['a.lua'] = 'local M = {}\nfunction M.greet(name)\n  return name\nend\nfunction Shout(s)\n  return s\nend\nreturn M\n',
  ['b.lua'] = "local a = require('a')\nlocal greet = 1\nprint(a.greet('x'), greet)\nShout('y')\n",
  -- a local that merely shares the name must never be linked
  ['c.lua'] = 'local function f()\n  local Shout = 1\n  return Shout\nend\n',
  -- two modules with a member of the same name, told apart by how they are reached
  ['x.lua'] = 'local M = {}\nfunction M.get() end\nreturn M\n',
  ['y.lua'] = 'local M = {}\nfunction M.get() end\nreturn M\n',
  ['z.lua'] = "local x = require('x')\nlocal y = require('y')\nx.get()\ny.get()\n",
  ['w.lua'] = "local first = require('x')\nlocal second = require('y')\nfirst.get()\n",
  ['sig.lua'] = 'local function add(x, y)\n  return x + y\nend\nprint(add(1, add(2, 3)))\n',
  ['k.py'] = "class K:\n    def scale(self, factor, unit='m') -> int:\n        pass\n",
  ['u.py'] = "from k import K\nK().scale(unit='cm', factor=2)\n",
  ['base.py'] = 'class Base:\n    def __init__(self, power):\n        pass\n',
  ['sub.py'] = 'from base import Base\nclass Sub(Base):\n    pass\nSub(1)\n',
  ['n.lua'] = "local mod = require('x')\nlocal M = {}\nlocal function outer(item)\n  local inner = item\n  local later = M.helper\n  return inner, later\nend\nfunction M.helper() end\nlocal inner = 0\nreturn M\n",
  ['refactor.py'] = 'def f(a):\n    x = g(a)\n    return x * 2\n',
  ['p.py'] = 'def greet():\n    pass\n',
  ['q.py'] = 'from p import greet\ngreet()\n',
  ['m.lua'] = 'local M = {}\nfunction M.leaf() end\nlocal function helper()\n  M.leaf()\nend\nfunction M.top()\n  helper()\n  M.leaf()\nend\nreturn M\n',
}

-- a class, and subclasses that reach it through a barrel file which exports them again too
local BARREL = {
  ['src/a.ts'] = 'export class Base { on() {} }\n',
  ['src/index.ts'] = "export * from './a';\nexport * from './d';\nexport * from './e';\n",
  ['src/d.ts'] = "import { Base } from './index';\nexport class D extends Base { on() {} }\n",
  ['src/e.ts'] = "import { Base } from '.';\nexport class E extends Base { on() {} }\n",
  ['use.ts'] = "import { Base } from './src';\nclass U extends Base { on() {} }\n",
}

-- name, files, file and position of the cursor, operation, expected locations
local MODULES = {
  ['Cargo.toml'] = '[package]\nname = "tok"\n',
  ['src/lib.rs'] = 'pub mod io;\npub mod doc;\npub use ext::Stream;\nmod cell;\npub(in crate::io) mod x;\n',
  ['src/io.rs'] = 'pub mod util;\nstruct S { io: u8 }\n',
  ['src/io/util.rs'] = 'use crate::Stream;\nuse crate::io::util::x;\nuse std::cell::Cell;\nfn f() { std::cell::take(); }\n',
  ['src/cell.rs'] = '',
  ['src/doc.rs'] = 'pub mod os { pub mod io {} }\nmod std { pub mod cell {} }\n',
  ['tests/a.rs'] = 'use tok::io;\nfn f() { tok::io::g(); }\n',
  ['tests/b.rs'] = 'pub use ::tok;\n',
}
local IMPORTS = {
  {
    "lua: self.field belongs to the method's table and is kept apart from another module's field",
    {
      ['acc.lua'] = 'local M = {}\nfunction M.new()\n  local self = setmetatable({}, M)\n  self.total = 0\n  return self\nend\nfunction M:get()\n  return self.total\nend\nreturn M\n',
      ['cfg.lua'] = 'local M = {}\nM.total = 1\nreturn M\n',
      ['useacc.lua'] = "local acc = require('acc')\nlocal cfg = require('cfg')\nprint(cfg.total, acc.total)\n",
    },
    'acc.lua',
    3,
    7,
    'references',
    'acc.lua:3:7 acc.lua:7:14 useacc.lua:2:21',
  },
  {
    'python: an attribute set through a variable is a use of the one the class defines, as is what is read from there',
    {
      ['a.py'] = 'class Conf:\n    def __init__(self):\n        self.debug = False\n',
      ['b.py'] = 'from a import Conf\nc = Conf()\nc.debug = True\nif c.debug: pass\n',
      ['e.py'] = 'from a import Conf\nc = Conf()\nif c.debug: pass\n',
    },
    'a.py',
    2,
    13,
    'references',
    'a.py:2:13 b.py:2:2 b.py:3:5 e.py:2:5',
  },
  {
    'python: a string in `__slots__` or `__match_args__` is a use of the attribute it names',
    {
      ['a.py'] = "class A:\n    __slots__ = ('x', 'y')\n    __match_args__ = 'x',\n    def f(self): self.x = 'x'\nclass B:\n    __slots__ = ['x']\n",
    },
    'a.py',
    3,
    22,
    'rename',
    'a.py:1:18 a.py:2:22 a.py:3:22',
  },
  {
    'python: a part of a module path leads to that package, not to the module at the end',
    {
      ['pkg/__init__.py'] = '',
      ['pkg/mod.py'] = 'x = 1\n',
      ['a.py'] = 'from pkg.mod import x\n',
    },
    'a.py',
    0,
    6,
    'definition',
    '__init__.py:0:0',
  },
  {
    'python: a submodule reached through its package is that file, when the package has no such name',
    {
      ['pkg/__init__.py'] = '',
      ['pkg/sub.py'] = '',
      ['a.py'] = 'import pkg as p\np.sub\n',
    },
    'a.py',
    1,
    2,
    'definition',
    'sub.py:0:0',
  },
  {
    'python: a keyword argument leads to the parameter of a function in another file',
    {
      ['a.py'] = 'def f(x, size=1): return size\ndef g(size): pass\n',
      ['b.py'] = 'import a\na.f(1, size=2)\n',
    },
    'b.py',
    1,
    7,
    'definition',
    'a.py:0:9',
  },
  {
    'python: a keyword argument leads to the parameter of a constructor, also of one that a base class has',
    {
      ['a.py'] = 'class A:\n    def __init__(self, size=1): self.size = size\nclass B(A):\n    def __init__(self, **kwargs): pass\nclass O:\n    size = 1\n',
      ['b.py'] = 'from a import B\nB(size=2)\n',
    },
    'b.py',
    1,
    2,
    'definition',
    'a.py:1:23',
  },
  {
    'python: an attribute set through a variable leads to the one the class defines',
    {
      ['a.py'] = 'class Conf:\n    def __init__(self):\n        self.debug = False\n',
      ['b.py'] = 'def f(c):\n    c.debug = True\n',
    },
    'b.py',
    1,
    6,
    'definition',
    'a.py:2:13',
  },
  {
    'python: a name that a package may have from two of its modules leads to both',
    {
      ['pkg/__init__.py'] = 'from .a import *\nfrom .b import *\n',
      ['pkg/a.py'] = 'def f(): pass\n',
      ['pkg/b.py'] = 'def f(): pass\n',
      ['use.py'] = 'import pkg\npkg.f()\n',
    },
    'use.py',
    1,
    4,
    'definition',
    'a.py:0:4 b.py:0:4',
  },
  {
    'python: what `parse_args()` returns has the options of the command line, not the attribute of a class',
    {
      ['a.py'] = 'class C:\n    def __init__(self): self.out = 1\ndef f(c): return c.out\n',
      ['b.py'] = 'p = ArgumentParser()\nargs = p.parse_args()\nprint(args.out, args.out)\n',
    },
    'a.py',
    1,
    29,
    'rename',
    'a.py:1:29 a.py:2:19',
  },
  {
    'python: an option of the command line leads to where it is set, not to the attribute of a class',
    {
      ['a.py'] = 'class C:\n    out = 1\nargs = p.parse_args()\nargs.out = 2\nprint(args.out)\n',
    },
    'a.py',
    4,
    11,
    'definition',
    'a.py:3:5',
  },
  {
    'python: an option of the command line is used wherever the same variable has it',
    {
      ['a.py'] = 'class C:\n    out = 1\n',
      ['b.py'] = 'def f():\n    args = p.parse_args()\n    print(args.out, args.out)\n',
    },
    'b.py',
    2,
    15,
    'references',
    'b.py:2:15 b.py:2:25',
  },
  {
    'python: a dunder attribute set through a variable is none of the one class that has it as well',
    {
      ['a.py'] = 'class C:\n    __signature__ = 1\n',
      ['b.py'] = 'def f(c):\n    c.__signature__ = 2\n',
    },
    'b.py',
    1,
    6,
    'definition',
    'b.py:1:6',
  },
  {
    'python: an import is a usage, even the only one, and a definition is not',
    {
      ['a.py'] = 'def f(): pass\n',
      ['b.py'] = 'from a import f\n',
    },
    'a.py',
    0,
    4,
    'usages',
    'b.py:0:14',
  },
  {
    'python: an attribute set through a variable is a use of a property, not of a method of the same name',
    {
      ['a.py'] = 'class Conf:\n    @property\n    def debug(self): pass\n    @debug.setter\n    def debug(self, v): pass\n',
      ['b.py'] = 'from a import Conf\nc = Conf()\nc.debug = True\nif c.debug: pass\n',
      ['o.py'] = 'class Other:\n    def debug(self): return self.debug()\n',
    },
    'b.py',
    2,
    2,
    'references',
    'a.py:2:8 a.py:3:5 a.py:4:8 b.py:2:2 b.py:3:5',
  },
  {
    'python: an attribute set through a variable is no use of a method defined twice',
    {
      ['a.py'] = 'class Conf:\n    @overload\n    def debug(self): pass\n    def debug(self, v=1): return self.debug()\n',
      ['b.py'] = 'def f(c):\n    c.debug = True\n    return c.debug\n',
    },
    'a.py',
    2,
    8,
    'references',
    'a.py:2:8 a.py:3:38 a.py:3:8',
  },
  {
    'lua: a field set through a variable of unknown type leads to the table that defines it, not one of a plain table',
    {
      ['a.lua'] = 'local C = {}\nfunction C.new()\n  local self = setmetatable({}, C)\n  self.name = 1\n  return self\nend\n'
        .. 'local o = C.new()\no.name = 2\nprint(o.name)\nlocal own = {}\nown.name = 3\nprint(own.name)\n',
    },
    'a.lua',
    3,
    7,
    'references',
    'a.lua:3:7 a.lua:7:2 a.lua:8:8',
  },
  {
    'lua: a key of the table that a file returns is not one of another table without a name in there',
    {
      ['m.lua'] = 'local function late(get) return { get = get } end\nfoo({ get = 1 })\nreturn { get = 1, late = late, { get = 2 } }\n',
      ['u.lua'] = "require('m').get()\n",
    },
    'm.lua',
    2,
    9,
    'rename',
    'm.lua:2:9 u.lua:0:13',
  },
  {
    'lua: a key of a table without a name may be called like one of another such table',
    { ['m.lua'] = 'foo({ get = 1 })\nbar({ zz = 2 })\n' },
    'm.lua',
    0,
    6,
    'rename',
    'm.lua:0:6',
  },
  {
    'lua: a member of another module, or a function of its own that an object gets, is no use of the one a table defines',
    {
      ['base.lua'] = 'local Base = {}\nBase.run = 1\nreturn Base\n',
      ['sub.lua'] = "local Sub = require('base'):extend()\nSub.run = 2\nprint(Sub.run)\nreturn Sub\n",
      ['win.lua'] = 'local win = open()\nwin.run = function() end\nwin.run()\n',
    },
    'base.lua',
    1,
    5,
    'references',
    'base.lua:1:5',
  },
  {
    'lua: a method of an object of unknown type is no use of the methods of the same name in other tables',
    {
      ['item.lua'] = 'local Item = {}\nfunction Item:cost() return 1 end\nlocal Sale = setmetatable({}, { __index = Item })\n'
        .. 'function Sale:cost() return Item.cost(self) end\nSale:cost()\n',
      ['other.lua'] = 'local Other = {}\nfunction Other:cost() return self:cost() end\nreturn Other\n',
    },
    'item.lua',
    3,
    14,
    'references',
    'item.lua:3:14 item.lua:4:5',
  },
  {
    'lua: the keys of tables without a name are the same where the tables are given to the same function',
    {
      ['m.lua'] = 'local a = new({ on = 1 })\nx:add({ on = 1 })\nx:add({ on = 2, { on = 3 } }, { on = 4 })\n'
        .. "x.keys = { { on = 1 }, ['a-b'] = { on = 2 } }\nlocal function f() return { on = 1 } end\n",
    },
    'm.lua',
    1,
    8,
    'rename',
    'm.lua:1:8 m.lua:2:18 m.lua:2:8',
  },
  {
    'lua: the keys of what is put into one list are the same, those of another list are not',
    {
      ['m.lua'] = 'local list, more = { { on = 1 } }, {}\ntable.insert(list, { on = 2 })\nlist[#list + 1] = { on = 3 }\n'
        .. 'table.insert(more, { on = 4 })\nmore[1] = { on = 5 }\nlocal function f(list) list[1] = { on = 6 } end\n',
    },
    'm.lua',
    1,
    21,
    'rename',
    'm.lua:0:23 m.lua:1:21 m.lua:2:20',
  },
  {
    'lua: a global set as a field of `_G` is the global, its uses without `_G` too',
    {
      ['a.lua'] = '_G.App = {}\nApp.x = 1\nfunction _G.run() end\n',
      ['b.lua'] = 'print(App.x, _G.App)\n',
      ['c.lua'] = 'local function f(App) return App end\n',
    },
    'a.lua',
    0,
    3,
    'rename',
    'a.lua:0:3 a.lua:1:0 b.lua:0:16 b.lua:0:6',
  },
  {
    'lua: a field of `_G` that is called like a local of the file is not that local',
    { ['a.lua'] = 'local function run() end\n_G.run = run\n', ['b.lua'] = 'run()\n' },
    'a.lua',
    0,
    15,
    'rename',
    'a.lua:0:15 a.lua:1:9',
  },
  {
    'lua: a member of a table reached from a global is the one that has the same path',
    {
      ['meta.lua'] = 'function vim.fn.line(e) end\n',
      ['o.lua'] = 'local M = {}\nfunction M.line() end\nother({ line = 1 })\nother({ fn = 1 })\nreturn M\n',
      ['u.lua'] = "vim.fn.line('.')\nlocal fn, api = vim.fn, vim.api\nfn.line('.')\napi.line()\nx.fn.line()\nvim.fn['line'] = 1\n",
    },
    'meta.lua',
    0,
    16,
    'rename',
    'meta.lua:0:16 u.lua:0:7 u.lua:2:3 u.lua:5:8',
  },
  {
    'lua: what is set again on a table reached from a global is the function that a module of that path defines',
    {
      ['vim/ui.lua'] = 'local M = {}\nfunction M.pick() end\nreturn M\n',
      ['t.lua'] = 'vim.ui.pick = function() end\nvim.ui.pick()\n',
      ['o.lua'] = 'local M = {}\nfunction M.pick() end\nreturn M\n',
    },
    't.lua',
    1,
    7,
    'definition',
    't.lua:0:7 ui.lua:1:11',
  },
  {
    'lua: a member of a global that is set to a module is the one of that module',
    {
      ['lib/util.lua'] = 'local M = setmetatable({}, {})\nfunction M.load() end\nreturn M\n',
      ['init.lua'] = "_G.App = require('lib.util')\nreturn { pick = 1, load = 2 }\n",
      ['u.lua'] = 'App.load()\n',
    },
    'u.lua',
    0,
    4,
    'definition',
    'util.lua:1:11',
  },
  {
    'lua: a module reached through a global is not the one that a local of that name stands for',
    {
      ['lib/cmp.lua'] = "local M = {}\nfunction M.add() end\nfunction M.go() App.cmp.add() end\nlocal cmp = require('cmp')\ncmp.add()\nreturn M\n",
      ['lib/util.lua'] = 'local M = {}\nfunction M.add() end\nreturn M\n',
      ['init.lua'] = '_G.App = {}\n',
      ['u.lua'] = "local cmp = require('lib.util')\nApp.cmp.add()\ncmp.add()\n",
    },
    'lib/cmp.lua',
    1,
    11,
    'rename',
    'cmp.lua:1:11 cmp.lua:2:24 u.lua:1:8',
  },
  {
    'lua: a parameter has its name in the comment above the function as well',
    {
      ['m.lua'] = '---@param on? string\n\n--- About on.\n---@param on? string on or off\n---@param only string\nlocal function f(on, only) return on, only end\n',
    },
    'm.lua',
    5,
    34,
    'rename',
    'm.lua:3:10 m.lua:5:17 m.lua:5:34',
  },
  {
    'lua: the comment above a function does not tell of the parameters of another one that starts in its line',
    { ['m.lua'] = '---@param on string\nlocal function f(on) return function(on) end end\n' },
    'm.lua',
    1,
    37,
    'rename',
    'm.lua:1:37',
  },
  {
    'lua: a table of the host is not the one of the same name in a table of the file',
    {
      ['m.lua'] = 'local M = { fn = {} }\nfunction M.fn.line() end\nvim.fn.line(M.fn.line())\nreturn M\n',
    },
    'm.lua',
    1,
    14,
    'rename',
    'm.lua:1:14 m.lua:2:17',
  },
  {
    'lua: a member of the tables that a global of the host or the language has is no function of the project',
    {
      ['util/diagnostic.lua'] = 'local M = {}\nfunction M.disable() end\nfunction M.concat() M.disable() end\nreturn M\n',
      ['u.lua'] = 'vim.diagnostic.disable()\nfoo({ diagnostic = 1, table = 2 })\ntable.concat({})\n',
    },
    'util/diagnostic.lua',
    1,
    11,
    'rename',
    'diagnostic.lua:1:11 diagnostic.lua:2:22',
  },
  {
    'lua: nor is one of a table that comes with the language',
    {
      ['m.lua'] = 'local M = {}\nfunction M.concat() end\nreturn M\n',
      ['u.lua'] = 'foo({ table = 2 })\ntable.concat({})\n',
    },
    'u.lua',
    1,
    6,
    'definition',
    '',
  },
  {
    'lua: a method that strings have, on something of unknown type, is not the function of the project',
    {
      ['m.lua'] = 'local M = {}\nfunction M.format(s, x) return s:format(1), x.format(1) end\nreturn M\n',
    },
    'm.lua',
    1,
    11,
    'rename',
    'm.lua:1:11 m.lua:1:46',
  },
  {
    'lua: a table reached through a field that is called like a required module keeps its methods',
    {
      ['a.lua'] = "local config = require('conf')\nlocal git = require('git')\nprint(config.title, git.config.get('x'))\n",
      ['git.lua'] = "return { config = require('gitconf') }\n",
      ['gitconf.lua'] = 'local M = {}\nfunction M.get(key) return key end\nreturn M\n',
      ['conf.lua'] = "return { title = 'a' }\n",
    },
    'gitconf.lua',
    1,
    11,
    'references',
    'a.lua:2:31 gitconf.lua:1:11',
  },
  {
    'javascript: super.m() is the method of the base class, never the one that overrides it',
    {
      ['a.js'] = 'class A { m() {} }\nclass B extends A { m() { super.m(); const f = () => super.m(); super.x.m(); } }\nclass C /* no base */ { m() { super.m(); } }\n',
    },
    'a.js',
    1,
    32,
    'references',
    'a.js:0:10 a.js:1:32 a.js:1:59 a.js:1:72',
  },
  {
    'c++: `struct pet *pet;` names the struct, not the field it declares',
    { ['a.hpp'] = 'struct user { struct pet *pet; };\nstruct pet { int age; };\n' },
    'a.hpp',
    0,
    21,
    'definition',
    'a.hpp:1:7',
  },
  {
    'tsx: super.m() reaches an imported base class, also through a namespace and from an assignment',
    {
      ['a.ts'] = 'class Root { m() {} }\nexport class A<T> extends Root {}\n',
      ['b.tsx'] = "import { A } from './a';\nimport * as ns from './a';\nclass B extends A<X> { m() { super.m(); } }\nclass C extends ns.A<X> { n() { super.m = 1; } }\n",
    },
    'b.tsx',
    2,
    35,
    'references',
    'a.ts:0:13 b.tsx:2:35 b.tsx:3:38',
  },
  {
    'java: super.f() is a member of the base class, X.super.f() of an interface or of the class around',
    {
      ['p/A.java'] = 'package p;\npublic class A { int f; int f() { return f; } }\n',
      ['p/I.java'] = 'package p;\ninterface I { default int f() { return 1; } }\n',
      ['q/B.java'] = 'package q;\nimport p.A;\nclass B extends A implements p.I {\n  int f() { return super.f; }\n  int g() { return super.f() + I.super.f(); }\n'
        .. '  Object o = new A() { int f() { return super.f() + B.super.f(); } };\n  F h = super::f;\n}\nclass C { int f() { return super.f(); } }\nclass D extends p.A { int g() { return super.f(); } }\n',
    },
    'q/B.java',
    4,
    25,
    'references',
    'A.java:1:28 B.java:4:25 B.java:5:46 B.java:5:60 B.java:6:15 B.java:9:45',
  },
  {
    'java: what a file imports with a wildcard is not passed on to the files that import it',
    {
      ['p/Lib.java'] = 'package p;\npublic class Lib {}\n',
      ['p/A.java'] = 'package p;\nimport q.*;\nclass A extends Lib {}\n',
      ['q/B.java'] = 'package q;\nimport r.*;\npublic class B {}\n',
      ['r/Lib.java'] = 'package r;\npublic class Lib {}\n',
    },
    'r/Lib.java',
    1,
    13,
    'implementation',
    'Lib.java:1:13',
  },
  {
    'cpp: implicit-this member in an out-of-line body binds to the class in the included header, not a same-named field elsewhere',
    {
      ['shape.hpp'] = 'struct Shape { int w_; int area(); };\n',
      ['other.hpp'] = 'struct Other { int w_; };\n',
      ['shape.cpp'] = '#include "shape.hpp"\nint Shape::area() { return w_; }\n',
    },
    'shape.cpp',
    1,
    27,
    'definition',
    'shape.hpp:0:19',
  },
  {
    'cpp: namespace alias binds g::area to the file the aliased namespace names',
    {
      ['geo.hpp'] = 'namespace geo { int area(int w); }\n',
      ['misc.hpp'] = 'namespace misc { int area(int w); }\n',
      ['main.cpp'] = '#include "geo.hpp"\n#include "misc.hpp"\nnamespace g = geo;\nint x = g::area(2);\n',
    },
    'main.cpp',
    3,
    11,
    'definition',
    'geo.hpp:0:20',
  },
  {
    'cpp: ns::f() finds the declaration in the header and the definition in the reopened namespace',
    {
      ['g.hpp'] = 'namespace geo { int area(int w); }\n',
      ['g.cpp'] = '#include "g.hpp"\nnamespace geo { int area(int w) { return w; } }\n',
      ['m.cpp'] = '#include "g.hpp"\nint z = geo::area(2);\n',
    },
    'm.cpp',
    1,
    13,
    'references',
    'g.cpp:1:20 g.hpp:0:20 m.cpp:1:13',
  },
  {
    'cpp: an inner namespace is one in all files, but for one in another namespace',
    {
      ['g.hpp'] = 'namespace geo { namespace in { int area(); } }\n',
      ['g.cpp'] = 'namespace geo::in { int area() { return 1; } }\nint z = geo::in::area();\n',
      ['o.cpp'] = 'namespace x { namespace geo { namespace in {} } }\nnamespace y { namespace in {} }\n',
    },
    'g.hpp',
    0,
    26,
    'rename',
    'g.cpp:0:15 g.cpp:1:13 g.hpp:0:26',
  },
  {
    'cpp: a namespace behind a macro is one, however the parser reads it',
    {
      ['g.hpp'] = 'namespace geo {\nNS_BEGIN\nnamespace geometry_impl {\nint area();\nint side();\n}\nNS_END\n}\n',
      ['g.cpp'] = '#include "g.hpp"\nnamespace geo {\nNS_BEGIN\nnamespace geometry_impl {\nint area() { return 1; }\nint side() { return area(); }\n}\nNS_END\n}\n',
      ['m.cpp'] = '#include "g.hpp"\nint z = geo::geometry_impl::area();\n',
    },
    'g.cpp',
    4,
    4,
    'references',
    'g.cpp:4:4 g.cpp:5:20 g.hpp:3:4 m.cpp:1:28',
  },
  {
    'cpp: a namespace without a name behind a macro has the names of the one around it',
    {
      ['g.cpp'] = 'namespace geo {\nNS_BEGIN\nnamespace {\nint area() { return 1; }\n}\nint A::get() { return area(); }\nNS_END\n}\n',
      ['o.cpp'] = 'namespace geo {\nint area();\n}\n',
    },
    'g.cpp',
    3,
    4,
    'references',
    'g.cpp:3:4 g.cpp:5:22',
  },
  {
    'cpp: a class behind the macro that opens a namespace is one',
    {
      ['g.hpp'] = 'namespace geo {\nNS_BEGIN\nclass Shapes : public Base {\n public:\n int area();\n int w;\n};\nNS_END\n}\n',
      ['g.cpp'] = '#include "g.hpp"\nnamespace geo {\nNS_BEGIN\nint Shapes::area() { return w; }\nNS_END\n}\n',
      ['m.cpp'] = '#include "g.hpp"\nint f(geo::Shapes &s) { return s.w + s.area(); }\n',
    },
    'm.cpp',
    1,
    39,
    'references',
    'g.cpp:3:12 g.hpp:4:5 m.cpp:1:39',
  },
  {
    'c: a namespace for C++ only is no function around what stands in it',
    {
      ['g.h'] = '#include <a.h>\n#ifdef __cplusplus\nextern "C" {\nnamespace geo {\nnamespace impl {\n#endif\nint area(int w);\nstatic inline int twice(int w) { return area(w); }\n#ifdef __cplusplus\n}\n}\n}\n#endif\n',
      ['g.c'] = '#include "g.h"\n#ifdef __cplusplus\nextern "C" {\nnamespace geo {\nnamespace impl {\n#endif\nint area(int w) { return w; }\n#ifdef __cplusplus\n}\n}\n}\n#endif\nint side(void) { return area(1); }\n',
    },
    'g.c',
    6,
    4,
    'references',
    'g.c:12:24 g.c:6:4 g.h:6:4 g.h:7:40',
  },
  {
    'c: a namespace for C++ only is none for the C files of a project with both',
    {
      ['n.cpp'] = '#include "g.h"\nint n = geo::impl::area(1);\nnamespace own { int area(); }\n',
      ['o.c'] = 'int area(int w);\n',
      ['g.h'] = '#include <a.h>\n#ifdef __cplusplus\nextern "C" {\nnamespace geo {\nnamespace impl {\n#endif\nint area(int w);\nstatic inline int twice(int w) { return area(w); }\n#ifdef __cplusplus\n}\n}\n}\n#endif\n',
      ['g.c'] = '#include "g.h"\n#ifdef __cplusplus\nextern "C" {\nnamespace geo {\nnamespace impl {\n#endif\nint area(int w) { return w; }\n#ifdef __cplusplus\n}\n}\n}\n#endif\nint side(void) { return area(1); }\n',
    },
    'g.c',
    6,
    4,
    'references',
    'g.c:12:24 g.c:6:4 g.h:6:4 g.h:7:40 n.cpp:1:19 o.c:0:4',
  },
  {
    'c: a function in the body of a namespace for C++ only is found from C',
    {
      ['g.h'] = '#ifdef __cplusplus\nextern "C" {\nnamespace geo {\n#endif\nstatic inline int area(int w) { return w; }\n#ifdef __cplusplus\n}\n}\n#endif\n',
      ['g.c'] = '#include "g.h"\nint side(void) { return area(1); }\n',
      ['n.cpp'] = 'namespace own { int area() { return 1; } }\n',
    },
    'g.c',
    1,
    24,
    'definition',
    'g.h:4:18',
  },
  {
    'c: what a header has for C++ only is not the function of a C file that includes it',
    {
      ['g.h'] = 'int start(void);\n#if defined(__cplusplus)\n#ifndef X\nnamespace geo {\ninline int area(int w) { return w; }\n}\n#endif\n#endif\n',
      ['a.c'] = '#include "g.h"\nint area(int w) { return 2 * w; }\nint side(void) { return area(1); }\n',
      ['n.cpp'] = '#include "g.h"\nint n = geo::area(1);\n',
    },
    'n.cpp',
    1,
    13,
    'references',
    'g.h:4:11 n.cpp:1:13',
  },
  {
    'c: `extern inline` of a function a header has as `static inline` is that one',
    {
      ['g.h'] = 'static inline int area(int w) { return w; }\n',
      ['g.c'] = '#include "g.h"\nextern inline int area(int w);\n',
      ['m.c'] = '#include "g.h"\nint side(void) { return area(1); }\n',
    },
    'g.c',
    1,
    18,
    'references',
    'g.c:1:18 g.h:0:18 m.c:1:24',
  },
  {
    "c: a prototype is no definition's when two headers it includes have one",
    {
      ['x.h'] = 'static inline int area(int w) { return w; }\n',
      ['y.h'] = 'static inline int area(int w) { return 2 * w; }\n',
      ['g.h'] = '#ifdef X\n#include "x.h"\n#else\n#include "y.h"\n#endif\nint area(int w);\n',
      ['m.c'] = '#include "g.h"\nint side(void) { return area(1); }\n',
    },
    'g.h',
    5,
    4,
    'references',
    'g.h:5:4 m.c:1:24',
  },
  {
    'cpp: a prototype the parser takes for a variable, as `void` has none, leads to the body',
    {
      ['g.hpp'] = 'void send(conn *c, void (*fail)(conn *c));\n',
      ['g.cpp'] = '#include "g.hpp"\nvoid send(conn *c, void (*fail)(conn *c)) {}\n',
    },
    'g.hpp',
    0,
    5,
    'definition',
    'g.cpp:1:5',
  },
  {
    'cpp: a class with two macros in front of its name is called what stands last',
    {
      ['g.hpp'] = 'class API WARN_UNUSED Mutex final {\npublic:\n void lock();\n};\nclass API WARN_UNUSED Mutex2 : public Base {\n void lock();\n};\n',
      ['g.cpp'] = '#include "g.hpp"\nvoid Mutex::lock() {}\nvoid Mutex2::lock() {}\n',
    },
    'g.cpp',
    1,
    12,
    'references',
    'g.cpp:1:12 g.hpp:2:6',
  },
  {
    'cpp: a prototype behind a macro is no member of the qualified type it gives',
    {
      ['g.hpp'] = 'namespace geo {\nCONST std::chrono::nanoseconds convert(int d);\n}\n',
      ['g.cpp'] = '#include "g.hpp"\nnamespace geo {\nstd::chrono::nanoseconds convert(int d) { return f(d); }\n}\n',
    },
    'g.cpp',
    2,
    25,
    'references',
    'g.cpp:2:25 g.hpp:1:31',
  },
  {
    'python: from-import picks one of two same-named top-level functions',
    {
      ['x.py'] = 'def get():\n    pass\n',
      ['y.py'] = 'def get():\n    pass\n',
      ['z.py'] = 'from y import get\nget()\n',
    },
    'z.py',
    1,
    0,
    'definition',
    'y.py:0:4',
  },
  {
    'python: a renamed import is followed to the original name in its module',
    {
      ['x.py'] = 'def get():\n    pass\n',
      ['y.py'] = 'def get():\n    pass\n',
      ['z.py'] = 'from y import get as fetch\nfetch()\n',
    },
    'z.py',
    1,
    0,
    'definition',
    'y.py:0:4',
  },
  {
    'javascript: renamed import follows the original name into the imported file, not a same-named export elsewhere',
    {
      ['a.js'] = 'function foo() {}\nfunction bar() {}\nexport { foo, bar as baz };\n',
      ['b.js'] = "import { foo as f, baz } from './a';\nf();\nbaz();\n",
      ['c.js'] = 'export function foo() {}\n',
    },
    'b.js',
    1,
    0,
    'definition',
    'a.js:0:9',
  },
  {
    "typescript: member reached through a namespace import binds to that module's export",
    {
      ['shapes.ts'] = 'export function area(r: number) { return r; }\n',
      ['other.ts'] = 'export function area() {}\n',
      ['use.ts'] = "import * as shapes from './shapes';\nshapes.area(1);\n",
    },
    'use.ts',
    1,
    7,
    'definition',
    'shapes.ts:0:16',
  },
  {
    'typescript: a string key of an object of unknown type leads nowhere, whatever else has that name',
    { ['a.ts'] = "export const cfg = { host: 1 };\nconst headers = f();\nheaders['host'];\n" },
    'a.ts',
    2,
    9,
    'definition',
    '',
  },
  {
    'rust: aliased import from a use list is followed to util/mod.rs, not other.rs',
    {
      ['main.rs'] = 'mod util;\nmod other;\nuse util::{go as start};\nfn main() { start(); util::go(); }\n',
      ['util/mod.rs'] = 'pub fn go() {}\n',
      ['other.rs'] = 'pub fn go() {}\n',
    },
    'main.rs',
    3,
    12,
    'definition',
    'mod.rs:0:7',
  },
  {
    'rust: fields in struct literals and patterns belong to the named type',
    {
      ['a.rs'] = 'pub struct A { pub x: i32 }\npub fn f() -> A { A { x: 1 } }\n',
      ['b.rs'] = 'pub struct B { pub x: i32 }\npub fn f() -> B { let B { x: q } = B { x: 1 }; B { x: q } }\n',
    },
    'b.rs',
    0,
    19,
    'references',
    'b.rs:0:19 b.rs:1:26 b.rs:1:39 b.rs:1:51',
  },
  {
    "go: aliased imports pick the package directory: b.New is beta's New, not alpha's",
    {
      ['main.go'] = 'package main\n\nimport (\n\ta "lib/alpha"\n\tb "lib/beta"\n)\n\nfunc main() {\n\t_ = a.New()\n\t_ = b.New()\n}\n',
      ['lib/alpha/alpha.go'] = 'package alpha\n\nfunc New() int { return 1 }\n',
      ['lib/beta/make.go'] = 'package beta\n\nfunc New() int { return 2 }\n',
    },
    'main.go',
    9,
    7,
    'references',
    'main.go:9:7 make.go:2:5',
  },
  {
    'java: import picks between two classes of the same name in different packages',
    {
      ['a/Util.java'] = 'package a;\npublic class Util {\n  public static int size() { return 1; }\n}\n',
      ['b/Util.java'] = 'package b;\n// the other one\npublic class Util {\n  public static int size() { return 2; }\n}\n',
      ['c/Main.java'] = 'package c;\nimport b.Util;\nclass Main {\n  int f() { return Util.size(); }\n}\n',
    },
    'c/Main.java',
    3,
    19,
    'definition',
    'Util.java:2:13',
  },
  {
    'zig: references of a pub fn through a module alias and an item import leave out the same-named fn',
    {
      ['lib.zig'] = 'pub fn add(a: u8) u8 {\n    return a;\n}\npub fn two() u8 {\n    return add(2);\n}\n',
      ['other.zig'] = 'pub fn add(a: u8) u8 {\n    return a + 1;\n}\n',
      ['main.zig'] = 'const lib = @import("lib.zig");\nconst o = @import("other.zig");\nconst add = @import("lib.zig").add;\npub fn f() u8 {\n    return lib.add(1) + o.add(2) + add(3);\n}\n',
    },
    'lib.zig',
    0,
    7,
    'references',
    'lib.zig:0:7 lib.zig:4:11 main.zig:2:31 main.zig:2:6 main.zig:4:15 main.zig:4:35',
  },
  {
    'typescript: a component is found through a barrel file next to its module',
    {
      ['components/Button.ts'] = 'export const Button = () => null;\n',
      ['components/index.ts'] = "export { Button } from './Button';\n",
      ['a.ts'] = "import { Button } from './components';\nexport const x = Button;\n",
    },
    'a.ts',
    1,
    17,
    'definition',
    'Button.ts:0:13',
  },
  {
    'cpp: a bare member in the body of an out-of-line constructor is one of its class, not of another in the namespace',
    {
      ['a.hpp'] = 'namespace app {\nclass Alpha { Alpha(); int size_; };\nclass Beta { Beta(); int size_; };\n}\n',
      ['b.cpp'] = '#include "a.hpp"\nnamespace app {\nBeta::Beta() { size_ = 2; }\n}\n',
    },
    'b.cpp',
    2,
    15,
    'definition',
    'a.hpp:2:25',
  },
  {
    'javascript: an export reaches the files that import it, not a global of the same name',
    {
      ['a.js'] = 'export function fetch() {}\n',
      ['b.js'] = "fetch('x');\n",
      ['c.js'] = "import { fetch } from './a';\nfetch();\n",
    },
    'a.js',
    0,
    16,
    'references',
    'a.js:0:16 c.js:0:9 c.js:1:0',
  },
  {
    'zig: a chain of modules is followed over lines and comments, and to the end',
    {
      ['net.zig'] = 'pub const Timer = @import("t.zig");\npub const lone = 1;\n',
      ['other.zig'] = 'pub const lone = 1;\n',
      ['t.zig'] = 'n: u8,\n',
      ['mid.zig'] = 'pub const net = @import("net.zig");\n',
      ['root.zig'] = 'pub const mid = @import("mid.zig");\npub const net = @import("other.zig");\n',
      ['b.zig'] = 'const m = @import("root.zig");\nconst a = m.mid.net.lone + m.net.lone;\nconst b = m.mid.net\n    // why\n    .lone;\n',
    },
    'net.zig',
    1,
    10,
    'rename',
    'b.zig:1:20 b.zig:4:5 net.zig:1:10',
  },
  {
    'zig: a module given to another file is renamed where the line ends before its name',
    {
      ['net.zig'] = 'pub const Timer = @import("t.zig");\n',
      ['t.zig'] = 'n: u8,\n',
      ['root.zig'] = 'pub const net = @import("net.zig");\n',
      ['b.zig'] = 'const m = @import("root.zig");\nvar a: m.net.Timer = undefined;\nvar b: m.net\n    .Timer = undefined;\n',
    },
    'net.zig',
    0,
    10,
    'rename',
    'b.zig:1:13 b.zig:3:5 net.zig:0:10',
  },
  {
    'zig: `.name` in a declaration with a type is a member of that',
    {
      ['Uri.zig'] = 'const Uri = @This();\nraw: u8,\npub fn from(a: u8) !Uri {}\ntest {\n    var b: Uri = try .from(1);\n    var c: Url = .from(2);\n    var d: Uri = f(.from(2));\n}\n',
      ['Url.zig'] = 'pub fn from(a: u8) void {}\n',
      ['m.zig'] = 'const Uri = @import("Uri.zig");\nconst Url = @import("Url.zig");\nconst a: Uri = .from(1);\nconst b: Url = .from(1);\nconst c = .from(1);\n',
    },
    'Uri.zig',
    2,
    7,
    'rename',
    'Uri.zig:2:7 Uri.zig:4:22 m.zig:2:16',
  },
  {
    'zig: a package is the file that build.zig says, and otherwise nothing of the project',
    {
      ['build.zig'] = 'const m = b.addModule("lib", .{\n    .target = t,\n    .root_source_file = b.path("src/root.zig"),\n});\n'
        .. 'const n = b.addModule("no", .{});\nconst o = b.createModule(.{ .root_source_file = b.path("src/trace.zig") });\n',
      ['src/root.zig'] = 'pub const Sub = @import("sub.zig");\n',
      ['src/sub.zig'] = 'pub fn run() void {}\n',
      ['src/trace.zig'] = 'pub fn run() void {}\n',
      ['src/no.zig'] = 'pub fn run() void {}\n',
      ['tests/a.zig'] = 'const lib = @import("lib");\nconst Sub = lib.Sub;\nconst t = @import("trace");\nconst n = @import("no");\ntest {\n    Sub.run();\n    t.run();\n    n.run();\n}\n',
    },
    'src/sub.zig',
    0,
    7,
    'references',
    'a.zig:5:8 sub.zig:0:7',
  },
  {
    'zig: `root` is the file a program starts in, not the root.zig of a library',
    {
      ['build.zig'] = 'const m = b.createModule(.{ .root_source_file = b.path("src/root.zig") });\n',
      ['src/root.zig'] = 'pub fn run() void {}\n',
      ['src/main.zig'] = 'const root = @import("root");\ntest {\n    root.run();\n}\n',
    },
    'src/root.zig',
    0,
    7,
    'rename',
    'root.zig:0:7',
  },
  {
    'python: a stub declares what the module next to it defines, however others reach that',
    {
      ['pkg/__init__.py'] = 'from .impl import run, C\n',
      ['pkg/__init__.pyi'] = 'from .impl import run as run, C as C\n',
      ['pkg/impl.py'] = 'def run(x): pass\nclass C:\n    def go(self): self.go()\n',
      ['pkg/impl.pyi'] = 'def run(x: int) -> None: ...\nclass C:\n    def go(self) -> None: ...\n',
      ['use.py'] = 'import pkg as p\np.run(1)\np.C.go()\n',
      ['other.py'] = 'def run(x): pass\n',
    },
    'pkg/impl.py',
    0,
    4,
    'references',
    '__init__.py:0:18 __init__.pyi:0:18 __init__.pyi:0:25 impl.py:0:4 impl.pyi:0:4 use.py:1:2',
  },
  {
    "python: a name nothing in the file binds is the builtin, not another file's definition",
    {
      ['s.py'] = 'def len(x):\n    pass\n',
      ['t.py'] = 'print(len([]))\n',
    },
    's.py',
    0,
    4,
    'references',
    's.py:0:4',
  },
  {
    'rust: `use crate::name` brings in a function and a module, told apart by the `::` behind a use',
    {
      ['lib.rs'] = 'mod fuzzy;\nmod user;\npub fn fuzzy() {}\n',
      ['fuzzy.rs'] = 'pub fn score() {}\n',
      ['user.rs'] = 'use crate::fuzzy;\nfn go() { fuzzy(); fuzzy::score(); }\n',
    },
    'lib.rs',
    2,
    7,
    'references',
    'lib.rs:2:7 user.rs:0:11 user.rs:1:10',
  },
  {
    'rust: items in a macro call that stands where items stand are those of the module, trait or type around it',
    {
      ['lib.rs'] = 'macro_rules! cfg_a { ($($i:item)*) => { $($i)* }; }\ncfg_a! {\n  #![unix]\n  other!(1);\n  pub mod io;\n  cfg_a! { pub use io::pipe; }\n}\n',
      ['io.rs'] = 'cfg_a! {\n  /// Doc.\n  pub fn pipe() {}\n  pub struct S;\n  impl S { cfg_a! { pub fn go(&self) { pipe(); } } }\n}\n',
      ['user.rs'] = 'use crate::pipe;\nfn f() { pipe(); crate::io::pipe(); }\n',
    },
    'user.rs',
    1,
    9,
    'references',
    'io.rs:2:9 io.rs:4:39 lib.rs:5:23 user.rs:0:11 user.rs:1:28 user.rs:1:9',
  },
  {
    'rust: the whole path of a function in another crate is followed without a `use`, also in a macro call',
    {
      ['app/Cargo.toml'] = '[package]\nname = "app"\n',
      ['app/src/lib.rs'] = 'pub mod io;\n',
      ['app/src/io.rs'] = 'mod mem;\npub use self::mem::pipe;\n',
      ['app/src/io/mem.rs'] = 'pub fn pipe() {}\n',
      ['b/Cargo.toml'] = '[package]\nname = "b"\n',
      ['b/src/lib.rs'] = 'fn f() {\n  app::io::pipe();\n  assert!(app::io::pipe());\n  std::io::pipe();\n  ext::io::pipe();\n}\nmod t { use super::*; fn g() { ext::io::pipe(); } }\n',
    },
    'b/src/lib.rs',
    1,
    11,
    'references',
    'io.rs:1:19 lib.rs:1:11 lib.rs:2:19 mem.rs:0:7',
  },
  {
    'rust: a path in an attribute names a function, a single word there does not',
    {
      ['a.rs'] = 'struct S;\nimpl S { fn read() {} }\nfn test() {}\nenum E { A(#[pyo3(from = S::read)] u8) }\n#[test]\nfn f() {}\n',
    },
    'a.rs',
    1,
    12,
    'references',
    'a.rs:1:12 a.rs:3:28',
  },
  {
    'rust: a field and a method of one name are two things, also in a macro call and in a literal',
    {
      ['a.rs'] = 'struct S { park: D }\nimpl S {\n  fn new(park: D) -> S { S { park } }\n  fn park(&self) { self.park.park(); self.park(); self.park::<u8>(); }\n  fn go(&self) { m!(self.park, self.park()); }\n}\nstruct D;\nimpl D { fn park(&self) {} }\n',
    },
    'a.rs',
    0,
    11,
    'rename',
    'a.rs:0:11 a.rs:2:29 a.rs:3:24 a.rs:4:25',
  },
  {
    'rust: the `x` of `S { x }` is the field of that type, whatever others have one of that name',
    {
      ['a.rs'] = 'struct P { x: i32 }\nstruct Q { x: i32 }\nimpl P { fn new(x: i32) -> Self { m!(P { x }); Self { x } } }\nfn f(q: Q, p: P) { let Q { x } = q; let P { x } = p; Q { x }; }\n',
      ['b.rs'] = 'use crate::a::{P, Q};\nfn f(x: i32) { P { x }; Q { x } }\n',
    },
    'a.rs',
    0,
    11,
    'rename',
    'a.rs:0:11 a.rs:2:41 a.rs:2:54 a.rs:3:44 b.rs:1:19',
  },
  {
    'rust: a macro is reached by the name of its crate, or an import from there, and is not the one of `std`',
    {
      ['my-lib/Cargo.toml'] = '[package]\nname = "my-lib"\n',
      ['my-lib/src/lib.rs'] = '#[macro_use]\nmod macros;\nmod use_it;\n',
      ['my-lib/src/macros.rs'] = '#[macro_export]\nmacro_rules! pin { () => {} }\n',
      ['my-lib/src/use_it.rs'] = 'use ext::*;\nfn f() { pin!(); }\n',
      ['app/Cargo.toml'] = '[package]\nname = "app"\n',
      ['app/src/main.rs'] = 'mod b;\nmod c;\nfn f() { my_lib::pin!(); m!(my_lib::pin!(), std::pin::pin!()); std::pin::pin!(); ext::pin!(); }\n',
      ['app/src/b.rs'] = 'use ext::*;\nuse my_lib::pin;\nfn f() { pin!(); }\n',
      ['app/src/c.rs'] = 'use std::pin::pin;\nfn f() { pin!(); }\n',
    },
    'my-lib/src/macros.rs',
    1,
    13,
    'rename',
    'b.rs:1:12 b.rs:2:9 macros.rs:1:13 main.rs:2:17 main.rs:2:36 use_it.rs:1:9',
  },
  {
    'rust: `$crate` in a macro is the crate of that',
    {
      ['src/lib.rs'] = 'mod mac;\npub fn go() {}\npub mod m { pub fn go() {} }\n',
      ['src/mac.rs'] = '#[macro_export]\nmacro_rules! go { () => { $crate::go!(1); $crate::go(); $crate::m::go() } }\n',
    },
    'src/lib.rs',
    1,
    7,
    'rename',
    'lib.rs:1:7 mac.rs:1:50',
  },
  {
    'rust: a macro that calls itself with `$crate` is renamed there, too',
    { ['src/lib.rs'] = 'macro_rules! go { () => { $crate::go!(1); $crate::go() } }\n' },
    'src/lib.rs',
    0,
    13,
    'rename',
    'lib.rs:0:13 lib.rs:0:34',
  },
  {
    'rust: another crate is not the file of its name in a package that this one does not see',
    {
      ['ut/Cargo.toml'] = '[package]\nname = "ut"\n',
      ['ut/src/lib.rs'] = 'mod tracing;\nfn f() { trace!(); tracing::trace!(); }\n',
      ['ut/src/tracing.rs'] = 'macro_rules! trace { () => {} }\npub fn trace() {}\n',
      ['tk/Cargo.toml'] = '[package]\nname = "tk"\n',
      ['tk/src/lib.rs'] = 'fn f() { tracing::trace!(); tracing::trace(); }\n',
      ['tk/src/b.rs'] = 'use other::*;\nfn f() { tracing::trace!(); }\n',
    },
    'ut/src/tracing.rs',
    0,
    13,
    'rename',
    'lib.rs:1:28 lib.rs:1:9 tracing.rs:0:13',
  },
  {
    'rust: a function of another crate is not that of a file called like the crate',
    {
      ['ut/Cargo.toml'] = '[package]\nname = "ut"\n',
      ['ut/src/lib.rs'] = 'mod tracing;\nfn f() { tracing::go(); }\n',
      ['ut/src/tracing.rs'] = 'pub fn go() {}\n',
      ['tk/Cargo.toml'] = '[package]\nname = "tk"\n',
      ['tk/src/lib.rs'] = 'fn f() { tracing::go(); }\n',
    },
    'ut/src/tracing.rs',
    0,
    7,
    'rename',
    'lib.rs:1:18 tracing.rs:0:7',
  },
  {
    'rust: a path starts with what is imported under that name, in another package, too',
    {
      ['tok/Cargo.toml'] = '[package]\nname = "tok"\n',
      ['tok/src/lib.rs'] = 'pub mod rt;\n',
      ['tok/src/rt.rs'] = 'cfg_rt! { mod b; pub use self::b::Builder; }\n',
      ['tok/src/rt/b.rs'] = 'pub struct Builder;\nimpl Builder { pub fn go() {} }\n',
      ['app/Cargo.toml'] = '[package]\nname = "app"\n',
      ['app/src/lib.rs'] = 'use tok::rt::{self};\nfn f() { rt::Builder::go(); }\n',
      ['app/src/m.rs'] = 'use tok::rt as r;\nuse ext::rt;\nfn f() { r::Builder::go(); rt::Builder::go(); }\n',
    },
    'tok/src/rt/b.rs',
    1,
    22,
    'rename',
    'b.rs:1:22 lib.rs:1:22 m.rs:2:21',
  },
  {
    'rust: a method that `std` has too is renamed where the type is written, and left elsewhere',
    {
      ['a.rs'] = 'pub struct Map;\nimpl Map { pub fn iter(&self) {} }\nstruct P { map: Map, v: Vec<u8> }\nimpl P { fn f(&self, m: &Map) { self.map.iter(); self.v.iter(); m.iter(); g().iter(); } }\n',
      ['b.rs'] = 'use crate::a::Map;\nfn f(m: Map, o: Other) { m.iter(); o.iter(); }\n',
    },
    'a.rs',
    1,
    18,
    'rename',
    'a.rs:1:18 a.rs:3:41 a.rs:3:66 b.rs:1:27',
  },
  {
    'rust: a method that `std` has too, or that the one of its name calls on something else, leads nowhere',
    {
      ['a.rs'] = 'struct Q;\nimpl Q {\n  fn into_iter(self) {}\n  fn is_unnamed(&self) { self.0.is_unnamed() }\n  fn mine(&self) {}\n}\nfn f(v: V) { v.into_iter(); v.mine(); }\n',
    },
    'a.rs',
    6,
    16,
    'definition',
    '',
  },
  {
    'rust: a method is that of the type its receiver is written with, whatever others have one of that name',
    {
      ['a.rs'] = 'struct P; struct Q;\nimpl P { fn len(&self) {} fn go(&self) {} }\nimpl Q { fn len(&self) {} fn go(&self) {} }\nstruct R { q: Q }\nimpl R { fn len(&self) { self.q.len() } }\n',
    },
    'a.rs',
    4,
    32,
    'definition',
    'a.rs:2:12',
  },
  {
    'rust: a method that one of its name calls on something else is not itself',
    { ['a.rs'] = 'struct Q;\nimpl Q {\n  fn is_unnamed(&self) { self.0.is_unnamed() }\n}\n' },
    'a.rs',
    2,
    32,
    'definition',
    '',
  },
  {
    'rust: the variant of an enum that a macro makes is not that of another enum, but may be of a trait',
    {
      ['a.rs'] = 'make! { Ser { Wrap } }\npub enum Val { Wrap }\n',
      ['b.rs'] = 'use crate::a::{Ser, Val};\nfn f() { Ser::Wrap; Val::Wrap; Ser::build(); }\ntrait T { fn build() {} }\nimpl Val { fn build() {} }\n',
    },
    'b.rs',
    1,
    14,
    'definition',
    '',
  },
  {
    'rust: the bare name of an associated type is that of the type outside',
    {
      ['a.rs'] = 'pub trait Input {}\ntrait T { type Input: Input; }\nstruct Error;\nimpl T for u8 { type Error = Error; fn f() -> Error {} }\n',
      ['b.rs'] = 'use crate::a::Input;\n',
    },
    'b.rs',
    0,
    14,
    'references',
    'a.rs:0:10 a.rs:1:22 b.rs:0:14',
  },
  {
    'rust: the library of a package goes by the name that `[lib]` gives it',
    {
      ['Cargo.toml'] = '[package]\nname = "core"\n\n[lib]\nname = "_core"\n\n[[bin]]\nname = "x"\n',
      ['src/lib.rs'] = 'pub struct S;\n',
      ['tests/t.rs'] = 'use _core::S;\nfn f(s: S) {}\n',
    },
    'src/lib.rs',
    0,
    11,
    'references',
    'lib.rs:0:11 t.rs:0:11 t.rs:1:8',
  },
  {
    'rust: a module in a path is the file of that',
    MODULES,
    'src/io/util.rs',
    1,
    11,
    'definition',
    'io.rs:0:0',
  },
  {
    'rust: the crate that a path starts with is the file of that',
    MODULES,
    'tests/a.rs',
    1,
    9,
    'definition',
    'lib.rs:0:0',
  },
  {
    'rust: the module of `pub(in crate::io)` is no field',
    MODULES,
    'src/lib.rs',
    4,
    14,
    'definition',
    'io.rs:0:0',
  },
  {
    'rust: a module is used through each path to it, and is none of `std`',
    {
      ['Cargo.toml'] = '[package]\nname = "tok"\n',
      ['src/lib.rs'] = 'pub mod fs;\nmod a;\nmod b;\n',
      ['src/fs.rs'] = 'pub fn g() {}\n',
      ['src/a.rs'] = 'use crate::fs::g;\nuse std::fs::File;\nfn f() { std::fs::read(); crate::fs::g(); }\n',
      ['src/b.rs'] = 'use crate::fs;\nfn f() { fs::g(); }\nmod c { pub mod fs {} }\n',
      ['tests/t.rs'] = 'use tok::fs::g;\nfn f() { tok::fs::g(); }\n',
    },
    'src/a.rs',
    0,
    11,
    'references',
    'a.rs:0:11 a.rs:2:33 b.rs:0:11 b.rs:1:9 lib.rs:0:8 t.rs:0:9 t.rs:1:14',
  },
  {
    'rust: a module of `std` is none of the project',
    MODULES,
    'src/io/util.rs',
    3,
    14,
    'definition',
    '',
  },
  {
    'rust: the import of a name from outside leads nowhere else',
    MODULES,
    'src/io/util.rs',
    2,
    15,
    'definition',
    'util.rs:2:15',
  },
  {
    'rust: what a module only passes on from outside leads to where it does',
    MODULES,
    'src/io/util.rs',
    0,
    11,
    'definition',
    'lib.rs:2:13',
  },
  {
    'rust: a macro call around items is still a use of the macro',
    {
      ['a.rs'] = 'macro_rules! cfg_a { () => {} }\ncfg_a! {\n  fn f() {}\n}\nmod m { cfg_a! { fn g() {} } }\n',
    },
    'a.rs',
    0,
    13,
    'references',
    'a.rs:0:13 a.rs:1:0 a.rs:4:8',
  },
  {
    'rust: what is no item for sure in a macro call defines nothing, nor does the body of a macro',
    {
      ['a.rs'] = 'macro_rules! m { () => { fn f() {} } }\nmake! { fn f() {} => 1 }\nmake! { f, g }\nfn f() {}\nfn g() { f() }\n',
    },
    'a.rs',
    4,
    9,
    'definition',
    'a.rs:3:3',
  },
  {
    'java: the type written with a variable, a field or a cast tells whose member is meant, also when it is none of the project',
    {
      ['p/A.java'] = 'package p;\npublic class A { public int id() { return 1; } }\n',
      ['p/B.java'] = 'package p;\npublic class B extends A {}\n',
      ['p/C.java'] = 'package p;\npublic class C { public int id() { return 1; } }\n',
      ['q/Use.java'] = 'package q;\nimport java.time.ZoneId;\nimport p.*;\nclass Use<T extends C> {\n  B b; C c;\n  void f(A a, ZoneId b, T t, Object o, A[] as) {\n'
        .. '    a.id(); b.id(); c.id(); as.id(); ((A) o).id();\n    this.b.id(); new B().id();\n    var v = new A(); v.id();\n    for (final A c : as) c.id();\n    c.id(); g(a::id);\n  }\n}\n',
    },
    'p/A.java',
    1,
    28,
    'rename',
    'A.java:1:28 Use.java:10:17 Use.java:6:45 Use.java:6:6 Use.java:7:11 Use.java:7:25 Use.java:8:23 Use.java:9:27',
  },
  {
    'java: a class of another package has to be imported, and an import of its name comes before a wildcard',
    {
      ['p/List.java'] = 'package p;\npublic class List { public static int of() { return 1; } }\n',
      ['z/List.java'] = 'package z;\npublic class List { public static int of() { return 1; } }\n',
      ['test/p/T.java'] = 'package p;\nclass T { int f(List l) { return l.of(); } }\n',
      ['q/A.java'] = 'package q;\nimport java.util.*;\nclass A { int f(List l) { return l.of() + List.of(); } }\n',
      ['q/B.java'] = 'package q;\nimport p.*;\nimport java.util.List;\nclass B { int f(List l) { return l.of(); } }\n',
      ['q/C.java'] = 'package q;\nimport p.*;\nclass C { int f(List l) { return l.of(); } }\n',
    },
    'p/List.java',
    1,
    38,
    'rename',
    'C.java:2:35 List.java:1:38 T.java:1:35',
  },
  {
    'java: a field and a method of the same name are two things',
    {
      ['p/A.java'] = 'package p;\npublic class A {\n  private static int size; public static int size() { return size; }\n  int f(A a) { return a.size + A.size() + size(); }\n}\n',
      ['q/Use.java'] = 'package q;\nimport static p.A.size;\nclass Use { int g() { return size() + x().size; } }\n',
      ['R.java'] = 'record R(int size) { int h() { return this.size; } }\n', -- where they are one
    },
    'p/A.java',
    2,
    21,
    'rename',
    'A.java:2:21 A.java:2:61 A.java:3:24',
  },
  {
    'java: a method is renamed with its static imports, not with a field of the same name',
    {
      ['p/A.java'] = 'package p;\npublic class A {\n  private static int size; public static int size() { return size; }\n  int f(A a) { return a.size + A.size() + size(); }\n}\n',
      ['q/Use.java'] = 'package q;\nimport static p.A.size;\nclass Use { int g() { return size() + x().size; } }\n',
      ['R.java'] = 'record R(int size) { int h() { return this.size; } }\n', -- where they are one
    },
    'p/A.java',
    2,
    45,
    'rename',
    'A.java:2:45 A.java:3:33 A.java:3:42 Use.java:1:18 Use.java:2:29',
  },
  {
    'java: a component of a record is renamed with the method that reads it',
    {
      ['R.java'] = 'record R(int size) {\n  R { size = 1; }\n  int f(R r) { return size + this.size + r.size() + size(); }\n}\n',
    },
    'R.java',
    0,
    13,
    'rename',
    'R.java:0:13 R.java:1:6 R.java:2:22 R.java:2:34 R.java:2:43 R.java:2:52',
  },
  {
    'java: a method of a class without a name is not that of another one in the file',
    {
      ['A.java'] = 'interface I { void go(); }\nclass A {\n  I a = new I() { public void go() { help(); this.help(); } void help() {} };\n  Object b = new Object() { void help() {} };\n}\n',
    },
    'A.java',
    2,
    65,
    'rename',
    'A.java:2:37 A.java:2:50 A.java:2:65',
  },
  {
    'java: a method is renamed in the classes without a name that implement it',
    {
      ['A.java'] = 'interface I { void go(); }\nclass A {\n  I a = new I() { public void go() { help(); this.help(); } void help() {} };\n  Object b = new Object() { void help() {} };\n}\n',
    },
    'A.java',
    0,
    19,
    'rename',
    'A.java:0:19 A.java:2:30',
  },
  {
    'java: a method is renamed with its overrides when a base outside of the project is known not to have it',
    {
      ['R.java'] = 'import java.io.Closeable;\npublic class R implements Closeable {\n  public int peek() { return 1; }\n  public void close() {}\n}\n',
      ['T.java'] = 'class T extends R {\n  public int peek() { return 2; }\n  public void close() {}\n}\nclass U { int f(T t, R r) { return t.peek() + r.peek(); } }\n',
    },
    'R.java',
    2,
    13,
    'rename',
    'R.java:2:13 T.java:1:13 T.java:4:37 T.java:4:48',
  },
  {
    'java: a private method is not what calls of a library method of its name in other files mean',
    {
      ['Registry.java'] = 'import java.util.List;\npublic class Registry {\n  private List<String> names;\n  public void register(String n) { add(n); }\n  private void add(String n) { names().add(n); }\n}\n',
      ['Main.java'] = 'import java.util.List;\nclass Main {\n  void f(List<String> names) { names().add("x"); }\n}\n',
    },
    'Registry.java',
    4,
    15,
    'references',
    'Registry.java:3:35 Registry.java:4:15 Registry.java:4:39',
  },
  {
    'lua: importers reach the table the file returns, not a private one with a member of that name',
    {
      ['list.lua'] = 'local Node = {}\nNode.__index = Node\nfunction Node.new(v)\n  return setmetatable({ v = v }, Node)\nend\nlocal M = {}\nfunction M.new()\n  return { head = Node.new(1) }\nend\nreturn M\n',
      ['uselist.lua'] = "local list = require('list')\nprint(list.new())\n",
    },
    'uselist.lua',
    1,
    11,
    'references',
    'list.lua:6:11 uselist.lua:1:11',
  },
  {
    'rust: a function re-exported from the module of its name is not the module in the path of a `use`',
    {
      ['lib.rs'] = 'mod lexer;\nmod eval;\npub use lexer::lexer;\n',
      ['lexer.rs'] = 'pub fn lexer() {}\npub fn digit() {}\n',
      ['eval.rs'] = 'use crate::lexer::digit;\n',
    },
    'lib.rs',
    2,
    15,
    'references',
    'lexer.rs:0:7 lib.rs:2:15',
  },
  {
    'rust: the glob in `use path::{self, *}` brings in the variants',
    {
      ['lib.rs'] = 'mod token;\nmod lexer;\n',
      ['token.rs'] = 'pub enum Token { Num }\n',
      ['lexer.rs'] = 'use crate::token::Token::{self, *};\npub fn f() -> Token { Num }\n',
    },
    'token.rs',
    0,
    17,
    'references',
    'lexer.rs:1:22 token.rs:0:17',
  },
  {
    'typescript: a default export is followed through barrel files, whatever name it gets there',
    {
      ['Button.ts'] = 'export default function Button() {}\n',
      ['index.ts'] = "import Button from './Button';\nexport { Button };\nexport { default as Btn } from './Button';\n",
      ['a.ts'] = "import { Button, Btn } from '.';\nButton(Btn);\n",
    },
    'Button.ts',
    0,
    24,
    'references',
    'Button.ts:0:24 a.ts:0:17 a.ts:0:9 a.ts:1:0 a.ts:1:7 index.ts:0:7 index.ts:1:9 index.ts:2:20',
  },
  {
    'javascript: `export * as name` is the module, not its default export of that name',
    {
      ['date.js'] = 'const date = {};\nexport default date;\n',
      ['index.js'] = "export * as date from './date.js';\n",
    },
    'date.js',
    0,
    6,
    'references',
    'date.js:0:6 date.js:1:15',
  },
  {
    'cpp: a method called on an object is no function of a namespace',
    {
      ['a.hpp'] = 'namespace detail {\nint compare(int a);\n}\n',
      ['b.cpp'] = '#include "a.hpp"\nbool f(std::string l) { return l.compare(l) + detail::compare(1); }\n',
    },
    'a.hpp',
    1,
    4,
    'references',
    'a.hpp:1:4 b.cpp:1:54',
  },
  {
    'cpp: a header of a C++ project is C++, though Neovim takes it for C after a long comment',
    {
      ['box.h'] = ('// license\n'):rep(110) .. 'namespace lib {\nclass Box {};\n}\n',
      ['box.cpp'] = '#include "box.h"\nlib::Box b;\n',
    },
    'box.h',
    111,
    6,
    'references',
    'box.cpp:1:5 box.h:111:6',
  },
  {
    'rust: a function re-exported from the module of its name is kept apart from that module, whichever a file uses first',
    {
      ['src/lib.rs'] = 'pub mod parse;\npub use parse::parse;\nmod u;\n',
      ['src/parse.rs'] = 'pub fn parse() {}\npub fn it() {}\n',
      ['src/u.rs'] = 'fn t() { crate::parse(); crate::parse::it(); crate::parse(); }\n',
    },
    'src/lib.rs',
    1,
    15,
    'rename',
    'lib.rs:1:15 parse.rs:0:7 u.rs:0:16 u.rs:0:52',
  },
  {
    'rust: what `std` has is never the one of a module `std` of the project',
    {
      ['src/lib.rs'] = 'mod loom;\nmod u;\n',
      ['src/loom/mod.rs'] = 'mod std;\npub use self::std::atom::Atom;\n',
      ['src/loom/std/mod.rs'] = 'pub mod atom;\nuse std::atom::Atom;\nfn f(a: Atom) {}\n',
      ['src/loom/std/atom.rs'] = 'pub struct Atom(std::atom::Atom);\n',
      ['src/u.rs'] = 'use std::atom::Atom;\nfn g(a: Atom) {}\nfn h(a: crate::loom::Atom) {}\n',
    },
    'src/loom/std/atom.rs',
    0,
    11,
    'rename',
    'atom.rs:0:11 mod.rs:1:25 u.rs:2:21',
  },
  {
    'cpp: `std::x` is no x of another namespace, in a project that adds to `std`, too',
    {
      ['a.h'] = 'namespace lib {\ntemplate <bool B> using when = std::when<B>;\nlib::when<1> a;\nvoid f(std::when<1> b);\n}\n',
      ['b.cpp'] = '#include "a.h"\nnamespace std { template <> struct hash<int> {}; }\nstd::when<1> c;\nlib::when<1> d;\n',
      ['m.h'] = 'namespace lib {\nMACRO_BEGIN\ntemplate <typename To>\nconstexpr std::when<!std::ref<To>>\ncast(To to) { return to; }\n}\n',
    },
    'a.h',
    1,
    24,
    'references',
    'a.h:1:24 a.h:2:5 b.cpp:3:5',
  },
  {
    'cpp: a type parameter is not found in another file, also where the parser does not see what it belongs to',
    {
      ['a.h'] = 'template <typename T>\n#if A\nclass [[nodiscard]] Status;\n#else\nclass Status;\n#endif\n',
      ['b.cpp'] = '#include "a.h"\nvoid f(const T& a);\n',
    },
    'b.cpp',
    1,
    13,
    'definition',
    '',
  },
  {
    'typescript: members of an interface merged with a namespace are found on values',
    {
      ['a.ts'] = 'export namespace Uri { export function parse(s: string) {} }\nexport interface Uri { path(): string; }\n',
      ['b.ts'] = "import { Uri } from './a';\nfunction f(e: Uri) { e.path(); Uri.parse('a'); }\n",
    },
    'a.ts',
    1,
    23,
    'rename',
    'a.ts:1:23 b.ts:1:23',
  },
  {
    'javascript: a name that only a barrel file gives to a default export can be renamed',
    {
      ['B.js'] = 'function B() {}\nexport default memo(B);\n',
      ['i.js'] = "export { default as B } from './B';\n",
      ['a.js'] = "import { B } from './i';\n<B/>;\n",
    },
    'a.js',
    1,
    1,
    'rename',
    'a.js:0:9 a.js:1:1 i.js:0:20',
  },
  {
    'javascript: a default import exported again as the default leads to the component',
    {
      ['Button/Button.js'] = 'export default function Button() {}\n',
      ['Button/index.js'] = "import Button from './Button';\nexport default Button;\n",
      ['App.js'] = "import Button from './Button';\nconst a = <Button />;\n",
    },
    'App.js',
    1,
    11,
    'definition',
    'Button.js:0:24',
  },
  {
    'typescript: an alias goes where the config behind `references` says, not to a nearer file of that name',
    {
      ['tsconfig.json'] = '{ "files": [], "references": [{ "path": "./tsconfig.app.json" }] }',
      ['tsconfig.app.json'] = '{\n  // the app\n  "compilerOptions": { "paths": { "@/*": ["./src/*"], } },\n}\n',
      ['src/lib/x.ts'] = '// the one\nexport function hi() {}\n',
      ['scripts/lib/x.ts'] = 'export function hi() {}\n',
      ['scripts/main.ts'] = "import { hi } from '@/lib/x';\nhi();\n",
    },
    'scripts/main.ts',
    1,
    0,
    'definition',
    'x.ts:1:16',
  },
  {
    'typescript: an alias to a file that is not there is matched by its ending, as without a config',
    {
      ['tsconfig.json'] = '{ "compilerOptions": { "paths": { "@/*": ["./dist/*"] } } }',
      ['src/lib/x.ts'] = 'export function hi() {}\n',
      ['main.ts'] = "import { hi } from '@/lib/x';\nhi();\n",
    },
    'main.ts',
    1,
    0,
    'definition',
    'x.ts:0:16',
  },
  {
    'javascript: a default import of what has no name leads to the export, not to the start of the file',
    {
      ['M.js'] = 'const helper = 1;\nfunction M() {}\nexport default memo(M);\n',
      ['index.js'] = "import M from './M';\nexport default M;\n",
      ['a.js'] = "import M from '.';\nM;\n",
    },
    'a.js',
    1,
    0,
    'definition',
    'M.js:2:0',
  },
  {
    'typescript: a name given in an export clause leads on to what it stands for',
    {
      ['one.ts'] = 'export const q = 1;\n',
      ['two.ts'] = "import { q } from './one';\nconst d = 2;\nexport { q as qq, d as default };\n",
      ['a.ts'] = "import d, { qq } from './two';\nqq + d;\n",
    },
    'a.ts',
    1,
    0,
    'definition',
    'one.ts:0:13',
  },
  {
    'typescript: the uses of a name given in an export clause, and of what it stands for, are those of an alias too',
    {
      ['m.ts'] = 'const v = 1;\nexport { v as vv };\n',
      ['a.ts'] = "import { vv } from './m';\nvv;\n",
      ['b.ts'] = "import { vv as w } from './m';\nw;\n",
    },
    'b.ts',
    1,
    0,
    'references',
    'a.ts:0:9 a.ts:1:0 b.ts:0:15 b.ts:0:9 b.ts:1:0 m.ts:0:6 m.ts:1:14 m.ts:1:9',
  },
  {
    'javascript: a key called `default` inside of a module is not its default export',
    {
      ['vue.js'] = 'const size = 1;\nexport default {\n  props: { size: { default: 1 } },\n}\n',
      ['use.js'] = "import Comp from './vue';\nComp;\n",
    },
    'use.js',
    1,
    0,
    'definition',
    'vue.js:1:0',
  },
  {
    'javascript: a key called `default` inside of a CommonJS module is not what it exports',
    {
      ['m.js'] = "\nmodule.exports = function make() { return input({ default: '' }) }\n",
      ['re.js'] = "export { default as make } from './m';\n",
      ['use.js'] = "import { make } from './re';\nmake();\n",
    },
    'use.js',
    1,
    0,
    'references',
    're.js:0:20 use.js:0:9 use.js:1:0',
  },
  {
    'javascript: `exports.default` is the default export, a key in what it gets is not',
    {
      ['m.js'] = '\nexports.default = make({ default: 1 });\n',
      ['re.js'] = "const { default: made } = require('./m');\nmade;\n",
      ['use.js'] = "import made from './m';\nmade;\n",
    },
    'use.js',
    1,
    0,
    'references',
    'm.js:1:8 re.js:0:8 re.js:1:0 use.js:0:7 use.js:1:0',
  },
  {
    'javascript: `exports.f = f` exports the function `f` like `export { f }`',
    {
      ['m.js'] = 'function f() { f(); exports.f(); }\nclass C {}\nexports.f = f;\nmodule.exports.K = C;\nmodule.exports.K;\n',
      ['re.js'] = "const { f } = require('./m');\nexports.f = f;\n",
      ['use.js'] = "const m = require('./m');\nconst { f } = require('./re');\nm.f();\nf();\n",
    },
    'use.js',
    3,
    0,
    'definition',
    'm.js:0:9',
  },
  {
    'javascript: a function exported with `exports.f = f` has its uses in every file',
    {
      ['m.js'] = 'function f() { f(); exports.f(); }\nclass C {}\nexports.f = f;\nmodule.exports.K = C;\nmodule.exports.K;\n',
      ['re.js'] = "const { f } = require('./m');\nexports.f = f;\n",
      ['use.js'] = "const m = require('./m');\nconst { f } = require('./re');\nm.f();\nf();\n",
    },
    'm.js',
    0,
    9,
    'rename',
    'm.js:0:15 m.js:0:28 m.js:0:9 m.js:2:12 m.js:2:8 re.js:0:8 re.js:1:12 re.js:1:8 use.js:1:8 use.js:2:2 use.js:3:0',
  },
  {
    'javascript: a class exported under another name with `exports.K = C` is found behind that',
    {
      ['m.js'] = 'function f() { f(); exports.f(); }\nclass C {}\nexports.f = f;\nmodule.exports.K = C;\nmodule.exports.K;\n',
      ['use.js'] = "const { K } = require('./m');\nnew K();\n",
    },
    'use.js',
    1,
    4,
    'definition',
    'm.js:1:6',
  },
  {
    'javascript: a class exported under another name with `exports.K = C` has the uses of both',
    {
      ['m.js'] = 'function f() { f(); exports.f(); }\nclass C {}\nexports.f = f;\nmodule.exports.K = C;\nmodule.exports.K;\n',
      ['use.js'] = "const { K } = require('./m');\nnew K();\n",
    },
    'm.js',
    1,
    6,
    'references',
    'm.js:1:6 m.js:3:15 m.js:3:19 m.js:4:15 use.js:0:8 use.js:1:4',
  },
  {
    'typescript: a constant exported under another name has the uses of both',
    {
      ['m.ts'] = 'const v = 1;\nexport { v as vv };\n',
      ['a.ts'] = "import { vv } from './m';\nvv;\n",
    },
    'm.ts',
    0,
    6,
    'references',
    'a.ts:0:9 a.ts:1:0 m.ts:0:6 m.ts:1:14 m.ts:1:9',
  },
  {
    'javascript: a value in `module.exports = { K: C }` is what the key stands for',
    {
      ['m.js'] = 'class C {}\nconst f = 1;\nmodule.exports = {\n  K: C, f: f };\n',
      ['use.js'] = "const m = require('./m');\nnew m.K(m.f);\n",
    },
    'use.js',
    1,
    6,
    'definition',
    'm.js:0:6',
  },
  {
    'javascript: `exports.f` that gets something else as well is not the function `f`',
    {
      ['m.js'] = 'function f() {}\nexports.f = f;\nexports.f = wrap(f);\n',
      ['use.js'] = "const { f } = require('./m');\nf();\n",
    },
    'm.js',
    0,
    9,
    'rename',
    'm.js:0:9 m.js:1:12 m.js:2:17',
  },
  {
    'javascript: a key taken from a module by its name is a use of what that exports',
    {
      ['m.js'] = 'function f() {}\nexports.f = f;\n',
      ['use.js'] = "const m = require('./m');\nconst { f: q } = m;\nfunction g(m) { const { f: r } = m; }\n",
    },
    'm.js',
    0,
    9,
    'rename',
    'm.js:0:9 m.js:1:12 m.js:1:8 use.js:1:8',
  },
  {
    'javascript: `exports` that a function binds itself is not that of the file',
    {
      ['m.js'] = 'function add() {}\nexports.add = add;\nfunction g(exports) { exports.add(); }\nfunction h(i) { const { exports } = i; return () => exports.add(); }\nfunction k() { module.exports.add(); }\n',
      ['use.js'] = "const m = require('./m');\nm.add();\n",
    },
    'use.js',
    1,
    2,
    'rename',
    'm.js:0:9 m.js:1:14 m.js:1:8 m.js:4:30 use.js:1:2',
  },
  {
    'javascript: a function whose own name is exported for another one is not that',
    {
      ['m.js'] = 'function get() {}\nfunction getAsync() {}\nexports.get = getAsync;\nexports.getSync = get;\n',
      ['use.js'] = "const { get } = require('./m');\nget();\n",
    },
    'm.js',
    0,
    9,
    'rename',
    'm.js:0:9 m.js:3:18',
  },
  {
    'javascript: a comment after `exports.b = a` does not say what `b` is',
    {
      ['m.js'] = 'function a() {}\nfunction d() {}\nexports.b = a // c = d\n',
      ['use.js'] = "const { b } = require('./m');\nb();\n",
    },
    'use.js',
    1,
    0,
    'definition',
    'm.js:0:9',
  },
  {
    'typescript: a module that is a key of what another one exports has its uses through that',
    {
      ['users.ts'] = 'export const list = () => {};\n',
      ['api.ts'] = "import * as users from './users';\nimport * as posts from './posts';\nexport const api = { users };\nexport const f = (posts) => ({ posts });\n",
      ['posts.ts'] = 'export const list = () => {};\n',
      ['use.ts'] = "import { api, f } from './api';\napi.users.list();\nf.posts.list();\n",
    },
    'users.ts',
    0,
    13,
    'rename',
    'use.ts:1:10 users.ts:0:13',
  },
  {
    'typescript: a module that a file only hands to a call is not a key of what the file exports',
    {
      ['tags.ts'] = 'export const list = () => {};\n',
      ['api.ts'] = "import * as tags from './tags';\nexport const other = make();\nregister({ tags });\n",
      ['use.ts'] = "import { other } from './api';\nother.tags.list();\n",
    },
    'tags.ts',
    0,
    13,
    'rename',
    'tags.ts:0:13',
  },
  {
    'javascript: a getter that only returns another module leads on to what that exports',
    {
      ['A.js'] = 'class A {}\nmodule.exports = A;\n',
      ['index.js'] = "module.exports = merge(fn, {\n  get A() {\n    return require('./A');\n  }, get B() { return require('./B'); }, get C() { return require('./C'); }\n});\n",
      ['B.js'] = 'class B {}\nmodule.exports = B;\n',
      ['C.js'] = 'class C {}\nmodule.exports = C;\n',
      ['use.js'] = "const all = require('.');\nnew all.B();\n",
    },
    'use.js',
    1,
    8,
    'definition',
    'B.js:0:6',
  },
  {
    'typescript: a variable exported again under another name is not the field of its name',
    {
      ['log.ts'] = "export interface Opts { level: string }\nexport let level = 'info';\n",
      ['index.ts'] = "export { level as logLevel } from './log';\n",
    },
    'index.ts',
    0,
    18,
    'definition',
    'log.ts:1:11',
  },
  {
    'typescript: a function with overloads leads to its body under another name too',
    {
      ['fmt.ts'] = 'export function ov(a: string): string;\nexport function ov(a: any): any { return a }\nexport { ov as again };\n',
    },
    'fmt.ts',
    2,
    15,
    'implementation',
    'fmt.ts:1:16',
  },
  {
    'typescript: overloads without a body are all found under another name',
    {
      ['fmt.d.ts'] = 'export function ov(a: string): string;\nexport function ov(a: number): number;\nexport { ov as again };\n',
      ['use.ts'] = "import { again } from './fmt';\nagain(1);\n",
    },
    'use.ts',
    1,
    0,
    'definition',
    'fmt.d.ts:0:16 fmt.d.ts:1:16',
  },
  {
    'python: an import under another name is not the attribute of its name',
    {
      ['m.py'] = 'class Opts:\n    level = 1\nlevel = 2\n',
      ['u.py'] = 'from m import level as other\nother\n',
    },
    'u.py',
    1,
    0,
    'definition',
    'm.py:2:0',
  },
  {
    'typescript: a name a module does not have is not its default export',
    {
      ['m.ts'] = "const a = 1;\nexport default a;\nexport { gone } from './gen';\n",
      ['a.ts'] = "import { gone } from './m';\ngone;\n",
    },
    'a.ts',
    1,
    0,
    'definition',
    'm.ts:0:0',
  },
  {
    'typescript: a default export is found behind an alias that does not spell the file name',
    {
      ['tsconfig.json'] = '{ "compilerOptions": { "paths": { "@button": ["./src/Button"] } } }',
      ['src/Button.tsx'] = 'export default function Button() {}\n',
      ['m.ts'] = "import Btn from '@button';\nBtn();\n",
      ['src/other.ts'] = 'export default function other() {}\n',
      ['src/all.ts'] = "import Button from './Button';\nimport other from './other';\nexport { Button };\nexport default other;\n",
      ['n.ts'] = "import All from './src/all';\nAll();\n",
    },
    'src/Button.tsx',
    0,
    25,
    'references',
    'Button.tsx:0:24 all.ts:0:7 all.ts:2:9 m.ts:0:7 m.ts:1:0',
  },
  {
    'typescript: a relative import leads to a declaration file when there is no other',
    {
      ['types.d.ts'] = 'export interface Opt { a: number }\n',
      ['both.ts'] = 'export class Opt {}\n',
      ['both.d.ts'] = 'export class Opt {}\n',
      ['m.ts'] = "import { Opt } from './types.js';\nlet o: Opt;\n",
      ['n.ts'] = "import { Opt } from './both';\n",
    },
    'types.d.ts',
    0,
    17,
    'references',
    'm.ts:0:9 m.ts:1:7 types.d.ts:0:17',
  },
  {
    'typescript: a package of the project is found by its name, with a folder of it as well',
    {
      ['packages/ui/package.json'] = '{ "name": "@acme/ui", "types": "dist/index.d.ts", "main": "lib/main.js" }',
      ['packages/ui/lib/main.ts'] = 'export function Button() {}\n',
      ['packages/ui/icons/index.ts'] = "export * from 'plain';\n",
      ['packages/plain/package.json'] = '{ "name": "plain" }',
      ['packages/plain/src/index.js'] = 'export function Icon() {}\n',
      ['packages/app/a.ts'] = "import { Button } from '@acme/ui';\nimport { Icon } from '@acme/ui/icons';\nButton(Icon);\n",
      -- two of that name: one may be a copy for a test
      ['packages/twin/package.json'] = '{ "name": "twin" }',
      ['packages/twin/index.ts'] = "export * from '@acme/ui';\n",
      ['test/twin/package.json'] = '{ "name": "twin" }',
      ['packages/app/b.ts'] = "import { Button } from 'twin';\n",
    },
    'packages/app/a.ts',
    2,
    0,
    'references',
    'a.ts:0:9 a.ts:2:0 main.ts:0:16',
  },
  {
    'typescript: `exports` in the package.json of a package of the project tells where a file of it is',
    {
      ['packages/math/package.json'] = '{ "name": "@acme/math", "exports": { ".": "./src/main.ts", "./*": { "types": "./dist/*.d.ts", "source": "./src/*.js" }, "./old/*": null, "./shapes": "./dist/shapes.js" } }',
      ['packages/math/src/shapes.ts'] = "export * from './types';\n",
      ['packages/math/src/main.ts'] = "export * from './types';\n",
      ['packages/math/src/types.ts'] = 'export type Point = number;\n',
      ['packages/app/a.ts'] = "import type { Point } from '@acme/math/types';\nlet p: Point;\n",
      ['packages/app/b.ts'] = "import type { Point } from '@acme/math';\n",
      ['packages/app/c.ts'] = "import type { Point } from '@acme/math/old/types';\n",
      ['packages/app/d.ts'] = "import type { Point } from '@acme/math/shapes';\n", -- (what is built is not there)
    },
    'packages/math/src/types.ts',
    0,
    12,
    'rename',
    'a.ts:0:14 a.ts:1:7 b.ts:0:14 d.ts:0:14 types.ts:0:12',
  },
  {
    "typescript: `Type['key']` and the keys of `Pick` and `Omit` are uses of the property of that type",
    {
      ['a.ts'] = 'export interface Base { zoom: number }\nexport interface S extends Base { on: 1 }\nexport interface Other { zoom: 1 }\n',
      ['b.ts'] = "import * as ns from './a';\nimport type { S, Other } from './a';\nlet a: S['zoom'], b: Other['zoom'], c: S['on' | 'zoom'], d: 'zoom', e: ns.S['zoom'];\ntype P = Omit<S, 'on' | 'zoom'> | Pick<Other, 'zoom'> | Extract<S, 'zoom'> | S[]['zoom'];\n",
    },
    'a.ts',
    0,
    24,
    'rename',
    'a.ts:0:24 b.ts:2:10 b.ts:2:49 b.ts:3:25',
  },
  {
    'javascript: the `exports` of `module.exports` is no field of the project',
    {
      ['a.js'] = 'class A {}\nmodule.exports = A;\nmodule.exports.b = 1;\n',
      ['b.js'] = 'class M { constructor() { this.exports = {}; this.module = 1; } }\n',
    },
    'a.js',
    1,
    8,
    'definition',
    '',
  },
  {
    'typescript: a method that arrays and strings have, on something of unknown type, is not that of the project',
    {
      ['a.ts'] = 'export class Queue { length = 0; pop() { return this.pop(); } take() {} }\nexport class K extends Queue { m() { super.pop(); } }\n',
      ['b.ts'] = 'function f(xs) { xs.pop(); xs.length; }\n',
    },
    'a.ts',
    0,
    33,
    'rename',
    'a.ts:0:33 a.ts:0:53 a.ts:1:43',
  },
  {
    'typescript: a method that arrays and strings have is that of the project where the type of the object is written',
    {
      ['a.ts'] = 'export interface S { size: number }\nexport class Text { split() {} }\nexport function make(): Text { return new Text(); }\n',
      ['b.ts'] = "import { Text, make } from './a';\nfunction f(a: Text, b, c?: Text) { a.split(); b.split(); c?.split(); make().split(); const d = new Text(); d.split(); 'x'.split(); }\n",
      ['c.ts'] = "import { make } from './a';\nfunction f(x: string) { const t = make(); t.split(); x.split(); }\n",
    },
    'b.ts',
    1,
    37,
    'rename',
    'a.ts:1:20 b.ts:1:109 b.ts:1:37 b.ts:1:60 b.ts:1:76 c.ts:1:44',
  },
  {
    'javascript: variables that are set to each other in another file have no type',
    {
      ['a.js'] = 'export class Text { split() {} }\nexport let a = b;\nexport let b = a;\n',
      ['c.js'] = "import { a } from './a';\na.split();\n",
    },
    'a.js',
    0,
    20,
    'rename',
    'a.js:0:20',
  },
  {
    'typescript: a prop called `size` that a component takes apart is no size of a map',
    {
      ['a.tsx'] = 'interface Props { size: number }\nexport const A = ({ size }: Props) => size;\nexport const n = (m) => m.size;\n',
    },
    'a.tsx',
    0,
    18,
    'rename',
    'a.tsx:0:18 a.tsx:1:20',
  },
  {
    'javascript: an import that names nothing brings no name of the module into the file',
    {
      ['a.js'] = "exports.go = 'a';\n",
      ['s.js'] = 'function run() {}\n',
      ['b.js'] = "use(require('./a'));\nimport './a';\nexport * from './a';\ngo();\n",
      ['c.js'] = "require('./a').go;\nimport { go } from './b';\nimport './s';\nrun();\n",
    },
    'a.js',
    0,
    8,
    'rename',
    'a.js:0:8 c.js:0:15 c.js:1:9',
  },
  {
    'javascript: a parameter has its name in the comment above the function as well',
    {
      ['a.js'] = '/**\n * @param {string} on on or off\n */\nfunction f(on) {}\nclass A {\n\t/** @param {{ on: string }} [on=1] on\n\t * @param {number} on.on\n\t */\n\tstatic async run(on, { a, on: b }) { return on; }\n}\n',
    },
    'a.js',
    8,
    18,
    'rename',
    'a.js:5:30 a.js:6:20 a.js:8:18 a.js:8:45',
  },
  {
    'typescript: the comment of a function does not tell of the parameters of another one that starts in its line',
    {
      ['a.ts'] = '/** @param on\n * @param {string} on */\nexport const f = (on: string) => (on) => on;\n',
    },
    'a.ts',
    2,
    34,
    'rename',
    'a.ts:2:34 a.ts:2:41',
  },
  {
    'typescript: an arrow function that a variable is set to has the comment above that',
    {
      ['a.ts'] = '// on\n/**\n * @param on on {@link on}\n * @param {(on: string) => {\n *   a: 1 }} b\n */\nexport const f = async (\n  on: string,\n  b\n) => on;\n',
    },
    'a.ts',
    7,
    2,
    'rename',
    'a.ts:2:10 a.ts:7:2 a.ts:9:5',
  },
  {
    'typescript: a key of a literal with a type is no other definition of the property',
    {
      ['cfg.ts'] = "export interface Config { port: number; db: { url: string } }\nconst d: Config = { port: 2, db: { url: '' } };\n",
      ['a.ts'] = "import { Config } from './cfg';\nexport const a: Config = { port: 1, db: { url: '' } };\na.port;\nconst port = 3;\nconst b: Config = { port };\n",
    },
    'a.ts',
    2,
    2,
    'definition',
    'cfg.ts:0:26',
  },
  {
    'typescript: a malformed config counts as none',
    {
      ['tsconfig.json'] = '{ "compilerOptions": { "paths": 5 } }',
      ['src/lib/x.ts'] = 'export function hi() {}\n',
      ['main.ts'] = "import { hi } from '@/lib/x';\nhi();\n",
    },
    'main.ts',
    1,
    0,
    'definition',
    'x.ts:0:16',
  },
  {
    'python: a method is implemented in subclasses of its own `Base`, by methods only',
    {
      ['a.py'] = 'class Base:\n    def m(self): pass\n',
      ['b.py'] = 'class Base:\n    def m(self): pass\n',
      ['sub.py'] = 'from a import Base as B\nclass Sub(B):\n    def m(self): pass\n',
      ['leaf.py'] = 'import sub\nclass Leaf(sub.Sub):\n    def m(self): pass\nclass Field(sub.Sub):\n    def go(self):\n        self.m = 1\n',
      ['other.py'] = 'from b import Base\nclass Other(Base):\n    def m(self): pass\n',
    },
    'a.py',
    1,
    8,
    'implementation',
    'leaf.py:2:8 sub.py:2:8',
  },
  {
    'typescript: an interface is implemented by all its subtypes, exported or not',
    {
      ['shape.ts'] = 'export interface Shape { area(): number }\nclass Sq implements Shape { area() { return 1; } }\n',
      ['round.ts'] = "import { Shape } from './shape';\nabstract class Round implements Shape { abstract area(): number }\nclass Circle extends Round { area() { return 3; } }\nclass Sq {}\n",
    },
    'shape.ts',
    0,
    18,
    'implementation',
    'round.ts:1:15 round.ts:2:6 shape.ts:1:6',
  },
  {
    'cpp: a base class is the one an included file has, not its forward declaration',
    {
      ['base.hpp'] = 'struct Base { virtual void m(); };\n',
      ['d.hpp'] = '#include "base.hpp"\nstruct Base;\nstruct D : public Base { void m() override; };\n',
      ['d.cpp'] = '#include "d.hpp"\nvoid D::m() {}\n',
    },
    'base.hpp',
    0,
    27,
    'implementation',
    'd.cpp:1:8',
  },
  {
    'rust: a trait method is implemented where the trait is, not by other methods of the type',
    {
      ['src/lib.rs'] = 'mod shape;\nmod sq;\n',
      ['src/shape.rs'] = 'pub trait Shape { fn m(&self); }\npub trait Other { fn m(&self); }\n',
      ['src/sq.rs'] = 'pub struct Sq;\nimpl crate::shape::Shape for Sq { fn m(&self) {} }\nimpl crate::shape::Other for Sq { fn m(&self) {} }\nimpl Sq { fn m(&self) {} }\n',
    },
    'src/shape.rs',
    0,
    21,
    'implementation',
    'sq.rs:1:37',
  },
  {
    'rust: a trait is implemented by its impl blocks, wherever the types are',
    {
      ['src/lib.rs'] = 'mod shape;\nmod sq;\nmod ext;\n',
      ['src/shape.rs'] = 'pub trait Shape {}\nimpl<T: Copy> Shape for T {}\n',
      ['src/sq.rs'] = 'pub struct Sq;\n',
      ['src/ext.rs'] = 'use crate::shape::Shape;\nuse crate::sq::Sq;\nimpl Shape for Sq {}\nimpl Shape for String {}\n',
    },
    'src/shape.rs',
    0,
    10,
    'implementation',
    'ext.rs:2:0 ext.rs:3:0 shape.rs:1:0',
  },
  {
    'rust: a type of a trait is implemented by those in its impl blocks, not in others',
    {
      ['src/lib.rs'] = 'trait T { type Out; const N: i32; }\ntrait O { type Out; }\nstruct A;\nimpl T for A { type Out = A; const N: i32 = 1; }\nimpl O for A { type Out = A; }\n',
    },
    'src/lib.rs',
    0,
    15,
    'implementation',
    'lib.rs:3:20',
  },
  {
    'java: a base class written with its package is that one, whatever class has the name here',
    {
      ['a/View.java'] = 'package a;\npublic class View { public void on() {} }\n',
      ['b/View.java'] = 'package b;\npublic class View extends a.View { public void on() {} }\n',
      ['c/V.java'] = 'package c;\npublic class V extends b.View { public void on() {} }\nclass W extends lib.View { public void on() {} }\n',
      ['lib/Use.java'] = 'package lib;\nimport a.View;\nclass Use { View v; }\n',
    },
    'a/View.java',
    1,
    32,
    'implementation',
    'V.java:1:44 View.java:1:47',
  },
  {
    'cpp: a class of its own is not the one of that name in a file it does not include',
    {
      ['b.hpp'] = 'class Base { virtual void m(); };\nclass P : public Base {};\n',
      ['d.cpp'] = 'class Base { virtual void m(); };\nclass Z : Base {};\n',
      ['e.cpp'] = '#include "b.hpp"\nclass Q : Base {};\n',
    },
    'e.cpp',
    1,
    10,
    'implementation',
    'b.hpp:1:6 e.cpp:1:6',
  },
  {
    'c: a name the file defines itself is that one, in all its variants, whatever unrelated files define',
    {
      ['a.c'] = '#if X\nstruct node { int v; };\n#else\nstruct node { char v; };\n#endif\nstruct node n;\n',
      ['b.c'] = 'struct node { int v; };\n',
    },
    'a.c',
    1,
    7,
    'definition',
    'a.c:1:7 a.c:3:7',
  },
  {
    'c: a typedef in a header stands for the struct of the file it is used in, not for one of an unrelated file',
    {
      ['n.h'] = 'typedef struct Node Node;\n',
      ['n.c'] = '#include "n.h"\nstruct Node { int v; };\nint f(Node *n);\n',
      ['x.c'] = 'struct Node { int z; };\n',
    },
    'n.c',
    2,
    6,
    'implementation',
    'n.c:1:7',
  },
  {
    'c: of the headers that define a name it is the one the file includes, however far',
    {
      ['a/cfg.h'] = '#include "port.h"\n',
      ['a/port.h'] = 'struct cfg { int port; };\nint open_it(void);\n',
      ['b/cfg.h'] = 'struct cfg { int other; };\nint open_it(void);\n',
      ['a/a.c'] = '#include "cfg.h"\nint f(struct cfg *c) { return open_it(); }\n',
    },
    'a/a.c',
    1,
    14,
    'definition',
    'port.h:0:7',
  },
  {
    'c: of the prototypes of a function it is the one the file includes',
    {
      ['a.h'] = 'int open_it(void);\n',
      ['b.h'] = 'int open_it(void);\n',
      ['a.c'] = '#include "a.h"\nint f() { return open_it(); }\n',
    },
    'a.c',
    1,
    17,
    'declaration',
    'a.h:0:4',
  },
  {
    'c: a field is found behind a variable that nothing the parser reads declares',
    { ['a.c'] = 'struct buf { int lines; };\nint f(void) { return curbuf->lines; }\n' },
    'a.c',
    1,
    29,
    'definition',
    'a.c:0:17',
  },
  {
    'c: a macro or type of a source file is not that of another one, unless it includes that',
    {
      ['a.c'] = '#include "a.h"\n#define CHECK 1\nint a = CHECK;\n',
      ['a.h'] = '#ifndef CHECK\n#define CHECK 2\n#endif\n',
      ['b.c'] = '#define CHECK 3\nint b = CHECK;\n',
      ['c.c'] = 'int c = CHECK;\n',
    },
    'b.c',
    0,
    8,
    'rename',
    'b.c:0:8 b.c:1:8',
  },
  {
    'c: a macro of a header is not that of a source file that does not include it',
    {
      ['a.c'] = '#include "a.h"\n#define CHECK 1\nint a = CHECK;\n',
      ['a.h'] = '#ifndef CHECK\n#define CHECK 2\n#endif\n',
      ['b.c'] = '#define CHECK 3\nint b = CHECK;\n',
    },
    'a.h',
    1,
    8,
    'rename',
    'a.c:1:8 a.c:2:8 a.h:0:8 a.h:1:8',
  },
  {
    'c: a type of a source file that others include is theirs as well',
    {
      ['a.c'] = '#include "b.c"\nitem x;\n',
      ['b.c'] = 'typedef int item;\n',
    },
    'b.c',
    0,
    12,
    'rename',
    'a.c:1:0 b.c:0:12',
  },
  {
    'cpp: a type of a module is that of the files that import it',
    {
      ['w.cppm'] = 'export module w;\nexport class Widget {};\n',
      ['m.cpp'] = 'import w;\nWidget x;\n',
    },
    'w.cppm',
    1,
    13,
    'rename',
    'm.cpp:1:0 w.cppm:1:13',
  },
  {
    'c: a struct of a source file is meant where another one points to it without a declaration',
    {
      ['a.c'] = 'struct ctx { int n; };\n',
      ['b.c'] = 'extern struct ctx *get(void);\n',
      ['c.c'] = 'struct ctx { int own; };\n',
    },
    'b.c',
    0,
    14,
    'definition',
    'a.c:0:7 c.c:0:7',
  },
  {
    'cpp: the call of a macro in front of a block is no function',
    {
      ['t.hpp'] = '#define TEST(a, b) void a##b()\n',
      ['a.cpp'] = '#include "t.hpp"\nTEST(Suite, One) {}\n',
      ['b.cpp'] = '#include "t.hpp"\n#if A\nTEST(Suite, One) {\n#else\nTEST(Suite, Two) {\n#endif\n}\n',
    },
    'a.cpp',
    1,
    0,
    'definition',
    't.hpp:0:8',
  },
  {
    'cpp: a pointer or parameter behind a macro for nullability is called what stands last',
    { ['a.cpp'] = 'int f(const char* absl_nullable p, int* _Nonnull q) { return *p + *q; }\n' },
    'a.cpp',
    0,
    62,
    'definition',
    'a.cpp:0:32',
  },
  {
    'c: a macro counts behind a declaration the parser cannot read',
    {
      ['a.h'] = '#define INIT(...) __VA_ARGS__\n#include "'
        .. ('x'):rep(300)
        .. '.h"\n\nEXTERN Map(int, int) ids INIT( = MAP);\nEXTERN Set(int) set INIT( = SET);\n',
    },
    'a.h',
    0,
    8,
    'references',
    'a.h:0:8 a.h:3:25 a.h:4:20',
  },
  {
    'cpp: a member in front of a macro with arguments is called what stands first',
    {
      ['a.cpp'] = 'class A {\n  void f() { ++n_; ++s_; }\n  int m;\n  int n_ GUARDED_BY(m) = 0;\n  T* s_ GUARDED_BY(m);\n};\n',
    },
    'a.cpp',
    1,
    21,
    'definition',
    'a.cpp:4:5',
  },
  {
    'cpp: a pointer to a function behind a macro is a variable',
    {
      ['a.hpp'] = 'API int (*Reply)(Ctx *ctx) ATTR;\nAPI void (*Free)(void *ptr);\nint r = Reply(0);\n',
    },
    'a.hpp',
    2,
    8,
    'definition',
    'a.hpp:0:10',
  },
  {
    'c: the type that a pointer to a function returns behind a macro is no function',
    {
      ['a.c'] = 'typedef long ms_t;\nAPI ms_t (*Get)(int *key) ATTR;\nAPI ms_t (*Now)(void);\nstatic ms_t last;\n',
    },
    'a.c',
    3,
    7,
    'definition',
    'a.c:0:13',
  },
  {
    'cpp: a class behind a macro on a line of its own has its members, all in their place',
    {
      ['a.cpp'] = 'namespace a {\nBEGIN\n\n// a class\nclass Foo {\n public:\n  void go() { return; }\n int k;\n int n_ GUARDED_BY(k);\n void to() { n_++; }\n};\nEND\n}\n',
    },
    'a.cpp',
    9,
    13,
    'definition',
    'a.cpp:8:5',
  },
  {
    'c: the body of a function stays, although the file includes a macro of the name next to its prototype',
    {
      ['a.h'] = '#ifdef DEBUG\n#define check(x) report(x)\n#else\nint check(int x);\n#endif\n',
      ['a.c'] = '#include "a.h"\nint check(int x) { return x; }\n',
      ['b.c'] = '#include "a.h"\nint f() { return check(1); }\n',
    },
    'b.c',
    1,
    17,
    'definition',
    'a.c:1:4 a.h:1:8',
  },
  {
    'cpp: a struct the file only declares is not hidden by something else of the name in a header',
    {
      ['kind.hpp'] = 'enum kind { url };\n',
      ['url.hpp'] = 'struct url { int port; };\n',
      ['parser.hpp'] = '#include "kind.hpp"\nstruct url;\nint parse(const url *base);\n',
    },
    'parser.hpp',
    2,
    16,
    'definition',
    'kind.hpp:0:12 url.hpp:0:7',
  },
  {
    'cpp: a function the file defines itself is that one, not that of a file it has nothing to do with',
    {
      ['a.hpp'] = 'void run();\n',
      ['a.cpp'] = '#include "a.hpp"\nvoid run() {}\nvoid go() { run(); }\n',
      ['b.cpp'] = 'void run() {}\n',
    },
    'a.cpp',
    2,
    12,
    'definition',
    'a.cpp:1:5',
  },
  {
    'cpp: the prototype of a constructor may be defined elsewhere, although the file defines another one',
    {
      ['a.hpp'] = 'struct A { A(int); A(char *) {} };\n',
      ['a.cpp'] = '#include "a.hpp"\nA::A(int i) {}\n',
    },
    'a.hpp',
    0,
    11,
    'implementation',
    'a.cpp:1:3 a.hpp:0:19',
  },
  {
    'cpp: a function the file defines itself may be one of several overloads',
    {
      ['a.hpp'] = 'void run(int);\nvoid run(char *);\n',
      ['a.cpp'] = '#include "a.hpp"\nvoid run(int i) {}\nvoid go() { run(""); }\n',
      ['b.cpp'] = '#include "a.hpp"\nvoid run(char *s) {}\n',
    },
    'a.cpp',
    2,
    12,
    'definition',
    'a.cpp:1:5 b.cpp:1:5',
  },
  {
    'typescript: a class is renamed in files its barrel file exports again as well',
    BARREL,
    'use.ts',
    0,
    9,
    'rename',
    'a.ts:0:13 d.ts:0:9 d.ts:1:23 e.ts:0:9 e.ts:1:23 use.ts:0:9 use.ts:1:16',
  },
  {
    'typescript: subclasses are found through a barrel file that exports them again',
    BARREL,
    'src/a.ts',
    0,
    13,
    'implementation',
    'd.ts:1:13 e.ts:1:13 use.ts:1:6',
  },
  {
    'typescript: a library name through a barrel file that exports its importer again is no class of the project',
    {
      ['src/index.ts'] = "export * from 'extlib';\nexport * from './Fancy';\n",
      ['src/Fancy.ts'] = "import { Base } from '.';\nexport class Fancy extends Base {}\n",
      ['legacy/Base.ts'] = 'export class Base {}\nclass Old extends Base {}\n',
    },
    'src/Fancy.ts',
    1,
    27,
    'definition',
    'index.ts:0:0',
  },
}

local root

--- Write a new project with these files (path = text) into `root` and set the plugin up for it.
local function project(files)
  root = vim.fn.tempname()
  vim.fn.mkdir(root .. '/.git', 'p')
  root = vim.uv.fs_realpath(root)
  for path, text in pairs(files) do
    vim.fn.mkdir(vim.fs.dirname(root .. '/' .. path), 'p')
    vim.fn.writefile(vim.split(text, '\n'), root .. '/' .. path, 'b')
  end
  require('nvim-treesitter-locals').setup({ cross_file = true })
end

--- Open a file of the project and return its buffer.
local function open(name)
  vim.cmd.edit(root .. '/' .. name)
  vim.bo.filetype = vim.filetype.match({ buf = 0 })
  return vim.api.nvim_get_current_buf()
end

--- Attach a language server with these capabilities to the current buffer. It answers every other request with nothing.
---@param name string a client of the same name would be reused
---@param capabilities? table nil: it never finishes to start
---@param on_request? fun(method: string) told of each request
---@return integer? client id
local function fake_server(name, capabilities, on_request)
  return vim.lsp.start({
    name = name,
    root_dir = root,
    cmd = function()
      return {
        request = function(method, _, cb)
          if on_request then
            on_request(method)
          end
          if capabilities or method ~= 'initialize' then
            cb(nil, method == 'initialize' and { capabilities = capabilities } or nil)
          end
          return true, 1
        end,
        notify = function() end,
        is_closing = function() end,
        terminate = function() end,
      }
    end,
  })
end

--- Call an async `symbols` function and return what it passes to its callback.
local function await(fn, ...)
  local res
  local args = { ... }
  args[#args + 1] = function(...)
    res = { ... }
  end
  fn(unpack(args))
  assert(
    vim.wait(5000, function()
      return res ~= nil
    end),
    'timed out'
  )
  return unpack(res)
end

local function fmt(locs)
  local out = {}
  for _, l in ipairs(locs) do
    out[#out + 1] = vim.fs.basename(l.file) .. ':' .. l.row .. ':' .. l.col
  end
  table.sort(out)
  return table.concat(out, ' ')
end

describe('workspace', function()
  before_each(function()
    project(FILES)
    require('nvim-treesitter-locals').setup({ cross_file = true, lsp = true })
  end)

  after_each(function()
    vim.cmd('silent! %bwipeout!')
    vim.fn.delete(root, 'rf')
  end)

  it('indexes the project ahead of time only without a language server', function()
    local index = require('nvim-treesitter-locals.index')
    local update, roots = index.update, {}
    index.update = function(r, ...)
      roots[#roots + 1] = r
      return update(r, ...)
    end
    open('b.lua')
    fake_server('real', { definitionProvider = true })
    open('c.lua')
    fake_server('starting')
    vim.wait(1500, function()
      return #roots > 0
    end)
    local with_server = #roots
    open('a.lua')
    vim.wait(1500, function()
      return #roots > 0
    end)
    index.update = update
    assert.equals(0, with_server)
    assert.equals(root, roots[1])
  end)

  it('lets go of a buffer when no locals query fits its parser', function()
    local locals = require('nvim-treesitter-locals.locals')
    local supported = locals.supported
    locals.supported = function()
      return false
    end
    local b = open('b.lua')
    vim.wait(1000, function()
      return #vim.lsp.get_clients({ bufnr = b }) == 0
    end)
    locals.supported = supported
    local left = { #vim.lsp.get_clients({ bufnr = b }), vim.bo.tagfunc, vim.fn.maparg('K', 'n') }
    assert.same({ 0, '', '' }, left)
  end)

  it('attaches to the first file after startup when that file is what loads the plugin', function()
    local init, out = root .. '/init.lua', root .. '/out'
    vim.fn.writefile({
      ('vim.opt.runtimepath:append(%q)'):format(vim.fn.getcwd()),
      "vim.api.nvim_create_autocmd('BufReadPost', { once = true, callback = function()",
      "  vim.bo.filetype = 'lua'",
      "  require('nvim-treesitter-locals').setup({ lsp = true })",
      'end })',
      "vim.api.nvim_create_autocmd('LspAttach', { callback = function()",
      ("  vim.fn.writefile({ 'entered: ' .. vim.v.vim_did_enter }, %q)"):format(out),
      "  vim.cmd('qa!')",
      'end })',
    }, init)
    local job = vim.fn.jobstart(
      { vim.v.progpath, '--clean', '-n', '-u', init, root .. '/a.lua' },
      { pty = true }
    )
    vim.fn.jobwait({ job }, 5000)
    vim.fn.jobstop(job)
    assert.same({ 'entered: 1' }, vim.fn.readfile(out))
    -- a command for the file runs before that
    job = vim.fn.jobstart(
      { vim.v.progpath, '--clean', '-n', '-u', init, root .. '/a.lua', '-c', 'echo' },
      { pty = true }
    )
    vim.fn.jobwait({ job }, 5000)
    vim.fn.jobstop(job)
    assert.same({ 'entered: 0' }, vim.fn.readfile(out))
  end)

  it('asks a language server first, and treesitter when none is attached', function()
    local actions = {
      ['textDocument/declaration'] = { 'navigation', 'goto_declaration' },
      ['textDocument/implementation'] = { 'navigation', 'goto_implementation' },
      ['textDocument/typeDefinition'] = { 'navigation', 'goto_type_definition' },
      ['textDocument/references'] = { 'xref', 'find_references' },
    }
    local buf, asked, fell_back = open('b.lua'), {}, {}
    local capabilities = {
      declarationProvider = true,
      implementationProvider = true,
      typeDefinitionProvider = true,
      referencesProvider = true,
    }
    local id = fake_server('navigates', capabilities, function(method)
      asked[method] = true
    end)
    local function run_all()
      for method, action in pairs(actions) do
        local mod = require('nvim-treesitter-locals.' .. action[1])
        local original = mod[action[2] .. '_ts']
        mod[action[2] .. '_ts'] = function()
          fell_back[method] = true
        end
        mod[action[2]]()
        mod[action[2] .. '_ts'] = original
      end
    end
    run_all()
    assert.same({}, fell_back)
    for method in pairs(actions) do
      assert.is_true(asked[method], method)
    end
    vim.lsp.buf_detach_client(buf, id)
    run_all()
    for method in pairs(actions) do
      assert.is_true(fell_back[method], method)
    end
  end)

  it('only says so on a Neovim that is too old', function()
    local told, notify, has, group = {}, vim.notify, vim.fn.has, 'NvimTreesitterLocalsSetup'
    vim.api.nvim_del_augroup_by_name(group)
    vim.notify = function(msg)
      told[#told + 1] = msg
    end
    vim.fn.has = function(feature)
      return feature == 'nvim-0.12' and 0 or has(feature)
    end
    require('nvim-treesitter-locals').setup({ keymaps = { signature_help = '<C-s>' } })
    vim.notify, vim.fn.has = notify, has
    assert.same(
      { 'nvim-treesitter-locals needs Neovim 0.12 or newer; use tag 0.5.4 on older versions' },
      told
    )
    assert.equals(0, vim.fn.exists('#' .. group))
  end)

  it('names the keymaps that were removed, and sets the others', function()
    local told, notify = {}, vim.notify
    vim.notify = function(msg)
      told[#told + 1] = msg
    end
    require('nvim-treesitter-locals').setup({
      keymaps = { signature_help = '<C-s>', extract_variable = 'ge', goto_next_usage = ']]' },
    })
    vim.notify = notify
    assert.same(
      {
        'nvim-treesitter-locals: removed in 0.6, take it out of `keymaps`: extract_variable, signature_help',
      },
      told
    )
    open('b.lua')
    vim.wait(1000, function()
      return vim.fn.maparg(']]', 'n', false, true).desc == 'Next usage'
    end)
    assert.equals('Next usage', vim.fn.maparg(']]', 'n', false, true).desc)
  end)

  it('says so when there is nowhere to go, and takes a count to the next usage', function()
    local told, notify = {}, vim.notify
    vim.notify = function(msg)
      told[#told + 1] = msg:match(': (.*)')
    end
    project({ ['n.py'] = 'def once(): pass\n# note\nv = 1\nv\nv\nv\n' })
    require('nvim-treesitter-locals').setup({
      keymaps = { goto_next_usage = ']]', goto_previous_usage = '[[' },
    })
    local buf = open('n.py')
    vim.wait(1000, function()
      return vim.fn.maparg('[[', 'n', false, true).desc == 'Previous usage'
    end)
    local function press(row, col, keys)
      vim.api.nvim_win_set_cursor(0, { row, col })
      if type(keys) == 'string' then
        vim.api.nvim_feedkeys(keys, 'xt', false)
      else
        keys(buf)
        vim.wait(1000, function()
          return #told > 0
        end)
      end
      local said = table.concat(told, ' ')
      told = {}
      return vim.api.nvim_win_get_cursor(0)[1] .. ' ' .. said
    end
    local got = {
      press(1, 5, require('nvim-treesitter-locals.xref').find_references_ts),
      press(1, 5, ']]'),
      press(2, 3, '[['),
      press(3, 0, '3]]'),
      press(3, 0, '6[['),
      press(3, 0, '4]]'),
    }
    vim.notify = notify
    assert.same(
      {
        '1 already at the only result',
        '1 already at the only result',
        '2 nothing found',
        '6 ',
        '5 ',
        '3 ',
      },
      got
    )
  end)

  it('says that it does not support what another server answers', function()
    local buf = open('b.lua')
    local ours = vim.lsp.get_clients({ bufnr = buf, name = 'ts-locals' })[1]
    local id = fake_server(
      'hovers',
      { hoverProvider = true, workspace = { fileOperations = { willRename = { filters = {} } } } }
    )
    assert.is_false(ours:supports_method('textDocument/hover', buf))
    assert.is_true(ours:supports_method('textDocument/hover'))
    assert.is_true(ours:supports_method('textDocument/definition', buf))
    assert.is_true(ours:supports_method('workspace/willRenameFiles', buf)) -- see `handled`
    vim.lsp.buf_detach_client(buf, id)
    assert.is_true(ours:supports_method('textDocument/hover', buf))
  end)

  it('leaves highlighting to a language server once something asks one for highlights', function()
    local highlight, buf = require('nvim-treesitter-locals.highlight'), open('b.lua')
    local ns = vim.api.nvim_create_namespace('nvim-treesitter-locals-highlight')
    local function marks(event)
      if event then
        vim.api.nvim_exec_autocmds(event, { buffer = buf })
      end
      return #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
    end
    highlight.enable(buf)
    vim.api.nvim_win_set_cursor(0, { 2, 6 })
    vim.lsp.buf.document_highlight() -- only our own server answers
    assert.equals(2, marks('CursorHold'))
    local id = fake_server('highlights', { documentHighlightProvider = true })
    assert.equals(2, marks('CursorHold')) -- nothing would draw those of the server
    vim.lsp.buf.document_highlight()
    assert.equals(0, marks())
    assert.equals(0, marks('CursorHold'))
    vim.lsp.buf_detach_client(buf, id)
    fake_server('highlights again', { documentHighlightProvider = true }) -- nobody has asked this one
    assert.equals(2, marks('CursorHold'))
    local ours = vim.lsp.get_clients({ bufnr = buf, name = 'ts-locals' })[1]
    assert(vim.wait(1000, function() -- its answers are drawn into the buffer, which is about to go
      return not next(ours.requests)
    end))
  end)

  it('does nothing of its own accord in a very large buffer, but what it is asked for', function()
    local highlight, index =
      require('nvim-treesitter-locals.highlight'), require('nvim-treesitter-locals.index')
    local buf = open('b.lua')
    local ns = vim.api.nvim_create_namespace('nvim-treesitter-locals-highlight')
    vim.api.nvim_buf_set_lines(
      buf,
      -1,
      -1,
      false,
      { 'function Late() end', '-- ' .. ('x'):rep(600 * 1024) }
    )
    vim.api.nvim_win_set_cursor(0, { 2, 6 })
    highlight.enable(buf)
    vim.api.nvim_exec_autocmds('CursorHold', { buffer = buf })
    assert.same({}, vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}))
    highlight.highlight_definitions(buf)
    assert.equals(2, #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}))

    local function ask(method, col, context)
      local params = {
        textDocument = { uri = vim.uri_from_bufnr(buf) },
        position = { line = 3, character = col },
        context = context,
      }
      local _, reply = next(vim.lsp.buf_request_sync(buf, 'textDocument/' .. method, params, 5000))
      return reply.result
    end
    assert.is_nil(ask('documentHighlight', 1))
    assert.is_nil(ask('completion', 2, { triggerKind = 1 }))
    assert.is_nil(ask('signatureHelp', 6, { triggerKind = 2 }))

    local idx = await(function(cb)
      index.update(root, cb, nil, nil, true)
    end)
    assert.is_nil(idx.names.Late)
    assert.equals(1, #ask('definition', 1))
    assert.is_truthy(ask('signatureHelp', 6))
    assert.is_truthy(idx.names.Late)
  end)

  it('jumps to definitions in other files', function()
    local buf = open('b.lua')
    assert.equals('a.lua:1:11', fmt(await(symbols.definition, buf, { 2, 8 })))
    assert.equals('a.lua:4:9', fmt(await(symbols.definition, buf, { 3, 0 })))
  end)

  it('tells same-named members of different modules apart', function()
    assert.equals('x.lua:1:11', fmt(await(symbols.definition, open('z.lua'), { 2, 2 })))
    -- an alias is followed through the import it was bound by
    assert.equals('x.lua:1:11', fmt(await(symbols.definition, open('w.lua'), { 2, 6 })))
    assert.equals(
      'w.lua:2:6 x.lua:1:11 z.lua:2:2',
      fmt(await(symbols.references, open('x.lua'), { 1, 11 }))
    )
  end)

  it('separates the declaration (an import) from the definition', function()
    local buf = open('q.py')
    assert.equals('p.py:0:4', fmt(await(symbols.definition, buf, { 1, 0 })))
    assert.equals('q.py:0:14', fmt(await(symbols.declaration, buf, { 1, 0 })))
  end)

  it('lists incoming and outgoing calls by function', function()
    local buf = open('m.lua')
    local function calls(list)
      local out = {}
      for _, call in ipairs(list) do
        out[#out + 1] = call.item.name .. '@' .. call.ranges[1].row .. ':' .. call.ranges[1].col
      end
      table.sort(out)
      return table.concat(out, ' ')
    end
    assert.equals('helper@3:4 top@7:4', calls(await(symbols.incoming_calls, buf, { 1, 11 })))
    assert.equals('helper@6:2 leaf@7:4', calls(await(symbols.outgoing_calls, buf, { 5, 11 })))
  end)

  it('takes the creation of an object for a call of its class', function()
    project({
      ['Dog.java'] = 'class Dog {\n  Dog(int n) {}\n  Dog self(Dog d) { return d; }\n}\n',
      ['Use.java'] = 'class Use {\n  Dog make() { return new Dog(1); }\n  Dog pass(Dog d) { return d; }\n}\n',
      ['k.py'] = 'class Store:\n    pass\n',
      ['u.py'] = 'from k import Store\ndef build():\n    return Store("a")\ndef check(x: Store):\n    return isinstance(x, Store)\n',
      ['a.hpp'] = 'struct Cat { Cat(int n); void go(); };\n',
      ['a.cpp'] = '#include "a.hpp"\nCat::Cat(int n) {}\nvoid Cat::go() {}\nvoid f(Cat &c) {\n  Cat a(1);\n  g(Cat(2), new Cat(3));\n}\n',
      ['t.ts'] = 'type Pt = { x: number };\nfunction Pt(): Pt { return { x: 1 }; }\nfunction g() { return Pt(); }\n', -- a type of the same name
    })
    local function calls(what, file, pos)
      return vim.tbl_map(function(call)
        return ('%s %d'):format(call.item.name, #call.ranges)
      end, (await(symbols[what], open(file), pos)))
    end
    assert.equals('Dog.java:0:6', fmt(await(symbols.functions, open('Use.java'), { 1, 26 })))
    assert.same({}, await(symbols.functions, open('Use.java'), { 1, 2 }))
    assert.same({ 'make 1' }, calls('incoming_calls', 'Use.java', { 1, 26 }))
    assert.same({ 'make 1' }, calls('incoming_calls', 'Dog.java', { 1, 2 }))
    assert.same({ 'Dog 1' }, calls('outgoing_calls', 'Use.java', { 1, 6 }))
    assert.same({}, calls('outgoing_calls', 'Use.java', { 2, 6 }))
    assert.same({ 'build 1' }, calls('incoming_calls', 'k.py', { 0, 6 }))
    assert.same({ 'Store 1' }, calls('outgoing_calls', 'u.py', { 1, 4 }))
    assert.same({ 'f 3' }, calls('incoming_calls', 'a.cpp', { 1, 5 }))
    assert.same({ 'Cat 3' }, calls('outgoing_calls', 'a.cpp', { 3, 5 }))
    assert.same({}, calls('outgoing_calls', 'a.cpp', { 1, 5 })) -- the name of a constructor is no call of it
    assert.same({ 'Pt 1', 'g 1' }, calls('incoming_calls', 't.ts', { 1, 9 }))
    -- where the text does not tell, every use counts
    project({
      ['a.go'] = 'package a\ntype Conf struct{ A int }\nfunc f() { _ = Conf{A: 1} }\n',
      ['a.rs'] = 'struct S(i32);\nfn f() { S(1); }\n',
    })
    assert.same({ 'f 1' }, calls('incoming_calls', 'a.go', { 1, 5 }))
    assert.same({ 'f 1' }, calls('incoming_calls', 'a.rs', { 0, 7 }))
  end)

  it('nests the outline by declarations, with constructors and the members of a typedef', function()
    project({
      ['a.c'] = 'typedef enum { IDLE, BUSY } State;\ntypedef struct Tag {\n  int a;\n} Tag;\ntypedef struct {\n  int b;\n} Pair, *PairPtr;\nint x, y;\n',
      ['b.cpp'] = 'struct A {\n  A();\n  ~A();\n};\nA::A() {}\n',
      ['C.java'] = 'class C<T> { int f; C() {} }\n',
      ['d.go'] = 'package d\n\ntype (\n\tA struct {\n\t\tx int\n\t}\n\tB struct {\n\t\ty int\n\t}\n)\n',
      ['open.cpp'] = 'void print(int a) {\n  if (a) {\nvoid print(char a) { put(a); }\nvoid print(long a) { put(a); }\nstruct Size { int n; } g() { }\n',
    })
    require('nvim-treesitter-locals').setup({ cross_file = true, lsp = true })
    local function outline(file)
      local params = { textDocument = { uri = vim.uri_from_bufnr(open(file)) } }
      local _, reply =
        next(vim.lsp.buf_request_sync(0, 'textDocument/documentSymbol', params, 5000))
      local function show(list)
        return table.concat(
          vim.tbl_map(function(item)
            return item.name
              .. ':'
              .. item.kind
              .. (#item.children > 0 and '(' .. show(item.children) .. ')' or '')
          end, list),
          ' '
        )
      end
      return show(reply.result)
    end
    assert.equals(
      'State:5(IDLE:22 BUSY:22) Tag:5(a:8) Pair:5(b:8) PairPtr:5 x:13 y:13',
      outline('a.c')
    )
    assert.equals('A:5(A:9 ~A:9) A:9', outline('b.cpp'))
    assert.equals('C:5(f:8 C:9)', outline('C.java'))
    assert.equals('A:5(x:8) B:5(y:8)', outline('d.go'))
    local open_error = outline('open.cpp') -- all in it have its range
    assert.equals(3, select(2, open_error:gsub('print', '')))
    assert.matches('Size:5', open_error)
  end)

  it(
    'finds what is private to a file among the symbols of the project, but nothing inside of a function',
    function()
      project({
        ['a.c'] = 'static int find_c(int a) { int find_local; return a; }\nstatic int find_var;\n',
        ['b.lua'] = 'local function find_lua()\n  local function find_inner() end\nend\n',
        ['c.ts'] = "import './d';\nfunction find_ts() {}\nclass FindClass {}\ninterface FindType { a: number }\nexport class FindOut {}\n",
      })
      local names = {}
      for _, loc in ipairs((await(symbols.workspace, open('b.lua'), 'find'))) do
        names[#names + 1] = loc.name .. ' ' .. loc.kind
      end
      assert.same(
        {
          'find_c function',
          'find_lua function',
          'find_ts function',
          'FindClass class',
          'FindType interface',
          'FindOut class',
        },
        names
      )
    end
  )

  it('credits a call to the function before it when several are on one line', function()
    project({ ['a.js'] = 'function a() {}\nconst h = { open: () => a(), close: () => 1 };\n' })
    local call = await(symbols.incoming_calls, open('a.js'), { 0, 9 })[1]
    assert.equals('open', call.item.name)
  end)

  it('credits what is in front of the name of a function to it', function()
    project({
      ['a.cpp'] = 'int size();\ndecltype(size()) make() { return 1; } int next() { return 1; }\n',
      ['b.js'] = 'function wrap() {}\nfunction outer() {\n  wrap(function inner() {\n  });\n}\n',
    })
    local function callers(file, pos)
      return vim.tbl_map(function(call)
        return call.item.name .. ' ' .. call.item.kind
      end, (await(symbols.incoming_calls, open(file), pos)))
    end
    assert.same({ 'make function' }, callers('a.cpp', { 0, 4 }))
    assert.same({ 'outer function' }, callers('b.js', { 0, 9 }))
  end)

  it('uses unsaved buffer contents', function()
    local b = open('b.lua')
    vim.api.nvim_buf_set_lines(b, -1, -1, false, { "Shout('z')" })
    local a = open('a.lua')
    assert.equals('a.lua:4:9 b.lua:3:0 b.lua:4:0', fmt(await(symbols.references, a, { 4, 9 })))
  end)

  it('renames across files and rejects unusable names', function()
    local buf = open('a.lua')
    local err, locs = await(symbols.rename, buf, { 4, 9 }, 'Yell')
    assert.is_nil(err)
    assert.equals('a.lua:4:9 b.lua:3:0', fmt(locs))
    assert.is_string((await(symbols.rename, buf, { 4, 9 }, 'end')))
    assert.is_string((await(symbols.rename, buf, { 4, 9 }, '1x')))
    -- `s` would be captured by the parameter of the same name
    assert.is_string((await(symbols.rename, buf, { 4, 15 }, 'Shout')))
  end)

  it(
    'holds garbage collection off while it works out import edits, also when that fails',
    function()
      local move, idx, calls =
        require('nvim-treesitter-locals.move'),
        await(require('nvim-treesitter-locals.index').update, root),
        {}
      local original = collectgarbage
      _G.collectgarbage = function(what, ...)
        calls[#calls + 1] = what
        return original(what, ...)
      end
      local ok = pcall(move.edits, idx, { [root .. '/a.lua'] = root .. '/c.lua' })
      local worked, err = pcall(
        move.edits,
        { root = root },
        { [root .. '/a.lua'] = root .. '/c.lua' }
      )
      _G.collectgarbage = original
      assert.same(
        { true, false, 'stop', 'restart', 'stop', 'restart' },
        { ok, worked, unpack(calls) }
      )
      assert.matches(':%d+: ', err)
    end
  )

  it(
    'answers for a buffer that is gone, and renames nothing in a file that has just changed',
    function()
      local index, buf = require('nvim-treesitter-locals.index'), open('b.lua')
      local update, before = index.update, nil
      index.update = function(r, cb, ...)
        return update(r, function(idx)
          before()
          cb(idx)
        end, ...)
      end
      local ok, err = pcall(function()
        before = function()
          vim.fn.writefile(
            vim.list_extend({ '-- new' }, vim.fn.readfile(root .. '/a.lua')),
            root .. '/a.lua'
          )
        end
        assert.matches('a.lua has changed', (await(symbols.rename, buf, { 3, 0 }, 'Yell')))
        before = function()
          vim.cmd('silent! %bwipeout!')
        end
        for _, what in ipairs({
          'definition',
          'declaration',
          'references',
          'incoming_calls',
          'outgoing_calls',
        }) do
          assert.same({ what, {} }, { what, (await(symbols[what], open('b.lua'), { 3, 0 })) })
        end
      end)
      index.update = update
      assert(ok, err)
    end
  )

  for _, packer in ipairs({ 'zstd', 'gzip', 'no program' }) do
    describe('with ' .. packer .. ' to pack the index', function()
      local index = require('nvim-treesitter-locals.index')
      local system, executable, hrtime = vim.system, vim.fn.executable, vim.uv.hrtime
      local magic = { zstd = '\40\181\47\253', gzip = '\31\139' }
      if magic[packer] and executable(packer) ~= 1 then
        return
      end
      before_each(function()
        vim.v.errmsg = ''
        vim.fn.executable = function(name)
          return (name == packer or not magic[name]) and executable(name) or 0
        end
      end)
      after_each(function()
        vim.system, vim.fn.executable, vim.uv.hrtime = system, executable, hrtime
      end)

      --- Index the project and wait until that is stored.
      local function store()
        local file = vim.fn.stdpath('cache')
          .. '/nvim-treesitter-locals/'
          .. vim.fn.sha256(root)
          .. '.idx'
        local known = vim.deepcopy(await(index.update, root).files)
        assert.is_true(vim.tbl_count(known) > 0)
        assert(vim.wait(5000, function()
          return vim.uv.fs_stat(file) ~= nil
        end))
        return file, known
      end
      local function new_session()
        package.loaded['nvim-treesitter-locals.index'] = nil
        local session = require('nvim-treesitter-locals.index')
        package.loaded['nvim-treesitter-locals.index'] = index
        return session
      end

      it('starts a new session from a cache that does not repeat field names', function()
        local file, known = store()
        local text = vim.fn.readblob(file)
        if magic[packer] then
          assert.equals(magic[packer], text:sub(1, #magic[packer]))
          text = system({ packer, '-dc' }, { stdin = text }):wait().stdout
        end
        assert.is_truthy(text:find('Shout', 1, true))
        assert.is_nil(text:find('end_col', 1, true))
        for _, early in ipairs({ true, false }) do
          local session, now, idx = new_session(), 0, nil
          session.analyze_file = function()
            error('it was stored')
          end
          vim.uv.hrtime = function() -- every step takes long, and an event-loop turn of its own
            now = now + 20e6
            return now
          end
          session.update(root, function(got)
            idx = got
          end)
          local files = early and vim.deepcopy(session.files(root)) -- asked for while they are being loaded
          vim.wait(100000, function()
            return idx ~= nil
          end)
          vim.uv.hrtime = hrtime
          assert.same(known, files or known)
          assert.same(known, idx.files)
        end
      end)

      if not magic[packer] then
        it('reads a file again whose stored symbols turn out to be damaged', function()
          local file, known = store()
          local path = root .. '/a.lua'
          local at, to = assert(vim.fn.readblob(file):find(known[path].pack, 1, true))
          local f = assert(io.open(file, 'r+b'))
          f:seek('set', at - 1)
          f:write(('\0'):rep(to - at + 1))
          f:close()
          local session = new_session()
          local syms = await(function(cb)
            session.update(root, function(idx)
              cb(session.at(idx, path, 'Shout'))
            end)
          end)
          assert.equals('Shout', syms[1].name)
        end)
        return
      end

      for what, script in pairs({ fails = 'exit 1', ['is killed'] = 'echo half; kill -9 $$' }) do
        it('stores the plain text when that ' .. what, function()
          vim.system = function(cmd, ...)
            return system(cmd[1] == packer and { 'sh', '-c', script } or cmd, ...)
          end
          assert.is_truthy(vim.fn.readblob((store())):find('Shout', 1, true))
        end)
      end

      it('reads the files again when it cannot be unpacked', function()
        local file, known = store()
        local text = vim.fn.readblob(file)
        local damaged = text:sub(1, #text / 2) .. '?' .. text:sub(#text / 2 + 2)
        for what, run in pairs({
          damaged = system,
          gone = function(cmd, ...)
            return system(cmd[1] == packer and { 'no-such-program' } or cmd, ...)
          end,
          hanging = function(cmd, ...) -- before Neovim 0.13 wait() returns nil when a child of it holds the pipes
            return cmd[1] == packer and { wait = function() end } or system(cmd, ...)
          end,
        }) do
          local f = assert(io.open(file, 'wb'))
          f:write(what == 'damaged' and damaged or text)
          f:close()
          vim.system = run
          local session = new_session()
          assert.same({}, session.files(root), what)
          assert.same(known, await(session.update, root).files, what)
        end
        assert.equals('', vim.v.errmsg)
      end)
    end)
  end

  it('deletes stored indexes that were not used for long', function()
    local dir = vim.fn.stdpath('cache') .. '/nvim-treesitter-locals/'
    local outside = root .. '/' .. ('d'):rep(64) .. '.idx'
    local now = os.time()
    local function put(name, days)
      local file = name:find('/') and name or dir .. name
      vim.fn.writefile({ 'x' }, file)
      assert(vim.uv.fs_utime(file, now - days * 86400, now - days * 86400))
      return file
    end
    vim.fn.mkdir(dir, 'p')
    local a = ('a'):rep(64) .. '.idx'
    local gone = { put(a, 91), put(a .. '.123.part', 91) }
    local own = put(vim.fn.sha256(root) .. '.idx', 91) -- opened now, whether or not it changes
    local kept = {
      own,
      put(('b'):rep(64) .. '.idx', 89),
      put(a .. '.456.part', 0),
      put('notes.idx', 91),
      put(a .. '.bak', 91),
      put(outside, 91),
    }
    kept[#kept + 1] = dir .. ('c'):rep(64) .. '.idx'
    assert(vim.uv.fs_symlink(outside, kept[#kept]))

    local index = require('nvim-treesitter-locals.index')
    package.loaded['nvim-treesitter-locals.index'] = nil
    require('nvim-treesitter-locals.index').files(root)
    package.loaded['nvim-treesitter-locals.index'] = index
    vim.wait(2000, function()
      return not vim.uv.fs_stat(gone[1]) and not vim.uv.fs_stat(gone[2])
    end)
    vim.wait(50)
    for _, file in ipairs(gone) do
      assert.is_nil(vim.uv.fs_stat(file), file)
    end
    for _, file in ipairs(kept) do
      assert.is_truthy(vim.uv.fs_lstat(file), file)
    end
    assert.is_true(vim.uv.fs_stat(own).mtime.sec >= now)
  end)

  it(
    'says nothing when the cache directory cannot be made, and stores the index once it can',
    function()
      local index = require('nvim-treesitter-locals.index')
      local dir = vim.fn.stdpath('cache') .. '/nvim-treesitter-locals'
      vim.fn.delete(dir, 'rf')
      vim.fn.writefile({}, dir)
      vim.v.errmsg = ''
      local idx = await(index.update, root)
      local tried = vim.wait(5000, function()
        return vim.v.errmsg ~= '' or idx.saving == false
      end)
      vim.fn.delete(dir)
      assert.equals('', vim.v.errmsg)
      assert.is_true(tried)
      vim.fn.writefile({ 'function New() end' }, root .. '/new.lua')
      await(function(cb)
        index.update(root, cb, true)
      end)
      assert.is_true(vim.wait(5000, function()
        return vim.uv.fs_stat(dir .. '/' .. vim.fn.sha256(root) .. '.idx') ~= nil
      end))
    end
  )

  it('keeps symbols packed until they are asked for, and then the same tables', function()
    local index = require('nvim-treesitter-locals.index')
    local idx = await(index.update, root)
    local def, use, by_path = root .. '/a.lua', root .. '/b.lua', idx.names.Shout
    assert.same({ 'number', 'number' }, { type(by_path[def]), type(by_path[use]) })
    local defined = {}
    for path in index.each(idx, 'Shout', true) do -- `use` need not be looked at
      defined[#defined + 1] = path
    end
    assert.same({ def }, defined)
    assert.is_number(by_path[use])
    local syms = index.at(idx, def, 'Shout')
    assert.equals('Shout', syms[1].name)
    assert.is_true(rawequal(syms, index.at(idx, def, 'Shout')))
  end)

  it('frees an index that nobody needs, and loads it again', function()
    local index, now, analyze, late = require('nvim-treesitter-locals.index'), vim.uv.now, nil, 0
    analyze = index.analyze_file
    vim.uv.now = function()
      return now() + late
    end
    local file = vim.fn.stdpath('cache')
      .. '/nvim-treesitter-locals/'
      .. vim.fn.sha256(root)
      .. '.idx'
    local buf = open('b.lua')
    local held = setmetatable({ (await(index.update, root)) }, { __mode = 'v' })
    local function freed()
      index.release()
      collectgarbage()
      collectgarbage()
      return held[1] == nil
    end
    local ok, err = pcall(function()
      assert(vim.wait(5000, function()
        return vim.uv.fs_stat(file) ~= nil and held[1].stored
      end))
      late = 24 * 60 * 60 * 1000
      assert.is_false(freed(), 'only we answer for the buffer')
      fake_server('answers', { definitionProvider = true })
      held[1].dirty = true
      assert.is_false(freed(), 'not stored')
      held[1].dirty = false
      late = 0
      assert.is_false(freed(), 'used a moment ago')
      late = 24 * 60 * 60 * 1000
      local got
      index.update(root, function(idx)
        got = idx == held[1]
      end, true)
      late = 2 * late
      assert.is_false(freed(), 'waited for')
      assert(vim.wait(5000, function()
        return got
      end))
      late = 2 * late
      assert.is_true(freed())

      index.analyze_file = function()
        error('it was stored')
      end
      assert.equals('a.lua:4:9 b.lua:3:0', fmt(await(symbols.references, buf, { 3, 0 })))
      held[1] = await(index.update, root)
      vim.cmd('silent! %bwipeout!')
      late = 2 * late
      assert.is_true(freed(), 'the last buffer is gone')
    end)
    vim.uv.now, index.analyze_file = now, analyze
    assert(ok, err)
  end)

  it('reads the files of a language once something has installed the parser for it', function()
    local index, language = require('nvim-treesitter-locals.index'), vim.treesitter.language
    local add, seen = language.add, {}
    index.recheck()
    language.add = function(lang, ...)
      return lang ~= 'python' and add(lang, ...) or nil
    end
    for n = 1, 2 do
      index.update(root, function(idx)
        seen[n] = idx.files[root .. '/k.py'] ~= nil
      end, true)
      vim.wait(5000, function()
        return seen[n] ~= nil
      end)
      language.add = add
    end
    assert.same({ false, true }, seen)
  end)

  it('leaves nobody waiting when a file pattern is malformed or the project is gone', function()
    local index = require('nvim-treesitter-locals.index')
    require('nvim-treesitter-locals').setup({ cross_file = { file_patterns = { true } } })
    assert.is_false(pcall(index.update, root, function() end))
    require('nvim-treesitter-locals').setup({ cross_file = true, lsp = true })
    assert.equals(vim.tbl_count(FILES), vim.tbl_count(await(index.update, root).files))
    vim.fn.delete(root, 'rf')
    assert.same(
      {},
      await(function(cb)
        index.update(root, cb, true)
      end).files
    )
  end)

  it('reads a file whose buffer is closed while it looks at the disk', function()
    local index = require('nvim-treesitter-locals.index')
    local buf = open('c.lua')
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { 'function Unsaved() end' })
    assert.is_truthy(await(index.update, root).names.Unsaved)
    local stat = vim.uv.fs_stat
    vim.uv.fs_stat = function(path)
      if path == root .. '/c.lua' and vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
      return stat(path)
    end
    local idx = await(function(cb)
      index.update(root, cb, true)
    end)
    vim.uv.fs_stat = stat
    assert.is_nil(idx.names.Unsaved)
    assert.is_truthy(idx.files[root .. '/c.lua'].sec)
  end)

  it('reads a file whose buffer is opened during the scan and closed before the answer', function()
    local index, locals =
      require('nvim-treesitter-locals.index'), require('nvim-treesitter-locals.locals')
    local stat, get, bufs, closed = vim.uv.fs_stat, locals.get, nil, nil
    vim.uv.fs_stat = function(path)
      if path == root .. '/c.lua' and not bufs then
        bufs = {}
        for _, name in ipairs({ 'a.lua', 'c.lua' }) do
          local buf = open(name)
          vim.api.nvim_buf_set_lines(buf, 0, 0, false, { 'function Unsaved() end' })
          bufs[buf] = root .. '/' .. name
        end
      end
      return stat(path)
    end
    locals.get = function(buf)
      if bufs and bufs[buf] and not closed then
        closed = bufs[buf]
        vim.schedule(function()
          vim.api.nvim_buf_delete(buf, { force = true })
        end)
        vim.uv.sleep(20) -- longer than an event-loop turn may take: the other buffer is up to the next one
      end
      return get(buf)
    end
    local idx = await(function(cb)
      index.update(root, cb, true)
    end)
    vim.uv.fs_stat, locals.get = stat, get
    assert.is_nil(idx.names.Unsaved[closed])
    assert.is_truthy(idx.files[closed].sec)
  end)

  describe('with a lot to index', function()
    local index, analyze, here
    before_each(function()
      index, here = require('nvim-treesitter-locals.index'), 0
      vim.v.errmsg = ''
      analyze = index.analyze_file
      index.analyze_file = function(...)
        here = here + 1
        return analyze(...)
      end
      local files = {}
      for i = 1, 8 do
        files[('big%d.lua'):format(i)] = ("local M = {}\nfunction M.f%d() return require('a').name end\nreturn M\n"):format(
          i
        ) .. ('-- filler\n'):rep(8000)
      end
      files['latin.py'] = "name = 'caf\233'; after = name\n"
      project(files)
    end)

    after_each(function()
      index.analyze_file = analyze
    end)

    --- What the index should hold, worked out here.
    local function check(idx)
      assert.equals(9, vim.tbl_count(idx.files))
      for path, entry in pairs(idx.files) do
        local one = index.single(analyze(path, entry.lang), path)
        local want = one.files[path]
        assert.is_true(#want.names > 0 and entry.sec ~= nil)
        assert.same(index.syms(one, path), index.syms(idx, path))
        assert.same(
          { want.funcs, want.imports, want.exports, want.bases },
          { index.funcs_of(entry), entry.imports, entry.exports, entry.bases }
        )
      end
    end

    it('has other processes read the files', function()
      check(await(index.update, root))
      assert.equals(0, here)
    end)

    for what, fails in pairs({
      fail = { 'false' },
      ['write something else'] = {
        'echo',
        'Hello! This is a line of more than the 40 bytes that an H stands for.',
      },
    }) do
      it('reads them itself when those processes ' .. what, function()
        local system = vim.system
        vim.system = function(cmd, ...)
          return system(vim.tbl_contains(cmd, '-l') and fails or cmd, ...)
        end
        local ok, idx = pcall(await, index.update, root)
        vim.system = system
        assert(ok, idx)
        check(idx)
        assert.equals(9, here)
        assert.equals('', vim.v.errmsg)
      end)
    end
  end)

  it('renames at the positions files have on disk now', function()
    local buf = open('b.lua')
    await(symbols.references, buf, { 3, 0 })
    local lines = vim.fn.readfile(root .. '/a.lua')
    vim.fn.writefile(vim.list_extend({ '-- new', '-- lines' }, lines), root .. '/a.lua')
    local _, locs = await(symbols.rename, buf, { 3, 0 }, 'Yell')
    assert.equals('a.lua:6:9 b.lua:3:0', fmt(locs))
  end)

  it('shows the signature of the innermost call and its active parameter', function()
    local signature = require('nvim-treesitter-locals.signature').signature
    local buf = open('sig.lua')
    local sig = await(signature, buf, { 3, 19 }) -- print(add(1, add(2,| 3)))
    assert.equals('local function add(x, y)', sig.label)
    assert.same({ { 19, 20 }, { 22, 23 } }, sig.parameters)
    assert.equals(1, sig.active)
    assert.equals(0, await(signature, buf, { 3, 10 }).active) -- the outer add(|1, ...
    assert.is_nil(await(signature, buf, { 3, 3 })) -- not in an argument list

    -- a method in another file: `self` is not counted, a keyword argument selects its parameter
    sig = await(signature, open('u.py'), { 1, 12 }) -- K().scale(un|it='cm', factor=2)
    assert.equals("def scale(self, factor, unit='m') -> int", sig.label)
    assert.same({ { 16, 22 }, { 24, 32 } }, sig.parameters)
    assert.equals(1, sig.active)
    assert.equals('k.py:1:8', fmt({ sig.loc }))

    -- a constructor the class inherits
    assert.equals('def __init__(self, power)', await(signature, open('sub.py'), { 3, 5 }).label)

    -- over LSP, while the call is still being typed
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { 'add(1, ' })
    local params =
      { textDocument = { uri = vim.uri_from_bufnr(buf) }, position = { line = 4, character = 7 } }
    local _, reply = next(vim.lsp.buf_request_sync(buf, 'textDocument/signatureHelp', params, 5000))
    assert.equals(1, reply.result.activeParameter)
    local lines, hl = vim.lsp.util.convert_signature_help_to_markdown_lines(reply.result, 'lua')
    assert.equals('local function add(x, y)', lines[2])
    assert.same({ 1, 22, 1, 23 }, hl) -- `y` is highlighted
  end)

  it('analyzes only the function a call is typed in for its signature', function()
    local locals = require('nvim-treesitter-locals.locals')
    local signature, analyze = require('nvim-treesitter-locals.signature').signature, locals.analyze
    local buf = open('typed.py')
    vim.api.nvim_buf_set_lines(
      buf,
      0,
      -1,
      false,
      vim.split(
        'from k import K\nfrom p import greet as hello\nfrom refactor import f\n\ndef first(a, b): pass\n\ndef typed(x):\n    pass\n\n'
          .. 'class Late:\n    def __init__(self, size): pass\n    def m(self, p, q): pass\n    def go(self):\n        pass\n\n'
          .. 'def last(c, d): pass\n\ndef more():\n    return last(1, 2)\n',
        '\n'
      )
    )
    local full = 0
    locals.analyze = function(root, source, lang, part)
      full = full + (not part and source:find('class Late') and 1 or 0)
      return analyze(root, source, lang, part)
    end
    local got = {}
    for _, case in ipairs({ -- row, text, what the editor has put behind the cursor
      { 7, 'last(1, ', ')' },
      { 7, 'first(1, ', '' },
      { 7, 'print(last(', '' },
      { 7, 'f(', ')' },
      { 7, 'hello(', ')' },
      { 7, 'K().scale(1, ', ')' },
      { 7, 'Late(', '' },
      { 13, '    self.m(1, ', ')' },
      { 13, '    self.m(', '' },
    }) do
      local row, text, after = unpack(case)
      vim.api.nvim_buf_set_lines(buf, row, row + 1, false, { '    ' .. text .. after, '' }) -- (a line more each time)
      local sig = await(signature, buf, { row, 4 + #text })
      got[#got + 1] = sig and ('%s %d %s'):format(sig.label, sig.active, fmt({ sig.loc }))
      vim.api.nvim_buf_set_lines(buf, row, row + 2, false, { '    pass' })
    end
    locals.analyze = analyze
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.same({
      'def last(c, d) 1 typed.py:16:4',
      'def first(a, b) 1 typed.py:4:4',
      'def last(c, d) 0 typed.py:16:4',
      'def f(a) 0 refactor.py:0:4',
      'def greet() 0 p.py:0:4',
      "def scale(self, factor, unit='m') -> int 1 k.py:1:8",
      'def __init__(self, size) 0 typed.py:11:8',
      'def m(self, p, q) 1 typed.py:11:8',
      'def m(self, p, q) 0 typed.py:11:8',
    }, got)
    assert.equals(2, full) -- one for each of the functions that were typed in
  end)

  it(
    'analyzes nothing more for the signature with each letter of the arguments, also next to completion',
    function()
      local locals, analyze, runs = require('nvim-treesitter-locals.locals'), nil, {}
      local buf = open('typed.py')
      vim.api.nvim_buf_set_lines(
        buf,
        0,
        -1,
        false,
        {
          'class All:',
          '    def m(self, one, two): pass',
          '    def go(self):',
          '',
          '    def last(self): pass',
        }
      )
      analyze = locals.analyze
      locals.analyze = function(...)
        runs[#runs] = runs[#runs] + 1
        return analyze(...)
      end
      for _, text in ipairs({ 'self.m(', 'self.m(o', 'self.m(one,', 'self.m(one, t' }) do
        vim.api.nvim_buf_set_lines(buf, 3, 4, false, { '        ' .. text })
        runs[#runs + 1] = 0
        await(require('nvim-treesitter-locals.completion').complete, buf, { 3, 8 + #text })
        runs[#runs + 1] = 0
        local sig =
          await(require('nvim-treesitter-locals.signature').signature, buf, { 3, 8 + #text })
        assert.equals('def m(self, one, two)', sig and sig.label)
      end
      locals.analyze = analyze
      vim.api.nvim_buf_delete(buf, { force = true })
      assert.same({ 0, 0, 0 }, { runs[4], runs[6], runs[8] })
    end
  )

  it('shows the signature of a closed call in a list without the comma behind it', function()
    local buf = open('open.ts')
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      'function line(a, b) { return a }',
      '',
      'test("x", function () {',
      '  var html = go("s", [',
      '    spawn("s", 1),',
      '    line()',
      '    spawn("s", { a: 1 }),',
      '    line("a", "b"),',
      '  ]);',
      '});',
    })
    local sig = await(require('nvim-treesitter-locals.signature').signature, buf, { 5, 9 })
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.equals('function line(a, b)', sig and sig.label)
  end)

  it('shows the signature of a function that the file also defines as another name', function()
    project({
      ['plat.h'] = 'void m_free(void *ptr);\n',
      ['plat.c'] = '#include "plat.h"\nvoid m_free(void *ptr) { }\n',
      ['a.c'] = '#if defined(P)\n#include "plat.h"\n#else\n#define m_free free\n#endif\nvoid f(void *p) {\n    m_free(\n}\n',
    })
    local sig = await(require('nvim-treesitter-locals.signature').signature, open('a.c'), { 6, 11 })
    assert.equals('void m_free(void *ptr)', sig and sig.label)
  end)

  it('completes visible names, members and workspace exports', function()
    local completion = require('nvim-treesitter-locals.completion')
    -- put `text` on a new line `row`, complete at its end: 'label/kind/rank ...'
    local function complete(buf, row, text)
      vim.api.nvim_buf_set_lines(buf, row, row, false, { text })
      local out = {}
      for _, item in ipairs(await(completion.complete, buf, { row, #text })) do
        out[#out + 1] = ('%s/%s/%d'):format(item.label, item.kind, item.sort)
      end
      vim.api.nvim_buf_set_lines(buf, row, row + 1, false, {})
      return table.concat(out, ' ')
    end

    local buf = open('n.lua')
    -- the inner local shadows the outer one; `later` is not declared yet; `fo` is being typed
    assert.equals(
      'inner/var/1 item/parameter/1 if/keyword/4 in/keyword/4',
      complete(buf, 4, '  local fo = i')
    )
    assert.equals('outer/function/2', complete(buf, 4, '  ou'))
    assert.equals('', complete(buf, 4, '  lat'))
    assert.equals('', complete(buf, 4, '  -- a comment. i'))
    -- other files: an export by prefix, the members of an imported module, of a module by name
    assert.equals('Shout/function/3', complete(buf, 4, '  Sh'))
    assert.equals('get/function/1', complete(buf, 4, '  mod.'))
    assert.equals('greet/function/1', complete(buf, 4, '  a.g'))
    assert.equals('helper/function/2', complete(buf, 4, '  self.he'))

    buf = open('q.py')
    assert.equals('greet/import/2 global/keyword/4', complete(buf, 2, 'g'))
    assert.equals('greet/function/1', complete(buf, 2, 'p.'))

    vim.api.nvim_buf_set_lines(buf, 2, 2, false, { 'gr' })
    local params =
      { textDocument = { uri = vim.uri_from_bufnr(buf) }, position = { line = 2, character = 2 } }
    local _, reply = next(vim.lsp.buf_request_sync(buf, 'textDocument/completion', params, 5000))
    local first = reply.result.items[1]
    assert.same({ 'greet', 9, '2greet' }, { first.label, first.kind, first.sortText })
  end)

  it(
    'completes the rest of a word without another analysis, unless something else changed',
    function()
      local completion, locals =
        require('nvim-treesitter-locals.completion'), require('nvim-treesitter-locals.locals')
      local index = require('nvim-treesitter-locals.index')
      local buf, analyze, runs = open('n.lua'), locals.analyze, 0
      await(index.update, root)
      locals.analyze = function(...)
        runs = runs + 1
        return analyze(...)
      end
      -- make line 4 `text`: what is offered at `col`, and how many analyses that took
      local function typed(text, col)
        vim.api.nvim_buf_set_lines(buf, 4, 5, false, { text })
        runs = 0
        local labels = vim.tbl_map(function(item)
          return item.label
        end, (await(completion.complete, buf, { 4, col })))
        return table.concat(labels, ' ') .. ' ' .. runs
      end
      local ok, err = pcall(function()
        assert.equals('inner 1', typed('  print(inn)', 11))
        assert.equals('inner 0', typed('  print(inne)', 12))
        assert.equals('inner 0', typed('  print(inn)', 11))
        -- the end of the function moves with the word
        assert.equals('prefix_of_names 1', typed('  local function f(prefix_of_names) pr end', 38))
        assert.equals(
          'prefix_of_names 0',
          typed('  local function f(prefix_of_names) prefix_of_name end', 50)
        )
        assert.equals(' 1', typed('  local function f(other) prefix_of_name end', 40))
        -- the word becomes one that the file has elsewhere, and defines it
        assert.equals('later 1', typed('  local late', 12))
        assert.equals(' 1', typed('  local later', 13))
        -- the word becomes one that the parser takes for something else
        assert.equals('break_at break 1', typed('  local function f(break_at) brea end', 33))
        assert.equals('break_at break 1', typed('  local function f(break_at) break end', 34))
        -- the function defines something new for others: then the whole file is analyzed after it
        assert.equals(' 2', typed('  typed_a = 1', 9))
        assert.equals(' 0', typed('  typed_ab = 1', 10))
        -- the index is not taken for up to date
        local names = await(index.update, root).names
        assert.is_nil(names.typed_a)
        assert.is_table(names.typed_ab)
      end)
      locals.analyze = analyze
      assert(ok, err)
    end
  )

  --- Complete at the end of `word` in line `row`, which becomes `text`.
  local function complete_at(buf, row, text, word)
    vim.api.nvim_buf_set_lines(buf, row, row + 1, false, { text })
    local col = select(2, text:find(word, 1, true))
    return (await(require('nvim-treesitter-locals.completion').complete, buf, { row, col }))
  end

  it('completes a word after an edit elsewhere was undone', function()
    vim.fn.writefile(
      {
        '// one',
        '// two',
        'class Dog {',
        '  void bark() {}',
        '  void run() {',
        '    b();',
        '  }',
        '}',
      },
      root .. '/Dog.java'
    )
    local buf = open('Dog.java')
    assert.equals('bark', complete_at(buf, 5, '    ba();', 'ba')[1].label)
    local top = vim.api.nvim_buf_get_lines(buf, 0, 2, false)
    vim.api.nvim_buf_set_lines(buf, 0, 2, false, {})
    vim.treesitter.get_parser(buf):parse()
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, top)
    assert.equals('bark', complete_at(buf, 5, '    bar();', 'bar')[1].label)
  end)

  it('knows an import by the word `require` that is being typed', function()
    vim.fn.writefile({ '' }, root .. '/r.js')
    local buf = open('r.js')
    complete_at(buf, 0, "const requireX = requir('./b');", '= requir')
    assert.equals(
      'import',
      complete_at(buf, 0, "const requireX = require('./b');", '= require')[1].kind
    )
  end)

  it('gives a request that waits with a completion the text as it is', function()
    local index, buf = require('nvim-treesitter-locals.index'), open('n.lua')
    complete_at(buf, 4, '  typed_a = 1', 'typed_a')
    local update = index.update
    index.update = function(r, cb, _, ...) -- have it look at the disk, so that others can join
      return update(r, cb, true, ...)
    end
    local names
    vim.api.nvim_buf_set_lines(buf, 4, 5, false, { '  typed_ab = 1' })
    require('nvim-treesitter-locals.completion').complete(buf, { 4, 10 }, function() end)
    index.update = update
    update(root, function(idx)
      names = vim.tbl_keys(idx.names)
    end)
    vim.wait(5000, function()
      return names ~= nil
    end)
    assert.is_true(vim.tbl_contains(names, 'typed_ab'))
  end)

  it('completes from the index as it is, and looks at the disk behind that', function()
    local index, buf = require('nvim-treesitter-locals.index'), open('n.lua')
    local complete = require('nvim-treesitter-locals.completion').complete
    local idx = await(index.update, root)
    vim.fn.writefile({ 'function Shown() end' }, root .. '/new.lua')
    vim.api.nvim_buf_set_lines(buf, 4, 5, false, { '  Sho' })
    idx.checked = idx.checked - 5000
    local function labels()
      local out, more
      complete(buf, { 4, 5 }, function(items, incomplete)
        out, more =
          vim.tbl_map(function(item)
            return item.label
          end, items), incomplete
      end)
      return out, more -- nil when it waits
    end
    assert.same({ 'Shout' }, labels())
    vim.api.nvim_buf_set_lines(buf, 4, 5, false, { ' mod.' })
    assert.is_true(select(2, labels())) -- the client asks again with the next letter
    vim.api.nvim_buf_set_lines(buf, 4, 5, false, { '  Sho' })
    vim.wait(5000, function()
      return idx.updating
    end)
    assert.is_table(labels())
    vim.wait(5000, function()
      return not idx.updating
    end)
    assert.same({ 'Shout', 'Shown' }, labels())
  end)

  it('completes members like the full analysis while a function is typed in', function()
    vim.fn.writefile({ 'local M = {}', 'function M.trim() end', 'return M' }, root .. '/util.lua')
    vim.fn.writefile(
      {
        'local function f()',
        '  local util = 1',
        'end',
        'local function g()',
        '',
        'end',
        'print(f, g)',
      },
      root .. '/v.lua'
    )
    local buf = open('v.lua')
    complete_at(buf, 4, '  p', 'p')
    -- `util` is something else in this file, if only in another function
    for _, item in ipairs(complete_at(buf, 4, '  util.', 'util.')) do
      assert.equals(3, item.sort, item.label)
    end

    vim.fn.writefile({ 'fn first() {}', 'fn main() {', '', '}' }, root .. '/main.rs')
    buf = open('main.rs')
    local function labels(...)
      return vim.tbl_map(function(item)
        return item.label
      end, complete_at(buf, ...))
    end
    labels(2, '  f', 'f')
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { 'fn renamed() {}' })
    assert.same({ 'main', 'renamed' }, labels(2, '  crate::', 'crate::'))
    assert.same({ 'renamed' }, labels(2, '  crate::r', 'crate::r'))
  end)

  --- Labels offered at the `|` in the last of `files`, name and text in turn.
  local function offered(...)
    local files = { ... }
    for i = 1, #files, 2 do
      vim.fn.mkdir(vim.fs.dirname(root .. '/' .. files[i]), 'p')
      vim.fn.writefile(vim.split((files[i + 1]:gsub('|', '')), '\n'), root .. '/' .. files[i])
    end
    local before = files[#files]:match('^[^|]*')
    local row = select(2, before:gsub('\n', ''))
    local buf = open(files[#files - 1])
    await(function(cb)
      require('nvim-treesitter-locals.index').update(root, cb, true)
    end)
    return table.concat(
      vim.tbl_map(
        function(item)
          return (item.kind ~= 'keyword' or item.label == 'default') and item.label or nil
        end,
        (
          await(
            require('nvim-treesitter-locals.completion').complete,
            buf,
            { row, #before:match('[^\n]*$') }
          )
        )
      ),
      ' '
    )
  end

  it('completes members inherited from classes in other files', function()
    local far, near =
      'class Far:\n    def _deep(self): pass\n',
      'from pk.far import Far\nclass Near(Far):\n    limit = 3\n    def load(self): pass\n'
    assert.equals(
      '_deep limit load own',
      offered(
        'pk/far.py',
        far,
        'pk/near.py',
        near,
        'pk/child.py',
        'from pk.near import Near\nclass Child(Near):\n    def own(self):\n        self.|\n'
      )
    )
    assert.equals(
      'load',
      offered(
        'pk/child2.py',
        'from pk.near import Near as N\nclass Child2(N):\n    def own(self):\n        self.lo|\n'
      )
    )
    far, near =
      'export class Far { deep() {} #no = 1 }',
      "import { Far } from './far';\nexport default class Near extends Far { load() {} }"
    assert.equals(
      'deep load own',
      offered(
        'ts/far.ts',
        far,
        'ts/near.ts',
        near,
        'ts/child.ts',
        "import Base from './near';\nclass Child extends Base {\n  own() {\n    this.|\n  }\n}\n"
      )
    )
    far, near =
      'package jv;\nclass Far { void walkFar() {} private int walkNot; }',
      'package jv;\nclass Near extends Far { int walkNear; }'
    local java = 'package jv;\nclass Child extends Near {\n  void own() {\n    %s\n  }\n}\n'
    assert.equals(
      'own walkFar walkNear',
      offered('jv/Far.java', far, 'jv/Near.java', near, 'jv/Child.java', java:format('this.|'))
    )
    assert.equals('walkFar walkNear', offered('jv/Child.java', java:format('wal|')))
    assert.equals(
      'all',
      offered(
        'jv/Ext.java',
        'package jv;\nclass Ext extends ext.Base { int all; private int not; }',
        'jv/Use.java',
        'package jv;\nclass Use { void f(Ext e) {\n    e.|\n  }\n}\n'
      )
    )
    vim.fn.writefile({ 'struct Base { void other(); };' }, root .. '/cc_base.hpp')
    vim.fn.writefile(
      {
        '#include "cc_base.hpp"',
        'class Child : public Base { public: Child(); void own(); int otter; };',
        'struct No { int ottawa; };',
      },
      root .. '/cc.hpp'
    )
    local cpp =
      '#include "cc.hpp"\nvoid Child::own() {%s}\nChild::Child() {\n  %s\n}\nvoid free_one() {\n  %s\n}\n'
    assert.equals('other otter', offered('cc.cpp', cpp:format(' ot| ', '', '')))
    assert.equals('Child free_one other otter own', offered('cc.cpp', cpp:format(' | ', '', '')))
    assert.equals('other otter', offered('cc.cpp', cpp:format('', 'ot|', '')))
    assert.equals('', offered('cc.cpp', cpp:format('', '', 'ot|')))
    require('nvim-treesitter-locals').setup({ cross_file = false })
    assert.equals(
      'count',
      offered(
        'cd.cpp',
        '#include "cd.hpp"\nint Conf::count = 0;\nint Other::coup = 0;\nvoid Conf::make() { cou| }\n'
      )
    )
  end)

  it('completes after `this` only what the class has when all its bases are known', function()
    local class =
      'class A%s { list: { inner: number }[] = []; constructor() {} own() { this.%s| } }\nclass B { other() {} }\n'
    assert.equals('list own', offered('this.ts', class:format('', '')))
    assert.equals('', offered('this.ts', class:format('', 'ot')))
    assert.equals('other', offered('this.ts', class:format(' extends Out', 'ot')))
    assert.equals(
      'base',
      offered(
        'fn.js',
        'function A() { this.ba| }\nutil.inherits(A, B);\nfunction B() { this.base = 1; }\n'
      )
    )
  end)

  it('completes after `super` what the base class got from its own bases', function()
    local js =
      '%sclass Mid extends Top { own() {} }\nclass Low extends Mid {\n  low() {\n    super.|\n  }\n}\nclass Other { other() {} }\n'
    local top = 'class Top { greet() {} hello() {} }\n'
    for _, ext in ipairs({ 'js', 'ts', 'tsx' }) do
      assert.equals('greet hello own', offered('sup.' .. ext, js:format(top)))
    end
    assert.equals(
      'greet hello own',
      offered(
        'sup_top.js',
        'export ' .. top,
        'sup.js',
        js:format("import { Top } from './sup_top';\n")
      )
    )
    assert.equals(
      'greet hello own',
      offered(
        'sup/Low.java',
        'package sup;\nclass Top { int greet; void hello() {} private int no; }\n'
          .. 'class Mid extends Top { void own() {} }\nclass Low extends Mid {\n  void low() {\n    super.|\n  }\n}\nclass Other { void other() {} }\n'
      )
    )
    local py = 'class Top:\n    def greet(self): pass\n    def hello(self): pass\nclass Mid(Top):\n    def own(self): pass\n'
      .. 'class Low(Mid):\n    def low(self):\n        %s.|\nclass Other:\n    def other(self): pass\n'
    assert.equals('greet hello own', offered('sup.py', py:format('super()')))
    assert.equals('greet hello own', offered('sup.py', py:format('super(Low, self)')))
    -- more than the project shows: a base from outside of it, and one exported by another name
    assert.equals(
      'save',
      offered(
        'sup.py',
        'from ext import db\nclass Mid(db.Model):\n    def own(self): pass\nclass Low(Mid):\n    def save(self):\n        super().sa|\n'
      )
    )
    assert.matches(
      'own',
      offered(
        'sup_as.ts',
        'class Mid { own() {} }\nexport { Mid as Z };\n',
        'sup.ts',
        "import { Z } from './sup_as';\nclass Low extends Z {\n  low() {\n    super.ow|\n  }\n}\n"
      )
    )
    -- of a base that is not known at all, the names in this file: one of them is what is being overridden
    for _, cross_file in ipairs({ true, false }) do
      require('nvim-treesitter-locals').setup({ cross_file = cross_file })
      assert.equals(
        'render',
        offered(
          'sup.js',
          "import { Top } from 'ext';\nclass Low extends Top { render() {} go() { super.re| } }\n"
        )
      )
      assert.equals(
        'params',
        offered(
          'sup.js',
          "const Top = require('ext');\nclass Low extends Top { static params = 1; render() { super.pa| } }\n"
        )
      )
      assert.equals(
        'run',
        offered(
          'SupLow.java',
          'import ext.Top;\nclass SupLow extends Top { void run() {} void go() { super.r| } }\n'
        )
      )
      assert.equals(
        'save',
        offered(
          'sup.py',
          'from ext import Top\nclass Low(Top):\n    def save(self): pass\n    def go(self):\n        super().sa|\n'
        )
      )
    end
  end)

  it('keeps the traits of the other impls while one is typed in', function()
    local rs =
      'use crate::b::Walk;\nstruct Own { a: u8 }\nimpl Walk for Own {}\nimpl Own {\n  fn go(&self) {\n    self.%s\n  }\n}\n'
    for _, use in ipairs({ '|', 'w|', '|' }) do
      assert.equals(
        use == '|' and 'a go walk' or 'walk',
        offered(
          'im/Cargo.toml',
          '[package]\nname = "im"\n',
          'im/src/lib.rs',
          'mod a;\nmod b;\n',
          'im/src/b.rs',
          'pub trait Walk { fn walk(&self) {} }\n',
          'im/src/a.rs',
          rs:format(use)
        )
      )
    end
  end)

  it('completes only the members of the type that the code names', function()
    vim.fn.mkdir(root .. '/ct', 'p')
    vim.fn.writefile(
      vim.split(
        [[
struct pet { int legs; struct { int day, year; } born; };
typedef struct { char *title; union { int num; float real; }; struct pet pets[4]; } Card;
typedef struct person {
  int age;
  Card *card;
  struct person *next;
  int (*run)(void);
} *Person;
typedef Card Alias;
struct pet *find(int age);
struct other { int nope; };
EXTERN Card *top;]],
        '\n'
      ),
      root .. '/ct/t.h'
    )
    local c =
      '#include "t.h"\nstruct own { Alias *link; };\nvoid f(struct pet *q, Person p, Card list[], struct own o, FILE *x) {\n  Alias a;\n  @\n  a = 1;\n}\n'
    for use, expected in pairs({
      ['q->|'] = 'born legs',
      ['if (q->|'] = 'born legs',
      ['find(q->le|'] = 'legs',
      ['q->born.|'] = 'day year',
      ['p->|'] = 'age card next run',
      ['p->card->|'] = 'num pets real title',
      ['p->next->next->a|'] = 'age',
      ['top->t|'] = 'title',
      ['a.|'] = 'num pets real title',
      ['list[0].pets[a.num].|'] = 'born legs',
      ['o.link->|'] = 'num pets real title',
      ['((struct pet *)x)->|'] = 'born legs',
      ['find(1)->|'] = 'born legs',
      ['(*q).|'] = 'born legs',
      ['q->zz|'] = '',
      ['x->no|'] = 'nope',
      ['p->run->no|'] = 'nope', -- of unknown type
    }) do
      local at = '`' .. use .. '`: '
      assert.equals(at .. expected, at .. offered('ct/a.c', (c:gsub('@', use))))
    end
    -- on lines that are new since the file was looked at, with the type further down in a language that allows that
    local others = {
      ['ct/a.go'] = {
        'package ct\nfunc f(u *User, l []User) {\n\t@\n}\ntype Base struct{ Deep int }\ntype User struct {\n\tBase\n\tPet Pet\n}\ntype Pet struct{ Legs int }\nfunc (u User) Go() {}\n',
        {
          ['u.|'] = 'Base Deep Go Pet',
          ['u.Pet.|'] = 'Legs',
          ['l[0].|'] = 'Base Deep Go Pet',
          ['l.De|'] = 'Deep',
        },
      },
      ['ct/A.java'] = {
        'class A {\n  void f(User u) {\n    @\n  }\n}\nclass Base { int deep; }\nclass User extends Base { Pet pet; Pet get() {} }\nclass Pet { int legs; }\nclass Other { Base only() {} }\n',
        {
          ['this.only().le|'] = 'legs',
          ['u.|'] = 'deep get pet',
          ['u.get().|'] = 'legs',
          ['new User().|'] = 'deep get pet',
        },
      },
      ['ct/a.rs'] = {
        'impl User {\nfn go(u: &User, v: Vec<User>) {\n  @\n}\n}\nstruct User { pet: Pet }\nimpl Walk for User {}\ntrait Walk { fn walk(&self) -> Pet {} }\nstruct Pet { legs: i32 }\n'
          .. 'trait Ext { fn ext(&self) {} }\nimpl<T: Send> Ext for T {}\nstruct Guard { inner: User }\nimpl Deref for Guard { fn deref(&self) -> &User {} }\nimpl Clone for Guard { fn clone(&self) -> Guard {} }\n',
        {
          ['u.|'] = 'go pet walk ext',
          ['if u.|'] = 'go pet walk ext',
          ['u.walk().|'] = 'legs ext',
          ['u.pet.clone().le|'] = 'legs',
          ['v.le|'] = 'legs',
          ['Guard { inner: u }.p|'] = 'pet',
        },
      },
      ['ct/a.ts'] = {
        'function f(u: User, n?: Pet, l: User[]) {\n  @\n}\nclass Base { deep = 1 }\nclass User extends Base { pet: Pet; go() {} }\ninterface Pet { legs: number }\n',
        { ['u.|'] = 'deep go pet', ['u.pet.|'] = 'legs', ['n.|'] = 'legs', ['l.le|'] = 'legs' },
      },
      ['ct/a.zig'] = {
        'const File = @import("b.zig");\nfn f(u: *User, z: *File) !Pet {\n  @\n}\nconst User = struct { pet: Pet, fn go(u: User) void {} };\nconst Pet = struct { legs: u8 };\n',
        {
          ['u.|'] = 'go pet',
          ['u.pet.|'] = 'legs',
          ['const p = Pet{ .legs = 1 }; p.|'] = 'legs',
          ['const p = try f(); p.|'] = 'legs',
          ['z.le|'] = 'legs',
        },
      },
      ['ct/a.cpp'] = {
        'struct Base { int deep; };\nstruct Pet { int legs; };\nclass User : public Base { Pet pet; void go(); };\nstruct Ptr { User *operator->(); int raw; };\nclass API LOCK Mac { int own; void f() GUARD(x) { } };\nvoid f(User &u, std::vector<User> v, Ptr p, Mac m) {\n  @\n}\n',
        {
          ['u.|'] = 'deep go pet',
          ['u.pet.|'] = 'legs',
          ['v.le|'] = 'legs',
          ['p.|'] = 'raw',
          ['p->le|'] = 'legs',
          ['m.le|'] = 'legs',
        },
      },
    }
    vim.fn.writefile({ 'at: u8,' }, root .. '/ct/b.zig')
    for file, case in pairs(others) do
      for use, expected in pairs(case[2]) do
        local at = file .. ' `' .. use .. '`: '
        assert.equals(at .. expected, at .. offered(file, (case[1]:gsub('@%f[\n]', use))))
      end
    end
  end)

  it('completes the fields of a struct in a literal of it', function()
    local go =
      'package %s\ntype Conf struct {\n\tHost string\n\tPort int\n\tBase\n\tport int\n}\ntype Base struct{ Deep int }\nfunc (c Conf) Post() {}\n'
    local use = 'package main\nimport "ex.org/m/lit"\nfunc main() {\n\tPole := 1\n\tc := %s\n}\n'
    vim.fn.mkdir(root .. '/gl/lit', 'p')
    vim.fn.writefile({ 'module ex.org/m' }, root .. '/gl/go.mod')
    assert.equals(
      'Port Pole',
      offered(
        'gl/conf.go',
        go:format('main'),
        'gl/lit/conf.go',
        go:format('lit'),
        'gl/main.go',
        use:format('Conf{Po|}')
      )
    )
    assert.equals('Base Port port', offered('gl/main.go', use:format('Conf{Host: "a", |}')))
    assert.equals(
      'Port',
      offered(
        'gl/main.go',
        use:format('[]lit.Conf{{\n\t\tHost: "a", // no\n\t\t|\n\t\tBase: b,\n\t}}')
      )
    )
    assert.equals('Pole', offered('gl/main.go', use:format('Conf{Host: Po|}')))
    assert.equals('Pole', offered('gl/main.go', use:format('Conf{"a", Po|}')))

    local rust =
      'struct P { width: i32, height: i32 }\nstruct Q { wit: i32 }\nimpl P {\n  fn new(wide: i32) -> Self { %s }\n}\n'
    assert.equals('width', offered('lit.rs', rust:format('P { wi| }')))
    assert.equals('height', offered('lit.rs', rust:format('Self { width: 1, | }')))
    assert.equals('wide', offered('lit.rs', rust:format('P { width: wi| }')))
    assert.equals('wide', offered('lit.rs', rust:format('if wide == 1 { wi| }')))
    local cfg = 'cfg_a! {\n' .. rust .. '}\n' -- in a macro call, also while something is missing
    assert.equals('width', offered('lit.rs', cfg:format('P { wi| }')))
    assert.equals('wide', offered('lit.rs', cfg:format('let a = wi|')))
    assert.equals('new', offered('lit.rs', cfg:format('let a = self.ne|')))
    -- what only a path leads to is no member of a value
    local enum =
      'enum E { On, Off }\nstruct S { on: u8 }\nimpl S { const ONE: u8 = 1; type Of = u8; fn f(&self) { %s } }\n'
    assert.equals('f on', offered('lit.rs', enum:format('g().|')))
    assert.equals('f on', offered('lit.rs', enum:format('self.|')))
    assert.equals('Off On', offered('lit.rs', enum:format('E::|')))
    -- nor is a field the module of its name
    vim.fn.writefile({ 'pub fn free() {}' }, root .. '/on.rs')
    assert.equals('f on', offered('lit.rs', 'mod on;\n' .. enum:format('self.on.|')))
  end)

  it('offers what the module exports, and nothing else, inside of an import', function()
    local base =
      'import os\nclass Base:\n    def load(self): pass\ndef first(): pass\ndef second(): pass\n'
    assert.equals(
      'Base first second',
      offered('pk/base.py', base, 'pk/child.py', 'from pk.base import |\nfake = 1\n')
    )
    assert.equals(
      'first',
      offered('pk/child.py', 'from .base import (\n    second, # a comment\n    fi|\n')
    )
    assert.equals('', offered('pk/child.py', 'from pk.base import first as f|\nfake = 1\n'))
    -- behind `as` the names that are in use and not defined
    assert.equals(
      'posix_sep print',
      offered('pk/child.py', 'from os.path import sep as p|\nprint(posix_sep.pos)\npat = 1\n')
    )
    assert.equals(
      'bar',
      offered('as.ts', "import { a as b| } from 'm';\nbar();\nlet bat = bar.baz;\n")
    )
    assert.equals('', offered('pk/child.py', 'from os import |\nfake = 1\n'))
    assert.equals('fake', offered('pk/child.py', 'from pk.base import first\nfake = 1\nfa|'))
    -- of a package that is not in the project only what the file uses is known
    assert.equals('dumps', offered('pk/child.py', 'from json import du|\ndumps(1)\n'))
    assert.equals('', offered('pk/child.py', 'from pk.base import du|\ndumps(1)\n'))
    assert.equals('dumps', offered('pk/child.py', 'from ._native import du|\ndumps(1)\n'))
    assert.equals(
      'useEffect',
      offered('react_user.ts', 'import { useEf| } from "react";\nuseEffect(() => {});\n')
    )
    assert.equals('base', offered('pk/child.py', 'from . import |\n')) -- a folder without an __init__.py
    -- a package: what it imports, and the modules in it
    assert.equals(
      'Base base child',
      offered('pk/__init__.py', 'from .base import Base\n', 'top.py', 'from pk import |\n')
    )
    -- not the word that is typed
    assert.equals('util', offered('pu/util.py', 'x = 1\n', 'pu/__init__.py', 'from . import ut|\n'))
    assert.equals(
      'util',
      offered('pv/util.py', 'x = 1\n', 'pv/__init__.py', '', 'pv/side.py', 'from . import ut|\n')
    )

    -- modules of a package
    assert.equals(
      'base',
      offered('pk/deeper/x.py', 'x = 1\n', 'pk/child.py', 'from pk.b|\nbad = 1\n')
    )
    assert.equals('base deeper', offered('pk/child.py', 'import os, pk.|\nbad = 1\n'))
    assert.equals(
      'base child',
      (offered('pk/deeper/x.py', 'from ..|\nx = 1\n'):gsub(' deeper.*', ''))
    )
    assert.equals('', offered('pk/child.py', 'from json.|\nbad = 1\n'))
    -- files and folders next to a script
    vim.fn.mkdir(root .. '/sib')
    vim.fn.writefile({ '' }, root .. '/sib/x.css')
    assert.equals(
      'inner other x.css',
      offered('sib/other.d.ts', '', 'sib/inner/x.ts', '', 'sib/main.ts', "import a from './|';\n")
    )
    assert.equals('main', offered('sib/inner/x.ts', "const a = require('../ma|');\n"))
    assert.equals('', offered('sib/inner/x.ts', "const a = f('../ma|');\n"))
    assert.equals(
      'main',
      offered('sib/inner/x.ts', "const b = 1;\nimport a from '../ma|\nconst c = `${1}`;\n")
    )
    assert.equals('main', offered('sib/inner/x.ts', "const a = `${require('../ma|')}`;\n"))
    for _, text in ipairs({
      "// taken from '../ma|'",
      "/* from '../ma| */",
      "const a = `from '../ma|'`;",
      'const a = "from \'../ma|\'";',
    }) do
      assert.equals('', offered('sib/inner/x.ts', text .. '\n'))
    end

    vim.fn.writefile(
      { 'export function deep() {}', 'export type Deeper = string;' },
      root .. '/deep.ts'
    )
    vim.fn.writefile({ 'export const side = 1' }, root .. '/side.ts')
    local ts = "import './side';\nexport * from './deep';\nexport { orig, was as now } from './lib';\n"
      .. 'export default class Main { run() {} }\nexport class Base { load() {} }\nfunction hidden() {}\n'
    assert.equals(
      'Base Deeper deep now orig default',
      offered('tbase.ts', ts, 'tc.ts', "import { | } from './tbase';\nconst fake = 1;\n")
    )
    assert.equals(
      'Base Deeper deep now orig default',
      offered('tc.ts', "import {|} from './tbase';\nconst fake = 1;\n")
    )
    assert.equals(
      'deep default',
      offered('tc.tsx', "import {\n  de|\n} from './tbase';\nconst fake = <a/>;\n")
    )
    assert.equals(
      'deep default',
      offered('tc.ts', "import Main, {\n  Base,\n  type de|,\n} from './tbase';\nconst fake = 1;\n")
    )
    vim.fn.writefile(
      { 'function one() {}', 'module.exports = { one, two() {} };' },
      root .. '/cj.js'
    )
    assert.equals('one two', offered('tc.js', "import { | } from './cj';\nconst fake = 1;\n"))
    -- the default export
    vim.fn.writefile(
      { 'function one() {}', 'export {', '  two, one as default,', '};' },
      root .. '/named.js'
    )
    vim.fn.writefile(
      { "export * from './named';", "export { default as deal } from './named';" },
      root .. '/all.js'
    )
    assert.equals('default', offered('tc.js', "import { de| as fake } from './named';\n"))
    assert.equals('default', offered('tc.js', "export { de| as fake } from 'ext';\n"))
    assert.equals('deal', offered('tc.js', "import { de| as fake } from './all';\n"))
    assert.equals(
      'default',
      offered('tc.js', "const den = 1;\nexport { one as de| } from './named';\n")
    )
    assert.equals('', offered('tc.js', "const den = 1;\nimport { one as de| } from './named';\n"))
  end)

  it('answers LSP requests through the in-process server', function()
    local buf = open('b.lua')
    local params =
      { textDocument = { uri = vim.uri_from_bufnr(buf) }, position = { line = 3, character = 0 } }
    local res = vim.lsp.buf_request_sync(buf, 'textDocument/definition', params, 5000)
    local _, reply = next(res)
    assert.equals(vim.uri_from_fname(root .. '/a.lua'), reply.result[1].uri)
    assert.same({ line = 4, character = 9 }, reply.result[1].range.start)

    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    vim.lsp.buf.rename('Yell')
    assert(
      vim.wait(5000, function()
        return vim.api.nvim_buf_get_lines(buf, 3, 4, false)[1] == "Yell('y')"
      end),
      'rename was not applied'
    )
    local a = vim.fn.bufnr(root .. '/a.lua')
    assert.equals('function Yell(s)', vim.api.nvim_buf_get_lines(a, 4, 5, false)[1])
  end)

  it('drops the work of a cancelled request, but not that of a rename', function()
    local index, buf = require('nvim-treesitter-locals.index'), open('b.lua')
    local client = vim.lsp.get_clients({ bufnr = buf, name = 'ts-locals' })[1]
    local update, waiter, handled, ended = index.update, nil, {}, {}
    local group = vim.api.nvim_create_augroup('tsl_test', {})
    vim.api.nvim_create_autocmd('LspRequest', {
      group = group,
      callback = function(ev)
        if ev.data.request.type == 'complete' then
          ended[#ended + 1] = ev.data.request.method
        end
      end,
    })
    index.update = function(_, cb)
      waiter = cb
    end
    --- Cancel a request while it waits for the index, or when its reply is on the way.
    local function cancel(method, idx)
      local params = {
        textDocument = { uri = vim.uri_from_bufnr(buf) },
        position = { line = 3, character = 5 },
        query = 'shout',
        newName = 'Yell',
      }
      local id
      _, id = client:request(method, params, function(err)
        handled[#handled + 1] = { method, err, client.requests[id] } -- (over by now, as with any other server)
      end, buf)
      if not idx then
        client:cancel_request(id)
      end
      waiter(idx or setmetatable({}, {
        __index = function()
          error('it was cancelled')
        end,
      }))
      if idx then
        client:cancel_request(id)
      end
      client.rpc.notify('$/cancelRequest', { id = id }) -- once more
    end
    local idx = await(update, root)
    local ok, err = pcall(function()
      cancel('textDocument/completion')
      cancel('workspace/symbol')
      cancel('workspace/symbol', idx)
      cancel('textDocument/rename', idx)
    end)
    index.update = update
    vim.wait(5000, function()
      return #ended == 4
    end)
    vim.wait(20)
    vim.api.nvim_del_augroup_by_id(group)
    assert(ok, err)
    assert.same(
      { 'textDocument/completion', 'workspace/symbol', 'workspace/symbol', 'textDocument/rename' },
      ended
    )
    assert.same({ { 'textDocument/rename' } }, handled)
    assert.same({}, client.requests)
  end)

  it('answers type hierarchy requests, one level at a time', function()
    vim.fn.writefile(
      { 'from sub import Sub', '# a comment', 'class Leaf(Sub):', '    pass' },
      root .. '/leaf.py'
    )
    local buf = open('base.py')
    local client = assert(vim.lsp.get_clients({ bufnr = buf, name = 'ts-locals' })[1])
    fake_server('other', {}) -- one that knows nothing of types does not silence us
    local function ask(method, params)
      assert.is_true(client:supports_method('textDocument/prepareTypeHierarchy'))
      local res = assert(client:request_sync(method, params, 5000, buf))
      assert.is_nil(res.err)
      local out = {}
      for _, item in ipairs(res.result) do
        if item.selectionRange then
          assert.same(item.selectionRange.start, item.range.start)
        end
        local start = item.range.start
        out[#out + 1] = ('%s:%d:%d'):format(vim.fs.basename(item.uri), start.line, start.character)
      end
      table.sort(out)
      return table.concat(out, ' '), res.result[1]
    end
    local at =
      { textDocument = { uri = vim.uri_from_bufnr(buf) }, position = { line = 0, character = 7 } }
    local found, item = ask('textDocument/prepareTypeHierarchy', at)
    assert.equals('base.py:0:6', found)
    assert.equals('Base', item.name)
    found, item = ask('typeHierarchy/subtypes', { item = item })
    assert.equals('sub.py:1:6', found)
    assert.equals('leaf.py:2:6', (ask('typeHierarchy/subtypes', { item = item })))
    assert.equals('base.py:0:6', (ask('typeHierarchy/supertypes', { item = item })))
    assert.equals('leaf.py:2:6 sub.py:1:6', (ask('textDocument/implementation', at)))
  end)
end)

describe('imports', function()
  after_each(function()
    vim.cmd('silent! %bwipeout!')
    vim.fn.delete(root, 'rf')
  end)

  for _, case in ipairs(IMPORTS) do
    local name, files, file, row, col, op, expected = unpack(case)
    it(name, function()
      project(files)
      local buf = open(file)
      if op == 'rename' then
        local err, locs = await(symbols.rename, buf, { row, col }, 'zz')
        assert.is_nil(err)
        return assert.equals(expected, fmt(locs))
      end
      assert.equals(expected, fmt(await(symbols[op], buf, { row, col })))
    end)
  end

  -- files, the one the cursor is in, and by the text around the cursor (`|`) where that leads
  for lang, case in pairs({
    c = {
      {
        ['user.h'] = 'typedef struct user { int id; struct pet *pet; } User;\nstruct pet { int age; };\nUser *load(int id);\n',
        ['a.c'] = '#include "user.h"\n#include <stdio.h>\nint main(void) {\n  const User *u = load(1); struct pet pets[3]; FILE *f; int n;\n  u->pet; pets; f; n; (void)u;\n  User (*cb)(int);\n}\n',
      },
      'a.c',
      {
        ['(void)|u'] = 'user.h:0:49',
        ['; |pets;'] = 'user.h:1:7',
        ['u->|pet'] = 'user.h:1:7',
        ['= |load'] = 'user.h:0:49',
        ['const |User'] = 'user.h:0:49',
        ['; |f;'] = '',
        ['; |n;'] = '',
        ['(*|cb'] = '',
      },
    },
    cpp = {
      {
        ['user.hpp'] = 'namespace app {\nclass Pet {};\nclass User { public: User(int); Pet *pet; auto best() const -> Pet; };\n}\ntypedef struct Box {\n  int n;\n} Box;\nstruct stat {};\nint stat(int);\n',
        ['a.cpp'] = '#include "user.hpp"\n#include <vector>\nUser *make();\nvoid f(const std::vector<app::User> &us, app::User &v) {\n  auto a = app::User(1); auto b = new app::User(1); auto c = make(); auto &d = v;\n'
          .. '  a; b; c; d; us; v.pet; v.best(); for (auto e : us) e; Box box; auto g = stat(1); g;\n}\n',
      },
      'a.cpp',
      {
        ['  |a;'] = 'user.hpp:2:6',
        [' |b;'] = 'user.hpp:2:6',
        [' |c;'] = '',
        [' |d;'] = 'user.hpp:2:6',
        [' |us;'] = 'user.hpp:2:6',
        ['v.|pet'] = 'user.hpp:1:6',
        ['v.|best'] = 'user.hpp:1:6',
        [') |e;'] = '',
        ['Box |box'] = 'user.hpp:4:15',
        ['; |g;'] = '',
      },
    },
    go = {
      {
        ['go.mod'] = 'module x\n',
        ['pets/pets.go'] = 'package pets\ntype Pet struct{ Owner *Person }\ntype Person struct{}\n',
        ['b.go'] = 'package main\nimport "x/pets"\ntype User struct{ Pet pets.Pet }\n',
        ['a.go'] = 'package main\nimport "x/pets"\nvar all map[string][]*User\nfunc get() (*User, error) { return nil, nil }\nfunc f(p *pets.Pet, u User) {\n'
          .. '  a, b := &User{}, pets.Pet{}\n  c, err := get()\n  d := a\n  use(a, b, c, d, err, p, all, u.Pet, u.Pet.Owner)\n  all["a"][0].Pet.F(k["a"].Pet, (*p).Owner, x.(User).Pet)\n}\nvar k map[pets.Pet]User\n',
      },
      'a.go',
      {
        ['use(|a'] = 'b.go:2:5',
        [', |b,'] = 'pets.go:1:5',
        [', |c,'] = '',
        [', |d,'] = 'b.go:2:5',
        [', |p,'] = 'pets.go:1:5',
        [', |all,'] = 'b.go:2:5',
        ['= |get'] = 'b.go:2:5',
        ['u.|Pet,'] = 'pets.go:1:5',
        ['Pet.|Owner'] = 'pets.go:2:5',
        ['[0].|Pet'] = 'pets.go:1:5',
        ['k["a"].|Pet'] = '',
        ['(*p).|Owner'] = 'pets.go:2:5',
        ['x.(User).|Pet'] = 'pets.go:1:5',
        ['&|User'] = 'b.go:2:5',
      },
    },
    java = {
      {
        ['m/User.java'] = 'package m;\npublic class User { public Pet pet; }\n',
        ['m/Pet.java'] = 'package m;\npublic class Pet {}\n',
        ['A.java'] = 'import m.User;\nimport m.Pet;\nimport java.util.*;\nclass A {\n  private Map<String, List<User>> all; Pet[] pets;\n  Optional<User> find(User u, Pet... rest) {\n'
          .. '    var a = new User(); var b = find(a); String s;\n    use(all, a, b, s, rest, u.pet, this.pets);\n    return find(a);\n  }\n}\n',
      },
      'A.java',
      {
        ['use(|all'] = 'User.java:1:13',
        [', |a,'] = 'User.java:1:13',
        [', |b,'] = '',
        [', |s,'] = '',
        [', |rest'] = 'Pet.java:1:13',
        ['u.|pet'] = 'Pet.java:1:13',
        ['this.|pets'] = 'Pet.java:1:13',
        ['return |find'] = 'User.java:1:13',
      },
    },
    javascript = {
      {
        ['m.js'] = 'export class User {}\nexport class Pet {}\n',
        ['a.js'] = "import { User as U, Pet } from './m';\nclass A {\n  constructor() { this.user = new U(); this.any = make(); this.any = new U(); this.late = null; }\n  go() { this.late = new Pet(); return [this.user, this.any, this.late]; }\n}\n"
          .. 'let x; x = new Pet(); f(x);\nlet y = new Pet(); y = g(); f(y);\n',
      },
      'a.js',
      {
        ['[this.|user'] = 'm.js:0:13',
        [', this.|any'] = '',
        [', this.|late'] = 'm.js:1:13',
        ['f(|x'] = 'm.js:1:13',
        ['f(|y'] = '',
      },
    },
    python = {
      {
        ['m.py'] = 'class User:\n    def __init__(self, pet: "Pet"): self.pet = pet\nclass Pet: pass\ndef make() -> User: pass\nconf = load()\n',
        ['a.py'] = 'import m\nfrom typing import Optional, Annotated, Literal, Callable, TypeVar\nfrom m import User, Pet, make, conf\nfrom lib import Lib\nT = TypeVar("T")\n'
          .. 'def f(a: Optional[User], b: "User | list[Pet]", c: m.Pet | None, d: Annotated[Pet, User], e: Literal["User"], g: Callable[[User], int], h: list["User"], i: Lib, j: dict[Pet, User], k: T):\n'
          .. '    p = m.User(1); q = make(); r = a; s = User(1); s = Pet(); t = User(1); t = make()\n'
          .. '    return a, b, c, d, e, g, h, i, j, k, p, q, r, s, t, a.pet, q.pet, conf.pet, make\n\ndef g(u):\n    u = User(1)\n    return u, u.pet\n',
      },
      'a.py',
      {
        ['return |a'] = 'm.py:0:6',
        [', |b, c, d, e, g'] = 'm.py:0:6 m.py:2:6',
        [', |c, d'] = 'm.py:2:6',
        [', |d, e'] = 'm.py:2:6',
        [', |e, g'] = '',
        [', |g, h'] = '',
        [', |h, i'] = 'm.py:0:6',
        [', |i, j'] = '',
        [', |j, k'] = 'm.py:0:6 m.py:2:6',
        [', |k, p'] = '',
        [', |p, q'] = 'm.py:0:6',
        [', |q, r'] = '',
        [', |r, s'] = 'm.py:0:6',
        [', |s, t'] = 'm.py:0:6 m.py:2:6',
        [', |t, a'] = '',
        ['a.|pet'] = 'm.py:2:6',
        ['q.|pet'] = '',
        ['conf.|pet'] = '',
        ['return |u'] = '',
        ['|def g'] = '',
        [', |make\n'] = 'm.py:0:6',
      },
    },
    rust = {
      {
        ['src/user.rs'] = 'pub struct User { pub pet: Option<Box<Pet>> }\npub struct Pet;\nimpl User {\n  pub fn new() -> Self { User { pet: None } }\n  pub fn load() -> Result<User, String> { todo!() }\n  pub fn me(&self) -> &Self { self }\n  pub fn pet(&mut self) -> &mut Self { self }\n}\n',
        ['src/main.rs'] = 'mod user;\nuse user::{User, Pet};\nfn f<T>(us: &mut Vec<User>, t: T, mut p: Pet) {\n  let a = User::new(); let b = User::load(); let c = &User { pet: None }; let d: &[Pet] = x();\n'
          .. '  g(us, t, p, a, b, c, d, a.pet);\n}\nimpl User { fn it(&self) -> &Self { self } }\nfn h(u: User) { u.me(); u.pet(); u.me().pet; x().me(); u.x().me; }\n',
      },
      'src/main.rs',
      {
        ['g(|us'] = 'user.rs:0:11',
        [', |t,'] = '',
        [', |p,'] = 'user.rs:1:11',
        [', |a,'] = 'user.rs:0:11',
        [', |b,'] = '',
        [', |c,'] = 'user.rs:0:11',
        [', |d,'] = 'user.rs:1:11',
        ['a.|pet'] = 'user.rs:1:11',
        ['u.|me'] = 'user.rs:0:11',
        ['u.|pet('] = 'user.rs:0:11',
        ['u.me().|pet'] = 'user.rs:1:11',
        ['x().|me('] = '',
        ['x().|me;'] = '',
        ['&|Self'] = 'user.rs:0:11',
      },
    },
    typescript = {
      {
        ['m.ts'] = 'export interface Pet { owner: User | null }\nexport class User { pets: Pet[] = []; }\nexport type Id = string;\nexport interface Run {}\nexport const Run = () => 1;\n',
        ['a.ts'] = "import { Pet, User, Run } from './m';\nimport * as m from './m';\nclass A<T> {\n  constructor(private user: m.User, private any: T) {}\n  go(p?: Pet, ...ps: Array<Pet>): Promise<User> {\n"
          .. '    const n = new m.User(); const k: keyof User = 1; const f = (x: Pet): User => x; const { pets }: User = n;\n'
          .. '    use(p, ps, n, k, pets, this.user, this.any, n.pets, p.owner);\n    f(1); return this.go();\n  }\n}\nconst r = Run(); r;\nfunction g(q = new User()) { q }\n',
      },
      'a.ts',
      {
        ['use(|p'] = 'm.ts:0:17',
        [', |ps'] = 'm.ts:0:17',
        [', |n,'] = 'm.ts:1:13',
        [', |k,'] = '',
        [', |pets'] = '',
        ['this.|user'] = 'm.ts:1:13',
        ['this.|any'] = '',
        ['n.|pets'] = 'm.ts:0:17',
        ['p.|owner'] = 'm.ts:1:13',
        [' |f(1'] = 'm.ts:1:13',
        ['this.|go'] = 'm.ts:1:13',
        ['; |r;'] = '',
        ['{ |q }'] = 'm.ts:1:13',
      },
    },
    zig = {
      {
        ['Timer.zig'] = 'const Self = @This();\nat: u64,\npub fn init() Self { return .{ .at = 0 }; }\n',
        ['m.zig'] = 'pub const User = struct {\n  pet: ?*const Pet,\n  pub fn init() !*User { return error.No; }\n};\npub const Pet = struct { a: u8 };\npub const Clock = @import("Timer.zig");\nconst N = 3;\n',
        ['a.zig'] = 'const m = @import("m.zig");\nconst Timer = @import("Timer.zig");\nconst User = m.User;\nfn f(us: []const User, t: *Timer, p: m.Pet, n: u8, k: *m.Clock) !User {\n'
          .. '  const a = try User.init();\n  var b = m.Pet{ .a = 1 };\n  const c = make();\n  g(us, t, p, n, a, b, c, a.pet, k);\n  return f();\n}\n',
      },
      'a.zig',
      {
        ['g(|us'] = 'm.zig:0:10',
        [', |t,'] = 'Timer.zig:0:0',
        [', |p,'] = 'm.zig:4:10',
        [', |n,'] = '',
        [', |a,'] = 'm.zig:0:10',
        [', |b,'] = 'm.zig:4:10',
        [', |c,'] = '',
        ['a.|pet'] = 'm.zig:4:10',
        [', |k)'] = 'Timer.zig:0:0',
        ['return |f'] = 'm.zig:0:10',
      },
    },
  }) do
    it(lang .. ': goes to the type the code names, and nowhere without one', function()
      local files, file, expected = unpack(case)
      project(files)
      local buf, got = open(file), {}
      for at in pairs(expected) do
        local before, after = at:match('^(.-)|(.*)$')
        local to = files[file]:find(before .. after, 1, true) + #before
        local _, row = files[file]:sub(1, to - 1):gsub('\n', '')
        got[at] = fmt(
          await(symbols.type_definition, buf, { row, #files[file]:sub(1, to - 1):match('[^\n]*$') })
        )
      end
      assert.same(expected, got)
    end)
  end

  it('still finds the function in an object literal with a type for a call of it', function()
    project({
      ['a.ts'] = 'type F = (n: number) => void;\ninterface C { cb: F }\nconst c: C = { cb(size) {} };\nfunction go() { c.cb(1); }\n',
    })
    local buf = open('a.ts')
    assert.same(
      { 'a.ts:2:15' },
      vim.tbl_map(function(call)
        return fmt({ call.item })
      end, (await(symbols.outgoing_calls, buf, { 3, 9 })))
    )
    assert.equals(
      'cb(size)',
      await(require('nvim-treesitter-locals.signature').signature, buf, { 3, 21 }).label
    )
  end)

  it('highlights in the buffer what references lists there', function()
    --- Highlights at a position of `file`, before there is an index and with one.
    local function highlights(files, file, row, col)
      project(files)
      local buf = open(file)
      local before = fmt(symbols.highlights(buf, { row, col }))
      await(symbols.references, buf, { row, col })
      return { before, fmt(symbols.highlights(buf, { row, col })) }
    end
    -- the class is in another file: before the index is there, the uses that are certain
    assert.same(
      { 'f.cpp:1:24', 'f.cpp:1:24 f.cpp:2:29' },
      highlights({
        ['f.h'] = 'struct Foo { int x_; int get(); void set(int); };\n',
        ['f.cpp'] = '#include "f.h"\nint Foo::get() { return x_; }\nvoid Foo::set(int v) { this->x_ = v; }\n',
      }, 'f.cpp', 1, 24)
    )
    assert.same(
      { 'main.rs:2:18 main.rs:4:2 main.rs:5:8', 'main.rs:2:18 main.rs:4:2 main.rs:5:8' },
      highlights({
        ['src/util.rs'] = 'pub fn helper(n: i32) {}\n',
        ['src/main.rs'] = 'mod util;\nuse crate::util;\nuse crate::util::{helper};\nfn main() {\n  helper(2);\n  util::helper(3);\n}\n',
      }, 'src/main.rs', 4, 2)
    )
    -- another class is left out, a value of unknown type is not
    local own = 'a.py:1:23 a.py:1:8 a.py:5:12 a.py:6:6'
    assert.same(
      { own, own },
      highlights({
        ['a.py'] = 'class A:\n    def go(self): self.go()\nclass B:\n    def go(self): self.go()\ndef f(x):\n    x and x.go()\n    x.go()\n',
      }, 'a.py', 1, 8)
    )
  end)

  it('lists what imports the file, and nothing that only looks like it', function()
    local function importers(files, file)
      project(files)
      return fmt(await(symbols.importers, open(file)))
    end
    local py = {
      ['pkg/__init__.py'] = 'def shape(): pass\n',
      ['pkg/util.py'] = '',
      ['pkg/shape.py'] = '',
      ['pkg/json.py'] = '',
      ['pkg/a.py'] = 'import json\nfrom . import util, shape\n',
      ['pkg/sub/b.py'] = 'from ..util import x, y\nfrom .. import util\n',
      ['main.py'] = 'import json, os, pkg.util\nfrom pkg import util as u\nfrom pkg.shape import z\n',
    }
    local java = {
      ['src/p/A.java'] = 'package p;\nclass A { B b; p.B c; }\n',
      ['src/p/B.java'] = 'package p;\npublic class B { public static int N; public static class In {} }\n',
      ['src/q/C.java'] = 'package q;\nimport p.B;\nimport p.*;\nimport static p.B.N;\nimport java.util.List;\nclass C {}\n',
      ['src/q/D.java'] = 'package q;\nimport p.A;\nimport p.B.In;\nclass D {}\n',
    }
    local go = {
      ['go.mod'] = 'module example.com/top\n',
      ['top.go'] = 'package top\n',
      ['geo/a.go'] = 'package geo\n',
      ['geo/a_test.go'] = 'package geo_test\nimport "example.com/top/geo"\n',
      ['cmd/main.go'] = 'package main\nimport (\n\t"fmt"\n\tg "example.com/top/geo"\n\t"example.com/top"\n\t"other.com/geo"\n\t_ "example.com/top/geo"\n)\n',
    }
    local rust = {
      ['Cargo.toml'] = '[package]\nname = "my-app"\n',
      ['src/lib.rs'] = 'pub mod geo;\nmod log;\nuse geo::Shape;\n',
      ['src/geo.rs'] = 'pub struct Shape;\nmod tests { use super::*; }\n',
      ['src/log.rs'] = 'use crate::geo::{self, Shape};\nuse crate::Top;\nmod tests { use super::*; }\n',
      ['src/index.rs'] = '',
      ['src/x.rs'] = 'use log::info;\nuse crate::{geo, log};\nuse super::Top;\n',
      ['tests/t.rs'] = 'use my_app::geo::Shape;\nuse my_app::Top;\n',
    }
    local ts = {
      ['tsconfig.json'] = '{ "compilerOptions": { "paths": { "#ui": ["./ui/index.ts"] } } }',
      ['package.json'] = '{ "name": "root" }',
      ['ui/package.json'] = '{ "name": "@me/kit", "main": "index.ts" }',
      ['ui/index.ts'] = "export * from './b';\n",
      ['ui/b.ts'] = "import { c } from '.';\nexport const b = 1;\n",
      ['react.ts'] = 'export const r = 1;\n',
      ['app.tsx'] = "import R from 'react';\nimport { b } from './ui';\nimport u from '#ui';\nimport k from '@me/kit';\nconst l = require('./ui/b');\nconst m = import('./ui/index.js');\n",
    }
    local lua = {
      ['lua/a/init.lua'] = 'return {}\n',
      ['lua/a/socket.lua'] = 'return {}\n',
      ['lua/a/b.lua'] = "local s = require('socket')\nlocal t = require('a.socket').x\npcall(require, 'a')\n",
      ['init.lua'] = "require('a').setup()\nrequire('a.init')\nlocal a = require('a').socket\n",
    }
    local c = {
      ['include/lib/s.h'] = '',
      ['src/string.h'] = '',
      ['src/s.h'] = '',
      ['src/a.c'] = '#include <string.h>\n#include <lib/s.h>\n#include "s.h"\n#include "string.h"\n',
    }
    for _, case in ipairs({
      { py, 'pkg/util.py', 'a.py:1:14 b.py:0:5 b.py:1:15 main.py:0:17 main.py:1:24' },
      { py, 'pkg/shape.py', 'main.py:2:5' },
      { py, 'pkg/json.py', '' },
      { py, 'pkg/__init__.py', 'a.py:1:5 b.py:1:5 main.py:0:17 main.py:1:5' },
      { java, 'src/p/B.java', 'C.java:1:7 C.java:2:7 C.java:3:14 D.java:2:7' },
      { go, 'geo/a.go', 'a_test.go:1:8 main.go:3:4 main.go:6:4' },
      { go, 'top.go', 'main.go:4:2' },
      { rust, 'src/geo.rs', 'lib.rs:0:8 lib.rs:2:4 log.rs:0:4 t.rs:0:4 x.rs:1:12' },
      { rust, 'src/log.rs', 'lib.rs:1:4 x.rs:1:17' },
      { rust, 'src/lib.rs', 'log.rs:1:4 t.rs:1:4 x.rs:2:4' },
      { ts, 'ui/index.ts', 'app.tsx:1:18 app.tsx:2:14 app.tsx:3:14 app.tsx:5:17 b.ts:0:18' },
      { ts, 'ui/b.ts', 'app.tsx:4:18 index.ts:0:14' },
      { ts, 'react.ts', '' },
      { lua, 'lua/a/socket.lua', 'b.lua:1:19' },
      { lua, 'lua/a/init.lua', 'b.lua:2:16 init.lua:0:9 init.lua:1:9 init.lua:2:19' },
      { c, 'include/lib/s.h', 'a.c:1:9' },
      { c, 'src/s.h', 'a.c:2:9' },
      { c, 'src/string.h', 'a.c:3:9' },
      {
        {
          ['l.zig'] = '',
          ['m.zig'] = 'const l = @import("l.zig");\nconst std = @import("std");\nconst T = l.T;\n',
        },
        'l.zig',
        'm.zig:0:19',
      },
    }) do
      assert.equals(case[2] .. ': ' .. case[3], case[2] .. ': ' .. importers(case[1], case[2]))
    end
    project(go)
    assert.equals(
      'a_test.go:1:8 main.go:3:4 main.go:6:4',
      fmt(await(symbols.references, open('cmd/main.go'), { 3, 12 }))
    )
  end)

  it(
    'lists importers with a key and at the path of an import, and says why there are none',
    function()
      local list = require('nvim-treesitter-locals.navigation').list_importers
      local told, notify = nil, vim.notify
      vim.notify = function(msg)
        told = msg:match(': (.*)')
      end
      local function run(file)
        told = nil
        list(open(file))
        vim.wait(2000, function()
          return told ~= nil
            or vim.fn.getqflist({ title = 0 }).title == 'Importers'
            or vim.fs.basename(vim.api.nvim_buf_get_name(0)) ~= file
        end)
        return told
      end
      project({
        ['a.lua'] = '',
        ['b.lua'] = "require('a')\n",
        ['c.lua'] = "require('a')\nrequire('b')\n",
      })
      assert.is_truthy(run('c.lua'):find('^nothing imports .*c%.lua$'))
      run('b.lua')
      assert.equals('c.lua', vim.fs.basename(vim.api.nvim_buf_get_name(0)))
      assert.same({ 2, 9 }, vim.api.nvim_win_get_cursor(0))
      assert.equals('b.lua:0:9 c.lua:0:9', fmt(await(symbols.references, open('c.lua'), { 0, 10 })))
      run('a.lua')
      assert.equals(2, #vim.fn.getqflist())
      require('nvim-treesitter-locals').setup({})
      assert.equals('listing importers needs `cross_file` and a project', run('b.lua'))
      vim.notify = notify
    end
  )

  it('goes to the body when nothing implements the symbol', function()
    local function implementation(files, file, row, col)
      project(files)
      return fmt(await(symbols.implementation, open(file), { row, col }))
    end
    local c = {
      ['a.h'] = 'int len(int n);\nint gone(void);\n',
      ['a.c'] = '#include "a.h"\nint len(int n) { return n; }\n',
    }
    assert.equals('a.c:1:4', implementation(c, 'a.h', 0, 4))
    assert.equals('', implementation(c, 'a.h', 1, 4)) -- defined nowhere
    assert.equals(
      'a.cpp:1:7',
      implementation({
        ['a.hpp'] = 'struct A { int legs() const; };\n',
        ['a.cpp'] = '#include "a.hpp"\nint A::legs() const { return 4; }\n',
      }, 'a.hpp', 0, 15)
    )
    local py = {
      ['a.py'] = 'class A:\n    def m(self): pass\nclass B(A):\n    def m(self): pass\n',
      ['b.py'] = 'from a import B\nfrom lib import C\n',
    }
    assert.equals('a.py:3:8', implementation(py, 'a.py', 3, 8))
    assert.equals('a.py:2:6', implementation(py, 'b.py', 0, 14))
    assert.equals('', implementation(py, 'b.py', 1, 16)) -- of a library
  end)

  it(
    'offers the method of an interface or trait as well, in a call through a variable, or it alone where the type tells (Java)',
    function()
      for file, case in pairs({
        ['S.java'] = {
          'interface S { int m(); }\nclass C implements S { public int m() { return this.m(); } }\nclass M { void f(S s) { s.m(); } }\n',
          { 2, 26 },
          'S.java:0:18',
          { 1, 52 },
          'S.java:1:34',
        },
        ['s.go'] = {
          'package s\ntype S interface { M() }\ntype C struct{}\nfunc (c C) M() {}\nfunc f(s S) { s.M() }\n',
          { 4, 16 },
          's.go:1:19 s.go:3:11',
        },
        ['src/lib.rs'] = {
          'trait S { fn m(&self); }\nstruct C;\nimpl S for C { fn m(&self) { self.m() } }\nfn f(s: &dyn S) { s.m(); }\n',
          { 3, 20 },
          'lib.rs:0:13 lib.rs:2:18',
          { 2, 34 },
          'lib.rs:2:18',
        },
      }) do
        project({ [file] = case[1] })
        assert.equals(case[3], fmt(await(symbols.definition, open(file), case[2])))
        assert.equals(case[5], case[4] and fmt(await(symbols.definition, open(file), case[4])))
      end
    end
  )

  it(
    'goes from `Self` in Rust to the type or trait around it, and renames nothing there',
    function()
      project({
        ['src/lib.rs'] = 'mod p;\ntrait T { fn t() -> Self; }\nimpl<X> T for p::P<X> { fn t() -> Self { dbg!(Self::new()) } }\nstruct N { next: Box<Self> }\n',
        ['src/p.rs'] = 'pub struct P<X>(X);\n',
      })
      local buf = open('src/lib.rs')
      local function go(op, row, col)
        return fmt(await(symbols[op], buf, { row, col }))
      end
      assert.same({ 'lib.rs:1:6', 'p.rs:0:11', 'p.rs:0:11', 'lib.rs:3:7', 'lib.rs:2:0', '' }, {
        go('definition', 1, 20),
        go('definition', 2, 34),
        go('definition', 2, 46),
        go('definition', 3, 21),
        go('implementation', 1, 20),
        go('references', 2, 34),
      })
      assert.is_nil(symbols.prepare_rename(buf, { 2, 34 }))
      assert.is_string((await(symbols.rename, buf, { 2, 34 }, 'Q')))
      project({ ['a.rs'] = 'struct A(i32);\nimpl A { fn new() -> Self { Self(1) } }\n' })
      await(require('nvim-treesitter-locals.signature').signature, open('a.rs'), { 1, 34 }) -- (raised an error)
      project({
        ['a.rs'] = 'cfg_a! {\n  struct B;\n  impl B { fn new() -> Self { let b = B::new(); b } }\n}\n',
      })
      buf = open('a.rs')
      assert.same(
        { 'a.rs:1:9', 'a.rs:1:9' },
        { go('definition', 2, 24), go('type_definition', 2, 48) }
      )
    end
  )

  it('shows the comment above the prototype on hover when the body has none (C and C++)', function()
    project({
      ['a.h'] = '/* Opens\n   it. */\nint open_it(int fd);\n// Shuts.\nint shut(int fd);\nint one; // one\nint bare(int fd);\n',
      ['a.c'] = '#include "a.h"\nint open_it(int fd) { return shut(fd); }\n// Body.\nint shut(int fd) { return bare(fd); }\nint bare(int fd) { return fd; }\n',
      ['other.c'] = 'int bare(int fd);\n// Of another program.\nint open_it(int fd);\n',
      ['d.hpp'] = 'struct D {\n  /// Barks.\n  void bark() const;\n  /// One.\n  void run(int a);\n  /// Two.\n  void run(int a, int b);\n  /// Text.\n  void run(char *a);\n};\n',
      ['d.cpp'] = '#include "d.hpp"\nvoid D::bark() const {}\nvoid D::run(int a) {}\nvoid D::run(int a, int b) {}\n',
    })
    for _, case in ipairs({
      { 'a.h', 2, 4, '/* Opens|   it. */|int open_it(int fd) { return shut(fd); }' },
      { 'a.c', 1, 4, '/* Opens|   it. */|int open_it(int fd) { return shut(fd); }' },
      { 'a.c', 1, 29, '// Body.|int shut(int fd) { return bare(fd); }' },
      { 'a.c', 3, 26, 'int bare(int fd) { return fd; }' },
      { 'd.hpp', 2, 7, '  /// Barks.|void D::bark() const {}' },
      { 'd.cpp', 3, 8, '  /// Two.|void D::run(int a, int b) {}' },
      { 'd.cpp', 2, 8, 'void D::run(int a) {}' }, -- which prototype is not known
    }) do
      assert.equals(
        case[4],
        table.concat(await(symbols.hover, open(case[1]), { case[2], case[3] }).lines, '|')
      )
    end
  end)

  it('documents the completion item one came from, or nothing once the text has changed', function()
    project({
      ['a.lua'] = 'local M = {}\n-- Of a.\nfunction M.get(x) end\nfunction M.set() end\nreturn M\n',
      ['b.lua'] = 'local M = {}\n-- Of b.\nfunction M.get(y) end\nreturn M\n',
      ['u.lua'] = "local a = require('a')\nlocal b = require('b')\n-- Own.\nlocal function getter() end\n\nlocal function getter2() end\n",
      ['a.h'] = '// Opens.\nint open_it(int fd);\nint shut(int fd);\n',
      ['a.c'] = '#include "a.h"\nint open_it(int fd) { return fd; }\n',
      ['m.c'] = '#include "a.h"\nint main() {\n\n}\n',
      ['C.java'] = 'class C {\n  /** Runs. */\n  void run() {}\n  void go() {\n\n  }\n}\nclass D {\n  void run(int a) {}\n}\n',
    })
    require('nvim-treesitter-locals').setup({ cross_file = true, lsp = true })
    local buf
    local function ask(method, params)
      local replies = assert(vim.lsp.buf_request_sync(buf, method, params, 5000))
      return select(2, next(replies)).result
    end
    --- The item `label` for `text` in line `row`.
    local function item(name, row, text, label)
      buf = vim.endswith(vim.api.nvim_buf_get_name(0), '/' .. name) and buf or open(name)
      vim.api.nvim_buf_set_lines(buf, row, row + 1, false, { text })
      local params = {
        textDocument = { uri = vim.uri_from_bufnr(buf) },
        position = { line = row, character = #text },
      }
      return assert(
        vim.iter(ask('textDocument/completion', params).items):find(function(i)
          return i.label == label
        end),
        label
      )
    end
    local function doc(it)
      local value = vim.tbl_get(ask('completionItem/resolve', it) or {}, 'documentation', 'value')
      return value and value:gsub('^```%w+\n', ''):gsub('\n```', ''):gsub('\n\n%*[^*]*/', '\n\n*')
    end
    local function at(...)
      return (doc(item(...)))
    end
    assert.equals('-- Of a.\nfunction M.get(x) end\n\n*a.lua:3*', at('u.lua', 4, 'a.g', 'get'))
    assert.equals('-- Of b.\nfunction M.get(y) end\n\n*b.lua:3*', at('u.lua', 4, 'b.g', 'get'))
    assert.equals(
      '// Opens.\nint open_it(int fd) { return fd; }\n\n*a.c:2*',
      at('m.c', 2, '  op', 'open_it')
    )
    assert.equals('  /** Runs. */\n  void run() {}', at('C.java', 4, '    this.r', 'run'))
    assert.is_nil(at('u.lua', 4, 'fo', 'for'))

    local own = item('u.lua', 4, 'get', 'getter')
    vim.api.nvim_buf_set_lines(buf, 4, 5, false, { 'getter()' }) -- as the client puts it in
    assert.equals('-- Own.\nlocal function getter() end', doc(own))
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { '' })
    assert.is_nil(doc(own))
    vim.cmd.undo()
    local other = item('u.lua', 4, 'a.g', 'get')
    vim.fn.writefile(
      { 'local M = {}', '-- New.', 'function M.set() end', 'function M.get() end', 'return M' },
      root .. '/a.lua'
    )
    assert.is_nil(doc(other))
    local prototype = item('m.c', 2, '  op', 'open_it')
    vim.fn.writefile({ '// Shuts.', 'int shut(int fd);', 'int open_it(int fd);' }, root .. '/a.h')
    assert.equals('int open_it(int fd) { return fd; }\n\n*a.c:2*', doc(prototype))
  end)

  it('shows the declaration on hover below a comment of any length', function()
    local doc = ('/// Line.\n'):rep(20)
    project({ ['a.rs'] = doc .. '#[inline]\nfn f() {\n' .. ('  g();\n'):rep(20) .. '}\n' })
    local lines = await(symbols.hover, open('a.rs'), { 21, 3 }).lines
    assert.equals(
      doc .. '#[inline]\nfn f() {\n' .. ('  g();\n'):rep(14) .. '…',
      table.concat(lines, '\n')
    )
    for _, case in ipairs({
      { 'a.lua', ('-- Line.\n'):rep(20), 'local function f() end', 15 },
      { 'a.lua', '--[=[\n' .. (']] Line.\n'):rep(18) .. ']=]\n', 'local function f() end', 15 },
      { 'a.py', ('# Line.\n'):rep(20), 'def f(): pass', 4 },
    }) do
      project({ [case[1]] = case[2] .. case[3] .. '\n' })
      assert.equals(
        case[2] .. case[3],
        table.concat(await(symbols.hover, open(case[1]), { 20, case[4] }).lines, '\n')
      )
    end
    -- other names above are no comment
    project({ ['a.go'] = 'package a\nconst (\n' .. ('\t_ = 0\n'):rep(30) .. '\tC = 1\n)\n' })
    assert.equals(17, #await(symbols.hover, open('a.go'), { 32, 1 }).lines)
  end)

  it('goes from an interface of Go to the types that have methods of all its names', function()
    project({
      ['go.mod'] = 'module ex.com/m\n',
      ['shape/shape.go'] = 'package shape\nimport "ex.com/m/named"; type Shape interface {\n\tnamed.Named\n\tArea(scale, by int) int\n}\n'
        .. 'type Closer interface { io.Closer; Name() string }\ntype Any interface{}\ntype Num interface { ~int; Name() string }\ntype Box struct { Shape int }\n',
      ['named/named.go'] = 'package named\ntype Named interface { Name() string }\ntype Box struct { Named int }\n',
      ['sq/sq.go'] = 'package sq\ntype base struct{}\nfunc (base) Name() string { return "" }\n'
        .. 'type Sq struct{ *base }\nfunc (s *Sq) Area(a int, f func(x, y int)) int { return 1 }\n'
        .. 'type Tri struct{ base }\nfunc (t Tri) Area(a int) int { return 1 }\n'
        .. 'type Half struct{}\nfunc (h Half) Area(a, b int) int { return 1 }\ntype Odd struct { *shape /* x */ .Sq }\n',
      ['conn/conn.go'] = 'package conn\ntype Reader interface { Read(p int) }\ntype Conn interface {\n\tReader\n\tClose()\n}\ntype Wrap struct { Conn }\n'
        .. 'type Own struct{}\nfunc (Own) Read(p int) {}\nfunc (Own) Close() {}\ntype Do interface { Do(a int) (r *R, err error) }\n'
        .. 'type R struct{}\nfunc (R) Do(b int) (*R, error) { return nil, nil }\ntype No struct{}\nfunc (No) Do(b int) []int { return nil }\nfunc f(x any) { _ = x.Reader }\n',
      ['main.go'] = 'package main\nimport (\n\t"ex.com/m/shape"\n\t"ex.com/m/sq"\n)\nvar s shape.Shape\ntype Big struct{ sq.Sq }\n'
        .. 'func f(t sq.Tri) { t.Area(1) }\n',
    })
    local function implementation(file, row, col)
      return fmt(await(symbols.implementation, open(file), { row, col }))
    end
    assert.equals('main.go:6:5 sq.go:3:5', implementation('shape/shape.go', 1, 32))
    assert.equals('main.go:6:5 sq.go:3:5', implementation('main.go', 5, 12))
    assert.equals('conn.go:6:5 conn.go:7:5', implementation('conn/conn.go', 2, 5)) -- `Wrap` has what `Conn` embeds
    assert.equals('conn.go:8:11', implementation('conn/conn.go', 1, 24))
    assert.equals('conn.go:11:5', implementation('conn/conn.go', 10, 5)) -- `No` has one result
    assert.equals(
      'conn.go:1:5 conn.go:3:1',
      fmt(await(symbols.references, open('conn/conn.go'), { 1, 5 }))
    )
    assert.equals('sq.go:4:13', implementation('shape/shape.go', 3, 1))
    assert.equals(
      'main.go:6:5 sq.go:1:5 sq.go:3:5 sq.go:5:5',
      implementation('named/named.go', 1, 5)
    )
    assert.equals('', implementation('shape/shape.go', 5, 5)) -- `Close` is not all that io.Closer may have
    assert.equals('', implementation('shape/shape.go', 6, 5))
    assert.equals('', implementation('shape/shape.go', 7, 5)) -- a constraint
    assert.equals('sq.go:4:13 sq.go:6:13 sq.go:8:14', implementation('main.go', 7, 21)) -- of any type
    assert.equals('shape.go:8:18', implementation('shape/shape.go', 8, 18)) -- a field
  end)

  it('goes from a typedef without a body to the struct it names', function()
    for _, ext in ipairs({ 'c', 'cpp' }) do
      project({
        ['n.h'] = 'typedef struct Node Node;\ntypedef struct item_s Item;\ntypedef struct { int a; } Box;\ntypedef struct Gone Gone;\n',
        ['n.' .. ext] = '#include "n.h"\nstruct Node { int v; };\nstruct item_s { int v; };\n',
        ['m.' .. ext] = '#include "n.h"\nint f(Node *n, Item *i, Box *b, Gone *g);\n',
      })
      local function go(op, file, row, col)
        return fmt(await(symbols[op], open(file), { row, col }))
      end
      local node, item = 'n.' .. ext .. ':1:7', 'n.' .. ext .. ':2:7'
      assert.same({ node, item, 'n.h:2:26', 'n.h:3:20' }, {
        go('definition', 'n.h', 0, 20),
        go('definition', 'n.h', 1, 22),
        go('definition', 'n.h', 2, 26),
        go('definition', 'n.h', 3, 20),
      })
      assert.same({ node, item, 'n.h:2:26', 'n.h:3:20' }, {
        go('implementation', 'm.' .. ext, 1, 6),
        go('implementation', 'm.' .. ext, 1, 15),
        go('implementation', 'm.' .. ext, 1, 24),
        go('implementation', 'm.' .. ext, 1, 32),
      })
      assert.equals('n.h:1:22', go('definition', 'm.' .. ext, 1, 15)) -- a use still leads to the typedef
      vim.cmd('silent! %bwipeout!')
    end
  end)

  it('edits or reports the methods of derived classes when it renames one', function()
    local function rename(files, file, col, unsaved)
      project(files)
      for name, text in pairs(unsaved or {}) do
        vim.api.nvim_buf_set_lines(open(name), 0, -1, false, vim.split(text, '\n'))
      end
      local err, locs, skipped = await(symbols.rename, open(file), { 1, col }, 'zz')
      vim.cmd('silent! %bwipeout!')
      return { err or fmt(locs), skipped }
    end
    assert.same(
      { 'Base.ts:1:2 Menu.ts:1:33 app.ts:1:25', 0 },
      rename({ -- through any number of barrel files, in circles
        ['src/ui/Base/Base.ts'] = 'export class Base {\n  on() {}\n}\n',
        ['src/ui/Base/index.ts'] = "export { Base } from './Base';\n",
        ['src/ui/Menu/index.ts'] = "export { Menu } from './Menu';\n",
        ['src/ui/Menu/Menu.ts'] = "import { Base } from '../..';\nexport class Menu extends Base { on() {} }\n",
        ['src/ui/index.ts'] = "export { Base } from './Base';\nexport { Menu } from './Menu';\n",
        ['src/index.ts'] = "export * from './ui';\n",
        ['app.ts'] = "import { Base } from './src';\nclass App extends Base { on() {} }\n",
      }, 'src/ui/Base/Base.ts', 2)
    )
    assert.same(
      { 'a.rs:1:5', 1 },
      rename({
        ['a.rs'] = 'trait Sup {\n  fn m(&self);\n}\ntrait S where Self: Sup {\n  fn m(&self);\n}\n',
      }, 'a.rs', 5)
    )
    assert.same(
      { 'shape.rs:1:5 sq.rs:3:5', 0 },
      rename({
        ['src/lib.rs'] = 'mod shape;\nmod sq;\n',
        ['src/shape.rs'] = 'pub trait Shape {\n  fn m(&self);\n}\n',
        ['src/sq.rs'] = 'use crate::shape::Shape;\nstruct Sq;\nimpl crate::shape::Shape for Sq {\n  fn m(&self) {}\n}\n',
      }, 'src/shape.rs', 5)
    )
    assert.same(
      { 'lib.rs:10:7 lib.rs:1:5 lib.rs:6:24', 0 },
      rename({ -- `super` of an inline module is this file
        ['src/lib.rs'] = 'pub trait Shape {\n  fn m(&self) {}\n}\nmod tests {\n  struct A;\n  impl super::Shape for A {\n    fn go(&self) { self.m() }\n  }\n'
          .. '  struct B;\n  impl super::Shape for B {\n    fn m(&self) {}\n  }\n}\n',
      }, 'src/lib.rs', 5)
    )
    assert.same(
      { 'shape.rs:1:5 sq.rs:3:7', 0 },
      rename({
        ['src/lib.rs'] = 'mod shape;\nmod sq;\n',
        ['src/shape.rs'] = 'pub trait Shape {\n  fn m(&self);\n}\n',
        ['src/sq.rs'] = 'mod tests {\n  struct Sq;\n  impl super::super::shape::Shape for Sq {\n    fn m(&self) {}\n  }\n}\n',
      }, 'src/shape.rs', 5)
    )
    assert.same(
      { 'b.hpp:1:35', 1 },
      rename({ -- a namespace only the preprocessor knows
        ['b.hpp'] = '#define LIB_NS mylib\nnamespace LIB_NS { struct B { void m(); }; }\n',
        ['a.cpp'] = '#include "b.hpp"\nstruct A : mylib::B {\n  void m();\n};\n',
      }, 'b.hpp', 35)
    )
    assert.same(
      { 'base.py:1:6 sub.py:4:6', 0 },
      rename(
        {
          ['base.py'] = 'class Base:\n  def m(self): pass\n',
          ['sub.py'] = '',
        },
        'base.py',
        6,
        {
          ['sub.py'] = 'from base import Base\nclass Sub( # note\n  Base,\n):\n  def m(self): pass',
        }
      )
    )
    for base, import in pairs({ -- a base class that is all its module exports
      ['export default class R {\n  m() {}\n}\n'] = "import Q from './r';\n",
      ['class R {\n  m() {}\n}\nmodule.exports = R;\n'] = "const Q = require('./r');\n",
    }) do
      assert.same(
        { 'a.js:1:20 a.js:2:32 r.js:1:2', 0 },
        rename({
          ['r.js'] = base,
          ['a.js'] = import
            .. 'class X extends Q { m() {} }\nclass Y extends Q { go() { this.m(); } }\n',
        }, 'r.js', 2)
      )
    end
    -- of what a call gives, or in a module of a package: not followed, so inherited calls are reported too
    assert.same(
      { 'r.js:1:2', 2 },
      rename({
        ['r.js'] = 'class R {\n  m() {}\n}\nexports.R = R;\n',
        ['a.js'] = "class X extends require('./r').R { m() {} }\nclass Y extends require('./r').R { go() { this.m(); } }\n",
      }, 'r.js', 2)
    )
    for _, file in ipairs({ 'pkg/r.py', 'pkg/__init__.py' }) do
      assert.same(
        { vim.fs.basename(file) .. ':1:6', 3 },
        rename({ -- with the other `R`
          ['pkg/__init__.py'] = 'class R:\n  def m(self): pass\n',
          ['pkg/r.py'] = 'class R:\n  def m(self): pass\n',
          ['a.py'] = 'import pkg.r\nclass X(pkg.r.R):\n  def m(self): pass\nclass Y(pkg.r.R):\n  def go(self): self.m()\n',
        }, file, 6)
      )
    end
    assert.same(
      { 'a.ts:1:2 a.ts:4:15', 0 },
      rename({
        ['a.ts'] = 'class R {\n  m() {}\n}\nabstract class A extends R {\n  run() { this.m(); }\n}\n',
      }, 'a.ts', 2)
    )
  end)

  it('tells C++ namespaces of the same name apart by the whole path', function()
    local two = 'namespace a { namespace d {\nint f();\n} }\nnamespace b::d {\nint f();\n}\n'
    for what, case in pairs({ -- files, the locations a rename of the `f` in a.hpp changes, and how many uses it leaves
      ['one file, nested definitions'] = {
        {
          ['m.cpp'] = '#include "a.hpp"\nint x = a::d::f() + b::d::f();\nint a::d::f() { return 1; }\nint b::d::f() { return 1; }\nnamespace other { namespace a { using namespace ::a; } }\nint y = other::a::d::f();\n',
        },
        'a.hpp:1:4 m.cpp:1:14 m.cpp:2:10 m.cpp:5:21',
        0,
      },
      ['the end of the path from inside'] = {
        {
          ['m.cpp'] = '#include "a.hpp"\nnamespace a {\nint x = d::f();\nnamespace d {\nint f() { return f(); }\n}\n}\nnamespace b {\nint x = d::f();\nnamespace d {\nint y = f();\n}\n}\n',
        },
        'a.hpp:1:4 m.cpp:2:11 m.cpp:4:17 m.cpp:4:4',
        0,
      },
      ['a using-directive'] = {
        {
          ['m.cpp'] = '#include "a.hpp"\nusing namespace a;\nint x = d::f();\n',
          ['n.cpp'] = '#include "a.hpp"\nusing namespace b;\nint x = d::f();\n',
          ['o.cpp'] = '#include "a.hpp"\nusing namespace a::d;\nint x = f();\n',
        },
        'a.hpp:1:4 m.cpp:2:11 o.cpp:2:8',
        0,
      },
      ['two using-directives'] = {
        {
          ['m.cpp'] = '#include "a.hpp"\nusing namespace a;\nusing namespace b;\nint x = d::f();\n',
        },
        'a.hpp:1:4',
        1,
      },
      ['using-declarations and aliases'] = {
        {
          ['m.cpp'] = '#include "a.hpp"\nusing a::d::f;\nint x = f();\nnamespace q = a::d;\nint y = q::f();\n',
          ['n.cpp'] = '#include "a.hpp"\nusing b::d::f;\nint x = f();\nnamespace q = b::d;\nint y = q::f();\n',
        },
        'a.hpp:1:4 m.cpp:1:12 m.cpp:2:8 m.cpp:4:11',
        0,
      },
      ['a using-declaration in a function, or for the preprocessor'] = {
        {
          ['m.cpp'] = '#include "a.hpp"\nnamespace a::d {\n#if A\nusing std::f;\n#else\nint f() { return 1; }\n#endif\nvoid g() {\n  using std::f;\n  f();\n}\nvoid h() {\n  f();\n}\n}\nint x = a::d::f();\n',
        },
        'a.hpp:1:4 m.cpp:12:2 m.cpp:15:14 m.cpp:5:4',
        0,
      },
      ['the body of a function outside of its namespace'] = {
        {
          ['m.cpp'] = '#include "a.hpp"\nint f();\nint a::d::g() { return f(); }\nint b::d::g() { return f(); }\nint g() { return f() + ::f(); }\nnamespace a::d { int x = ::f(); }\n',
        },
        'a.hpp:1:4 m.cpp:2:23',
        0,
      },
      ['a namespace that has it from outside the project'] = {
        {
          ['m.cpp'] = '#include "a.hpp"\nnamespace t { int g(); }\nusing t::f;\nint x = f() + t::f();\n',
        },
        'a.hpp:1:4',
        0,
      },
      ['a macro in front'] = {
        {
          ['m.cpp'] = '#include "a.hpp"\nNS_BEGIN\nnamespace a {\nnamespace d {\nint x = f();\n}\n}\nnamespace b {\nNS_BEGIN\nnamespace d {\nint x = f();\n}\nNS_END\n}\n',
        },
        'a.hpp:1:4 m.cpp:4:8',
        0,
      },
      ['code the parser reads as something else'] = {
        {
          ['m.cpp'] = '#include "a.hpp"\nnamespace a {\nNS_BEGIN\nusing ::a::d::f;\n}\nstruct A { friend class ::b::d::f; friend class ::a::d::f; };\nint x = a::d::\n  f();\nchar* nonnull a::d::f(int) {}\n',
        },
        'a.hpp:1:4 m.cpp:3:14 m.cpp:5:56 m.cpp:7:2 m.cpp:8:20',
        0,
      },
      ['namespaces that are inline or have no name'] = {
        {
          ['m.cpp'] = '#include "a.hpp"\nnamespace a { inline namespace v1 { namespace d {\nint f() { return 1; }\n} } }\nint x = a::v1::d::f() + a::d::f();\nnamespace b { namespace d { namespace {\nint y = f();\n} } }\nnamespace a { namespace d { namespace {\nint y = f();\n} } }\n',
        },
        'a.hpp:1:4 m.cpp:2:4 m.cpp:4:18 m.cpp:4:30 m.cpp:9:8',
        0,
      },
      ['a namespace nobody knows, and one that is not included'] = {
        {
          ['c.hpp'] = 'namespace c { namespace a { namespace d {\nint f();\n} } }\n',
          ['m.cpp'] = '#include "a.hpp"\nint x = NS::d::f();\nnamespace c { int y = a::d::f(); }\n',
          ['n.cpp'] = '#include "a.hpp"\n#include "c.hpp"\nnamespace c { int y = a::d::f(); }\n',
        },
        'a.hpp:1:4 m.cpp:2:28',
        1,
      },
    }) do
      project(vim.tbl_extend('force', { ['a.hpp'] = two }, case[1]))
      local err, locs, skipped = await(symbols.rename, open('a.hpp'), { 1, 4 }, 'zz')
      assert.same({ case[2], case[3] }, { err or fmt(locs), skipped }, what)
      vim.cmd('silent! %bwipeout!')
      vim.fn.delete(root, 'rf')
    end
    project({ ['a.hpp'] = two .. 'namespace b { int x = d::f(); }\n' })
    assert.equals('a.hpp:4:4 a.hpp:6:25', fmt(await(symbols.references, open('a.hpp'), { 6, 25 })))
    -- members of two classes of one name in a file are not told apart: better none than those of both
    project({
      ['b.hpp'] = 'namespace a { struct O { int m; struct I { I(); }; }; }\nnamespace b { struct O { int m; }; }\n'
        .. 'namespace a { enum class E { X }; }\nnamespace b { enum class E { X }; }\n',
    })
    assert.equals(
      '"m" is in more than one class called "O"; not renaming',
      (await(symbols.rename, open('b.hpp'), { 0, 29 }, 'zz'))
    )
    assert.equals(
      '"X" is in more than one class called "E"; not renaming',
      (await(symbols.rename, open('b.hpp'), { 2, 29 }, 'zz'))
    )
    assert.equals(
      'b.hpp:0:39 b.hpp:0:43',
      fmt(select(2, await(symbols.rename, open('b.hpp'), { 0, 39 }, 'zz')))
    )
  end)

  it(
    'goes between the prototype and the body of a C++ constructor or destructor, which name their class for all else',
    function()
      project({
        ['a.hpp'] = 'class A {\npublic:\n  A(int n);\n  ~A();\n};\n',
        ['b.hpp'] = 'namespace n {\nclass A { A(); };\n}\n',
        ['b.cpp'] = '#include "b.hpp"\nn::A::A() {}\n',
        ['fwd.hpp'] = 'class A;\n',
        ['m.hpp'] = 'class API M {\npublic:\n  M(int n);\n  M();\n  void f() { M(); }\n};\n', -- (the parser takes these for calls)
        ['m.cpp'] = '#include "m.hpp"\nM::M(int n) {}\n',
        ['a.cpp'] = '#include "a.hpp"\nA::A(int n) {}\nA::~A() {}\nA a(1);\n',
        ['d.hpp'] = '#include "a.hpp"\nclass D : A { int v; D(int v); D(); };\nnamespace n { int v; }\n',
        ['d.cpp'] = '#include "d.hpp"\nD::D(int v) : A(4), v(v) {}\nD::D() : D(1) {}\n',
        ['c.hpp'] = 'struct C { C(int n); C(const C&) = default; C(C&&) = default; };\n',
        ['c.cpp'] = '#include "c.hpp"\nC::C(int n) {}\n',
        ['e.hpp'] = 'struct E { struct In { int n; In(int); In(); }; };\n',
        ['e.cpp'] = '#include "e.hpp"\nnamespace n {}\nE::In::In(int i) : n(i) {}\nE::In::In() : In(1) {}\n',
      })
      for _, case in ipairs({
        { 'a.hpp', 2, 2, 'definition', 'a.cpp:1:3' },
        { 'a.hpp', 3, 3, 'definition', 'a.cpp:2:4' },
        { 'b.hpp', 1, 10, 'definition', 'b.cpp:1:6' },
        { 'a.cpp', 1, 3, 'declaration', 'a.hpp:2:2' },
        { 'a.cpp', 2, 4, 'declaration', 'a.hpp:3:3' },
        { 'b.cpp', 1, 6, 'declaration', 'b.hpp:1:10' },
        { 'm.hpp', 2, 2, 'definition', 'm.cpp:1:3' },
        { 'm.cpp', 1, 3, 'declaration', 'm.hpp:2:2' },
        { 'm.hpp', 4, 13, 'definition', 'm.hpp:0:10' },
        { 'a.cpp', 1, 3, 'definition', 'a.cpp:1:3' },
        { 'a.cpp', 1, 0, 'definition', 'a.hpp:0:6' },
        { 'a.cpp', 3, 0, 'definition', 'a.hpp:0:6' },
        { 'a.cpp', 1, 3, 'types', 'a.hpp:0:6' },
        { 'd.cpp', 1, 14, 'definition', 'a.hpp:0:6' },
        { 'd.cpp', 1, 20, 'definition', 'd.hpp:1:18' },
        { 'd.cpp', 2, 9, 'definition', 'd.hpp:1:6' },
        { 'e.cpp', 2, 19, 'definition', 'e.hpp:0:27' },
        { 'c.cpp', 1, 3, 'definition', 'c.cpp:1:3' }, -- not the others with as many parameters
        { 'c.hpp', 0, 21, 'definition', 'c.hpp:0:21' },
        { 'c.cpp', 1, 3, 'declaration', 'c.hpp:0:11' },
      }) do
        local file, row, col, op, expected = unpack(case)
        assert.equals(
          expected,
          fmt(await(symbols[op], open(file), { row, col })),
          vim.inspect(case)
        )
      end
      local _, locs, skipped = await(symbols.rename, open('a.hpp'), { 2, 2 }, 'B')
      assert.equals(
        'a.cpp:1:0 a.cpp:1:3 a.cpp:2:0 a.cpp:2:4 a.cpp:3:0 a.hpp:0:6 a.hpp:2:2 a.hpp:3:3 d.cpp:1:14 d.hpp:1:10 fwd.hpp:0:6',
        fmt(locs)
      )
      assert.equals(0, skipped)
      _, locs, skipped = await(symbols.rename, open('e.hpp'), { 0, 18 }, 'B')
      assert.equals(
        'e.cpp:2:3 e.cpp:2:7 e.cpp:3:14 e.cpp:3:3 e.cpp:3:7 e.hpp:0:18 e.hpp:0:30 e.hpp:0:39',
        fmt(locs)
      )
      assert.equals(0, skipped)
    end
  )

  it('goes to the function that a Lua local is given after it was declared', function()
    project({
      ['a.lua'] = 'local walk, w2\nlocal function visit(n) return walk(n), w2() end\nfunction walk(n) return visit(n) end\nw2 = function() end\n'
        .. 'local n\nn = 1\nlocal f = print\nf = function() end\nf(n)\n',
      ['b.lua'] = 'local cb, cc\nif x then\n  cb = x\n  cc = function() end\nelse\n  cb = function() end\n  cc = x.cc\nend\ncb(cc)\n',
      ['c.lua'] = 'local stop, on\nstop = function() stop, on = nil, nil end\nstop()\n',
    })
    for _, case in ipairs({
      { 1, 31, 'definition', 'a.lua:2:9' },
      { 2, 9, 'definition', 'a.lua:2:9' },
      { 1, 31, 'declaration', 'a.lua:0:6' },
      { 1, 40, 'definition', 'a.lua:3:0' },
      { 8, 2, 'definition', 'a.lua:4:6' },
      { 8, 2, 'implementation', 'a.lua:4:6' },
      { 8, 0, 'definition', 'a.lua:6:6' },
      { 8, 0, 'definition', 'b.lua:0:6' }, -- it may as well be `x`
      { 8, 3, 'definition', 'b.lua:0:10' },
      { 2, 0, 'definition', 'c.lua:1:0' }, -- nil is no other value
    }) do
      local row, col, op, expected = unpack(case)
      assert.equals(
        expected,
        fmt(await(symbols[op], open(expected:match('^[^:]*')), { row, col })),
        vim.inspect(case)
      )
    end
  end)

  it('goes to the function that a field of a Lua module is set to by its name', function()
    project({
      ['m.lua'] = 'local function get(a) end\nlocal num = 1\nlocal function late(get) return { get = get } end\nreturn {\n  get = get, -- it\n  put = get,\n  num = num,\n  late = late,\n}\n',
      ['n.lua'] = 'local M = {}\nlocal function run() end\nM.run = run\nM.sum = run + 1\nlocal function two() end\nM.one, M.two = run, two\nM.any = run\n  or two\nreturn M\n',
      ['u.lua'] = "local m = require('m')\nm.get()\nm.put()\nm.num()\nlocal n = require('n')\nn.run()\nn.sum()\nn.two()\nn.any()\n",
    })
    for _, case in ipairs({
      { 'u.lua', 1, 2, 'definition', 'm.lua:0:15' },
      { 'u.lua', 1, 2, 'declaration', 'm.lua:4:2' },
      { 'u.lua', 2, 2, 'definition', 'm.lua:0:15' },
      { 'u.lua', 3, 2, 'definition', 'm.lua:6:2' },
      { 'u.lua', 5, 2, 'definition', 'n.lua:1:15' },
      { 'u.lua', 6, 2, 'definition', 'n.lua:3:2' },
      { 'u.lua', 7, 2, 'definition', 'n.lua:5:9' },
      { 'u.lua', 8, 2, 'definition', 'n.lua:6:2' },
      { 'm.lua', 2, 34, 'definition', 'm.lua:2:34' },
    }) do
      local file, row, col, op, expected = unpack(case)
      assert.equals(expected, fmt(await(symbols[op], open(file), { row, col })), vim.inspect(case))
    end
  end)

  it('reads no file for each of many fields that may be meant', function()
    local files = { ['u.lua'] = 'local function f(x) x.get() end\n' }
    for i = 1, 11 do
      files[('m%d.lua'):format(i)] = 'local function get() end\nreturn { get = get }\n'
    end
    project(files)
    local locs = await(symbols.definition, open('u.lua'), { 0, 22 })
    assert.same({ 11, 1 }, { #locs, locs[1].row })
  end)

  it('goes to the Java constructor that takes as many arguments', function()
    project({
      ['p/D.java'] = 'package p;\npublic class D {\n  D() { this(1); }\n  D(int a) {}\n  D(int a, int b, int... c) {}\n  static D mk() { return new D(1); }\n}\n',
      ['p/E.java'] = 'package p;\nclass E extends D {\n  E() { super(1, /* b */ 2); }\n  Object o = new D(1, 2, 3, 4);\n  Object q = new E(1, 2);\n  Object n = new None(), g = new E<None>(1);\n}\nclass None {}\n',
      ['p/R.java'] = 'package p;\nrecord R(int a, int b) {\n  R(int a) { this(a, 0); }\n}\nrecord S(int a) {\n  S { new R(1); new S(1); }\n}\n',
    })
    for _, case in ipairs({
      { 'p/D.java', 5, 29, 'definition', 'D.java:3:2' },
      { 'p/D.java', 4, 2, 'definition', 'D.java:4:2' },
      { 'p/D.java', 2, 8, 'definition', 'D.java:3:2' },
      { 'p/D.java', 2, 8, 'types', 'D.java:1:13' },
      { 'p/E.java', 2, 8, 'definition', 'D.java:4:2' },
      { 'p/E.java', 3, 17, 'definition', 'D.java:4:2' },
      { 'p/E.java', 4, 17, 'definition', 'E.java:2:2' }, -- none takes two: all of them
      { 'p/E.java', 5, 17, 'definition', 'E.java:7:6' },
      { 'p/E.java', 5, 35, 'definition', 'E.java:7:6' }, -- a type argument
      { 'p/E.java', 1, 16, 'definition', 'D.java:1:13' },
      { 'p/R.java', 2, 13, 'definition', 'R.java:1:7' },
      { 'p/R.java', 5, 10, 'definition', 'R.java:2:2' },
      { 'p/R.java', 5, 20, 'definition', 'R.java:5:2' },
    }) do
      local file, row, col, op, expected = unpack(case)
      assert.equals(expected, fmt(await(symbols[op], open(file), { row, col })), vim.inspect(case))
    end
    assert.equals(
      'D(int a)',
      await(require('nvim-treesitter-locals.signature').signature, open('p/D.java'), { 5, 32 }).label
    )
    local _, locs, _, _, _, file = await(symbols.rename, open('p/E.java'), { 3, 17 }, 'Z')
    assert.equals(
      'D.java:1:13 D.java:2:2 D.java:3:2 D.java:4:2 D.java:5:29 D.java:5:9 E.java:1:16 E.java:3:17',
      fmt(locs)
    )
    assert.equals(root .. '/p/D.java', file) -- has to be renamed as well
    assert.is_nil((select(6, await(symbols.rename, open('p/R.java'), { 1, 7 }, 'Z')))) -- not public
  end)

  it(
    'goes between a C++ variable of a class or namespace and its definition outside of it',
    function()
      project({
        ['a.hpp'] = 'class A {\n  static int count;\n  static inline int most = 2;\n};\nnamespace n { extern int level; }\n',
        ['a.cpp'] = '#include "a.hpp"\nint A::count = 0;\nint n::level = 1;\nint f() { return A::count + n::level + A::most; }\n',
      })
      for _, case in ipairs({
        { 'a.hpp', 1, 13, 'definition', 'a.cpp:1:7' },
        { 'a.cpp', 1, 7, 'definition', 'a.cpp:1:7' },
        { 'a.cpp', 3, 20, 'definition', 'a.cpp:1:7' },
        { 'a.cpp', 1, 7, 'declaration', 'a.hpp:1:13' },
        { 'a.hpp', 4, 25, 'definition', 'a.cpp:2:7' },
        { 'a.cpp', 3, 31, 'definition', 'a.cpp:2:7' },
        { 'a.cpp', 2, 7, 'declaration', 'a.hpp:4:25' },
        { 'a.cpp', 3, 42, 'definition', 'a.hpp:2:20' },
        { 'a.hpp', 1, 13, 'references', 'a.cpp:1:7 a.cpp:3:20 a.hpp:1:13' },
      }) do
        local file, row, col, op, expected = unpack(case)
        assert.equals(
          expected,
          fmt(await(symbols[op], open(file), { row, col })),
          vim.inspect(case)
        )
      end
    end
  )

  it(
    'goes between the prototype and the body of a C++ operator, which is neither offered nor renamed',
    function()
      project({
        ['a.hpp'] = 'class A {\n  bool operator==(const A &o) const;\n  operator bool() const;\n};\nA operator+(A a, A b);\n',
        ['a.cpp'] = '#include "a.hpp"\nbool A::operator ==(const A &o) const { return true; }\nA::operator bool() const { return true; }\nA operator+(A a, A b) { return a; }\nint operate;\nint n = o;\n',
      })
      for _, case in ipairs({
        { 'a.hpp', 1, 7, 'definition', 'a.cpp:1:8' },
        { 'a.cpp', 1, 17, 'declaration', 'a.hpp:1:7' },
        { 'a.hpp', 2, 2, 'definition', 'a.cpp:2:3' },
        { 'a.cpp', 2, 3, 'declaration', 'a.hpp:2:2' },
        { 'a.hpp', 4, 2, 'definition', 'a.cpp:3:2' },
      }) do
        local file, row, col, op, expected = unpack(case)
        assert.equals(
          expected,
          fmt(await(symbols[op], open(file), { row, col })),
          vim.inspect(case)
        )
      end
      assert.is_nil(symbols.prepare_rename(open('a.hpp'), { 1, 7 }))
      local items =
        await(require('nvim-treesitter-locals.completion').complete, open('a.cpp'), { 5, 9 })
      assert.same(
        { 'operate', 'operator' },
        vim.tbl_map(function(item)
          return item.label
        end, items)
      )
    end
  )

  it('goes to the C++ overload with as many parameters, and to all when none has', function()
    project({
      ['a.hpp'] = 'int run(int a);\nint run(int a, /* b, c */ int d = 1 < 2, int e = 0);\nint run(const char *s, int a, int b, int c, ...);\nint run(char c, int gone);\n',
      ['a.cpp'] = '#include "a.hpp"\nint run(int a) { return a; }\nint run(int a, int d, int e) { return a; }\n',
      ['b.cpp'] = '#include "a.hpp"\nint run(const char *s, int a, int b, int c, ...) { return a; }\n',
      ['c.cpp'] = '#include "a.hpp"\nint x = run(1, 2, 3);\nint y = run("", 1, 2, 3, 4, 5);\nint z = run();\nint (*p)(int) = run;\nint w = run(ARGS);\n',
      ['other.cpp'] = 'int run() { return 0; }\n',
    })
    for _, case in ipairs({
      { 'a.hpp', 0, 4, 'definition', 'a.cpp:1:4' },
      { 'a.hpp', 1, 4, 'definition', 'a.cpp:2:4' },
      { 'a.hpp', 3, 4, 'definition', 'a.hpp:3:4' }, -- (without a body)
      { 'a.cpp', 2, 4, 'declaration', 'a.hpp:1:4' },
      { 'c.cpp', 1, 8, 'definition', 'a.cpp:2:4' },
      { 'c.cpp', 2, 8, 'definition', 'b.cpp:1:4' },
      { 'c.cpp', 3, 8, 'definition', 'a.cpp:1:4 a.cpp:2:4 b.cpp:1:4 other.cpp:0:4' }, -- not the one it does not see alone
      { 'c.cpp', 4, 16, 'declaration', 'a.hpp:0:4 a.hpp:1:4 a.hpp:2:4 a.hpp:3:4' },
      { 'c.cpp', 5, 8, 'definition', 'a.cpp:1:4 a.cpp:2:4 b.cpp:1:4' }, -- (a macro may be several arguments)
    }) do
      local file, row, col, op, expected = unpack(case)
      assert.equals(expected, fmt(await(symbols[op], open(file), { row, col })), vim.inspect(case))
    end
  end)

  it('finds what a Zig file has from an import of its own', function()
    project({
      ['Timer.zig'] = 'const Self = @This();\npub fn init() Self {}\n',
      ['net.zig'] = 'pub const Clock = @import("Timer.zig");\n',
      ['other.zig'] = 'const O = struct {\n    pub const Timer = u8;\n};\n',
      ['root.zig'] = 'pub const Timer = @import("Timer.zig");\npub const net = @import("net.zig");\npub const ext = @import("std");\n',
      ['main.zig'] = 'const root = @import("root.zig");\nconst t = root.Timer.init();\nconst c = root.net.Clock;\nconst e = root.ext;\n',
    })
    for _, case in ipairs({
      { 1, 15, 'definition', 'Timer.zig:0:0' },
      { 1, 15, 'declaration', 'root.zig:0:10' },
      { 0, 22, 'declaration', 'root.zig:0:0' },
      { 2, 19, 'definition', 'Timer.zig:0:0' },
      { 3, 15, 'definition', 'root.zig:2:10' },
    }) do
      local row, col, op, expected = unpack(case)
      assert.equals(
        expected,
        fmt(await(symbols[op], open('main.zig'), { row, col })),
        vim.inspect(case)
      )
    end
    local _, locs, skipped = await(symbols.rename, open('root.zig'), { 0, 10 }, 'Clock')
    assert.equals('main.zig:1:15 root.zig:0:10', fmt(locs))
    assert.equals(0, skipped)
  end)

  it('takes a Zig constant for the name of an imported file that it stands for', function()
    project({
      ['l.zig'] = 'pub const Node = struct { v: i32 };\npub fn add(a: i32) i32 {\n    return a;\n}\n',
      ['m.zig'] = 'const Node = l.Node;\nconst add = l.add;\nconst l = @import("l.zig");\nvar a: Node = undefined;\nconst n = add(1);\nvar add2 = l.add;\nconst x: l.Node = a;\n',
      ['r.zig'] = 'pub const Node = l.Node;\nconst l = @import("l.zig");\nconst add = l.;\n',
      ['u.zig'] = 'const r = @import("r.zig");\nconst n = r.;\n',
    })
    for _, case in ipairs({
      { 'm.zig', 3, 7, 'definition', 'l.zig:0:10' },
      { 'm.zig', 3, 7, 'declaration', 'm.zig:0:6' },
      { 'm.zig', 6, 6, 'definition', 'm.zig:6:6' },
      { 'r.zig', 2, 6, 'definition', 'r.zig:2:6' }, -- not finished
      { 'l.zig', 1, 7, 'references', 'l.zig:1:7 m.zig:1:14 m.zig:1:6 m.zig:4:10 m.zig:5:13' },
      { 'm.zig', 4, 10, 'references', 'l.zig:1:7 m.zig:1:14 m.zig:1:6 m.zig:4:10 m.zig:5:13' },
    }) do
      local file, row, col, op, expected = unpack(case)
      assert.equals(expected, fmt(await(symbols[op], open(file), { row, col })), vim.inspect(case))
    end
    local _, locs, skipped = await(symbols.rename, open('l.zig'), { 1, 7 }, 'sum')
    assert.equals('l.zig:1:7 m.zig:1:14 m.zig:1:6 m.zig:4:10 m.zig:5:13', fmt(locs))
    assert.equals(0, skipped)
    -- what it exports again is still a name of the file
    assert.equals('r.zig:0:10 r.zig:2:6', fmt(symbols.document(open('r.zig'))))
    local items =
      await(require('nvim-treesitter-locals.completion').complete, open('u.zig'), { 1, 12 })
    assert.equals('Node', items[1] and items[1].label)
  end)

  it(
    'renames what a Zig file calls a declaration of an imported file, from there and from its uses',
    function()
      project({
        ['l.zig'] = 'pub const Node = u8;\n',
        ['r.zig'] = 'const l = @import("l.zig");\npub const Al = l.Node;\npub const Node = l.Node;\n',
        ['m.zig'] = 'pub const r = @import("r.zig");\nconst Al = r.Al;\nconst n: Al = r.Node;\nconst D = @import("r.zig").Al;\n',
        ['far.zig'] = 'const m = @import("m.zig");\nconst n = m.r.Al;\n',
        ['o.zig'] = 'const o = @import("l.zig");\nconst n = o.Al;\n',
      })
      local all = 'far.zig:1:14 m.zig:1:13 m.zig:3:27 r.zig:1:10'
      for _, case in ipairs({
        { 'r.zig', 1, 10, all },
        { 'm.zig', 1, 13, all },
        { 'm.zig', 3, 27, all },
        { 'far.zig', 1, 14, all },
        { 'r.zig', 2, 10, 'm.zig:2:16 r.zig:2:10' },
      }) do
        local file, row, col, expected = unpack(case)
        local err, locs, skipped = await(symbols.rename, open(file), { row, col }, 'zz')
        assert.same({ expected, 0 }, { err or fmt(locs), skipped }, vim.inspect(case))
      end
    end
  )

  it('refuses a name that a container with uses in it declares (Zig, C++)', function()
    project({
      ['l.zig'] = 'pub const Node = u8;\n',
      ['m.zig'] = 'const l = @import("l.zig");\nconst Node = l.Node;\nconst T = struct { pub const item = u8; root: Node, field: u8 };\nconst item2 = T.item;\n',
      ['a.cpp'] = 'struct Node {};\nstruct T { int item; Node *n; };\nstruct U { int other; U *n; };\nNode *g;\n',
      ['k.hpp'] = 'namespace n { class K { int len; int get(); }; }\n',
      ['k.cpp'] = '#include "k.hpp"\nnamespace n { int size();\nint K::get() { return len; }\nclass L { int num; int f() { return num; } }; }\n',
    })
    for _, case in ipairs({
      { 'l.zig', 0, 10, 'item', '"item" is already used in the same scope in ' },
      { 'm.zig', 1, 6, 'item', '"item" is already used in the same scope' },
      { 'm.zig', 1, 6, 'field' }, -- only reached through an object
      { 'm.zig', 2, 6, 'item' }, -- not used in there
      { 'a.cpp', 0, 7, 'item', '"item" is already used in the same scope' },
      { 'a.cpp', 0, 7, 'other' },
      { 'a.cpp', 2, 7, 'other', '"other" is already used in the same scope' },
      { 'k.hpp', 0, 28, 'size' }, -- the one of a class hides that of the namespace
      { 'k.cpp', 3, 14, 'size' },
    }) do
      local file, row, col, name, expected = unpack(case)
      local err = await(symbols.rename, open(file), { row, col }, name)
      assert.equals(expected, err and err:sub(1, #(expected or err)), vim.inspect(case))
    end
  end)

  it('gives no name of Go that other packages use one they cannot see', function()
    project({
      ['go.mod'] = 'module ex.com/m\n',
      ['a/a.go'] = 'package a\nfunc Sum() int { return 1 }\nfunc Own() int { return Own() }\n',
      ['a/a_test.go'] = 'package a_test\nimport "ex.com/m/a"\nvar _ = a.Sum()\n',
      ['main.go'] = 'package main\nimport "ex.com/m/a"\nvar _ = a.Sum()\n',
    })
    local buf = open('a/a.go')
    assert.matches(
      '"sum" is not visible in .*%.go, which uses it',
      (await(symbols.rename, buf, { 1, 5 }, 'sum'))
    )
    assert.equals(
      'a.go:1:5 a_test.go:2:10 main.go:2:10',
      fmt(select(2, await(symbols.rename, buf, { 1, 5 }, 'Add')))
    )
    assert.equals('a.go:2:24 a.go:2:5', fmt(select(2, await(symbols.rename, buf, { 2, 5 }, 'own'))))
  end)

  it('renames a method with its overrides and implementations, or none of them', function()
    local function rename(files, file, row, col)
      project(files)
      local err, locs, skipped, _, overrides = await(symbols.rename, open(file), { row, col }, 'zz')
      vim.cmd('silent! %bwipeout!')
      return { err or fmt(locs), skipped, overrides }
    end
    local java = {
      ['p/S.java'] = 'package p;\npublic interface S {\n  int m();\n}\n',
      ['p/A.java'] = 'package p;\npublic class A implements S, java.io.Serializable {\n  public int m() { return 1; }\n  static int u() { return s().m(); }\n}\n',
      ['p/B.java'] = 'package p;\nclass B extends A {\n  public int m() { return 2; }\n}\nrecord R(int m) implements S {}\n',
    }
    local all = 'A.java:2:13 B.java:2:13 B.java:4:13 S.java:2:6'
    assert.same({ all, 1, 0 }, rename(java, 'p/S.java', 2, 6)) -- `s().m()`: nobody knows what `s()` is
    assert.same({ all, 1, 0 }, rename(java, 'p/B.java', 2, 13))
    java['p/C.java'] = 'package p;\nclass C {\n  int m() { return 1; }\n}\n' -- another method: `s().m()` may be that
    assert.same({ all, 2, 0 }, rename(java, 'p/A.java', 2, 13))
    java['p/C.java'] = 'package p;\nclass C extends A implements lib.Unknown {}\n' -- may have an `m`, too
    assert.same({ 'S.java:2:6', 4, 3 }, rename(java, 'p/S.java', 2, 6))

    local cases = {
      {
        { -- through a class without the method, and one that only inherits it
          ['r.ts'] = 'export interface R { m(): void }\nexport class Base { m() {} }\n',
          ['c.ts'] = "import { R, Base } from './r';\nclass C extends Base implements R {}\nclass D extends C { m() {} }\nfunction u(r: R) { r.m(); }\n",
        },
        'r.ts',
        0,
        21,
        'c.ts:2:20 r.ts:0:21 r.ts:1:20',
        1,
      },
      {
        {
          ['a.js'] = 'export class A { m() {} }\n',
          ['b.js'] = "import { A } from './a';\nclass B extends A { m() { this.m(); } }\nclass E extends Error { m() {} }\n",
        },
        'a.js',
        0,
        17,
        'a.js:0:17 b.js:1:20 b.js:1:31',
        0,
      },
      {
        {
          ['a.py'] = 'from abc import ABC\nclass A(ABC):\n  def m(self): pass\n',
          ['b.py'] = 'from a import A\nclass B(A):\n  def m(self): super().m()\ndef use(x): x.m()\n',
        },
        'b.py',
        2,
        6,
        'a.py:2:6 b.py:2:23 b.py:2:6',
        1,
      },
      {
        { -- a method of the type itself, and one of another trait
          ['src/lib.rs'] = 'mod a;\nmod b;\n',
          ['src/a.rs'] = 'pub trait T { fn m(&self); }\npub trait O { fn m(&self); }\n',
          ['src/b.rs'] = 'use crate::a::{O, T};\nstruct A;\nimpl T for A { fn m(&self) {} }\nstruct B;\nimpl O for B { fn m(&self) {} }\nfn u(a: &A) { T::m(a); a.m() }\n',
        },
        'src/a.rs',
        0,
        17,
        'a.rs:0:17 b.rs:2:18 b.rs:5:17',
        3,
      },
      {
        { -- through a type parameter
          ['src/lib.rs'] = 'trait T { fn m(); }\nstruct A;\nimpl T for A { fn m() {} }\nfn u<X: T>() { X::m(); A::m() }\n',
        },
        'src/lib.rs',
        0,
        13,
        'lib.rs:0:13 lib.rs:2:18 lib.rs:3:26',
        1,
      },
      {
        { -- here one name in one file is both
          ['src/lib.rs'] = 'trait T { fn m(&self); }\nstruct A;\nimpl A { fn m(&self) {} }\nimpl T for A { fn m(&self) {} }\n',
        },
        'src/lib.rs',
        0,
        13,
        'lib.rs:0:13',
        2,
      },
      {
        {
          ['a.hpp'] = 'struct A { virtual int m(); };\n',
          ['a.cpp'] = '#include "a.hpp"\nint A::m() { return 1; }\nstruct B : public A { int m(); };\nint B::m() { return A::m(); }\nint u(A *a) { return a->m(); }\n',
        },
        'a.hpp',
        0,
        23,
        'a.cpp:1:7 a.cpp:2:26 a.cpp:3:23 a.cpp:3:7 a.hpp:0:23',
        1,
      },
      { -- hidden, not overridden
        { ['a.cpp'] = 'struct A { int m(); };\nstruct B : A { int m(); };\n' },
        'a.cpp',
        0,
        15,
        'a.cpp:0:15',
        1,
      },
      {
        {
          ['A.java'] = 'class A { static int m() { return 1; } }\nclass B extends A { static int m() { return 1; } }\n',
        },
        'A.java',
        0,
        21,
        'A.java:0:21',
        1,
      },
      { -- static methods stay with their class, `super` reaches that of the base
        {
          ['a.js'] = 'class A { static of() {} }\nclass B extends A { static of() { super.of(); } }\nB.of();\n',
        },
        'a.js',
        0,
        17,
        'a.js:0:17 a.js:1:40',
        1,
      },
      { -- also when they are assigned
        {
          ['a.js'] = 'class A { of() {} }\nclass B extends A { static { this.of = 1; } }\nclass C extends A {}\nC.of = 1;\nclass D extends A { of() {} }\n',
        },
        'a.js',
        0,
        10,
        'a.js:0:10 a.js:4:20',
        2,
      },
      {
        {
          ['a.ts'] = 'interface S { make(): void }\nclass B implements S { static make() {} }\nB.make();\n',
        },
        'a.ts',
        0,
        14,
        'a.ts:0:14',
        1,
      },
      { -- one class has both: `B.make()` is the static one
        {
          ['a.ts'] = 'interface S { make(): void }\nclass B implements S { make() {} static make() {} }\nB.make();\n',
        },
        'a.ts',
        0,
        14,
        'a.ts:0:14',
        2,
      },
      { -- one class has one, its base the other: `B.make()` is not the method of `B`, `this.make()` may not be
        {
          ['a.js'] = 'class A { static make() {} }\nclass B extends A { make() { this.make(); } }\nB.make();\n',
        },
        'a.js',
        1,
        20,
        'a.js:1:20',
        3,
      },
      {
        {
          ['a.js'] = 'class A { make() {} }\nclass B extends A { static make() {} k() { this.make(); } }\nB.make();\n',
        },
        'a.js',
        1,
        27,
        'a.js:1:27 a.js:2:2',
        2,
      },
      {
        { ['a.js'] = 'class A { static make() {} }\nclass B extends A { make() {} }\nB.make();\n' },
        'a.js',
        2,
        2,
        'It is not certain what "make" is here; rename it from its definition',
      },
      { -- a static method overrides nothing, wherever its body is
        {
          ['a.hpp'] = 'struct A { virtual int m(); };\nstruct B : A { static int m(int); };\nstruct C : A { int m(); };\n',
          ['a.cpp'] = '#include "a.hpp"\nint B::m(int i) { return i; }\nint C::m() { return B::m(1); }\n',
        },
        'a.hpp',
        0,
        23,
        'a.cpp:2:7 a.hpp:0:23 a.hpp:2:19',
        1,
      },
      { -- nor is one overridden that is not virtual itself
        {
          ['a.cpp'] = 'class A { int m(); };\nstruct B : A { virtual int m(); };\nstruct C : B { int m(); };\n',
        },
        'a.cpp',
        1,
        27,
        'a.cpp:1:27 a.cpp:2:19',
        1,
      },
      { -- in Python they do override
        {
          ['a.py'] = 'class A:\n  @staticmethod\n  def m(): pass\nclass B(A):\n  @classmethod\n  def m(cls): super().m()\nB.m()\n',
        },
        'a.py',
        2,
        6,
        'a.py:2:6 a.py:5:22 a.py:5:6 a.py:6:2',
        0,
      },
      { -- what a trait of a library asks for keeps its name there
        {
          ['src/lib.rs'] = 'use std::fmt;\nstruct A;\nimpl fmt::Display for A { fn fmt(&self) {} }\nimpl A { fn own(&self) {} }\n',
        },
        'src/lib.rs',
        2,
        29,
        'lib.rs:2:29',
        1,
        1,
      },
      { -- Zig: `Self` is what it was made for, in the containers in there too; any type can be passed as `Self`
        {
          ['a.zig'] = 'const Self = @This();\npub const max = 1;\nfn f() u8 { return Self.max + @This().max; }\nconst In = struct {\n'
            .. '    const max = 2;\n    fn g() u8 { return Self.max + @This().max; }\n};\nfn Mix(comptime Self: type) u8 { return Self.max; }\n',
        },
        'a.zig',
        1,
        10,
        'a.zig:1:10 a.zig:2:24 a.zig:2:38 a.zig:5:28',
        1,
      },
      {
        {
          ['a.zig'] = 'pub const A = struct {\n    const Self = @This();\n    const max = 1;\n    const a = Self.max + @This().max;\n};\nconst B = struct {\n    const max = 2;\n    const b = @This().max;\n};\n',
        },
        'a.zig',
        2,
        10,
        'a.zig:2:10 a.zig:3:19 a.zig:3:33',
        0,
      },
      { -- what lies outside of the project, handed on by a file
        {
          ['t.zig'] = 'x: u8,\npub fn go(t: @This()) void { t.go(); }\n',
          ['m.zig'] = 'pub const std = @import("std");\npub const io = std.io;\npub const t = @import("t.zig");\n',
          ['b.zig'] = 'const m = @import("m.zig");\nconst a = m.std.go() + m.io.go() + m.std.mem.go();\nconst b = m.t.go();\n',
        },
        't.zig',
        1,
        7,
        'b.zig:2:14 t.zig:1:31 t.zig:1:7',
        0,
      },
      { -- two classes of one name: which one is based on `A`?
        {
          ['a.py'] = 'class A:\n  def m(self): pass\ndef f():\n  class L(A):\n    pass\ndef g():\n  class L:\n    def m(self): pass\n',
        },
        'a.py',
        1,
        6,
        'a.py:1:6',
        0,
      },
    }
    for _, case in ipairs(cases) do
      local files, file, row, col, edits, count, overrides = unpack(case)
      assert.same(
        { edits, count, overrides },
        vim.list_slice(rename(files, file, row, col), 1, overrides and 3 or 2)
      )
    end
  end)

  it('refuses to give a method the name of one that a derived or base class has', function()
    for _, case in ipairs({
      {
        'a.js',
        'class A { m() {} }\nclass B extends A {}\nclass C extends B { item() { this.m(); } }\n',
        10,
        'C',
      },
      {
        'a.js',
        'class A extends B { m() {} }\nclass B { item() {} }\nclass C { m() {} }\n',
        20,
        'B',
      },
      {
        'a.ts',
        'interface I { m(): void }\nclass A implements I { item() { this.m(); } }\n',
        14,
        'A',
      },
      { 'a.py', 'class A: m = 1\nclass B(A):\n  def item(self): return self.m\n', 9, 'B' },
      {
        'A.java',
        'class A extends B { int m() { return 1; } }\nclass B { private int item() { return 1; } }\n',
        24,
      }, -- not inherited
      { 'a.js', 'class A { m() {} }\nclass B { item() {} }\n', 10 },
      -- fields and methods are apart
      { 'A.java', 'record A(int m) implements B {}\ninterface B { int item(); }\n', 13 },
      {
        'A.java',
        'class A extends B { int m() { return 1; } }\nclass B { int item() { return 1; } }\n',
        24,
        'B',
      },
      { 'a.rs', 'struct A { m: i32 }\ntrait B { fn item(&self) {} }\nimpl B for A {}\n', 11 },
    }) do
      local file, text, col, owner = unpack(case)
      project({ [file] = text })
      assert.equals(
        owner and ('"item" already exists in %s'):format(owner),
        (await(symbols.rename, open(file), { 0, col }, 'item'))
      )
      vim.cmd('silent! %bwipeout!')
    end
  end)

  it(
    'gives a method the name that a rename gave the one it overrides, which left it behind',
    function()
      project({
        ['a.py'] = 'from lib import X\nclass A(X):\n  def go(self): pass\nclass B(A):\n  def go(self): pass\n  def run(self): pass\n',
      })
      local buf = open('a.py')
      local _, locs, _, _, overrides = await(symbols.rename, buf, { 2, 6 }, 'item')
      assert.same({ 'a.py:2:6', 1 }, { fmt(locs), overrides })
      vim.api.nvim_buf_set_text(buf, 2, 6, 2, 8, { 'item' })
      assert.equals('"item" already exists in A', (await(symbols.rename, buf, { 5, 6 }, 'item')))
      assert.equals('a.py:4:6', fmt(select(2, await(symbols.rename, buf, { 4, 6 }, 'item'))))
    end
  )

  it(
    'refuses to rename the macro of another crate as the one of its name in the project (Rust)',
    function()
      project({
        ['src/lib.rs'] = '#[macro_export]\nmacro_rules! join { () => {} }\n',
        ['tests/a.rs'] = 'use futures::join;\nfn f() { join!() }\n',
      })
      assert.matches(
        'It is not certain',
        (await(symbols.rename, open('tests/a.rs'), { 1, 9 }, 'zz'))
      )
    end
  )

  it('refuses to rename the function of a type that is only one of that name (Rust)', function()
    project({
      ['src/lib.rs'] = 'mod b;\nmod c;\n',
      ['src/c.rs'] = 'use ext::*;\nfn f() { Bb::make() }\n',
      ['src/b.rs'] = 'pub struct Bb;\nimpl Bb { pub fn make() {} }\npub struct C;\nimpl C { fn make() {} }\n',
      ['src/d.rs'] = 'pub struct Bb;\n',
    })
    assert.matches('It is not certain', (await(symbols.rename, open('src/c.rs'), { 1, 13 }, 'zz')))
  end)

  it(
    'leaves uses on something of unknown type when it renames a method with its overrides',
    function()
      local cases = {
        {
          'A.java',
          'interface S { int size(); }\nclass A implements S {\n  public int size() { return this.size(); }\n}\n'
            .. 'class B extends A {\n  int f(java.util.List<String> l) { return super.size() + size() + l().size(); }\n}\n',
          'A.java:0:18 A.java:2:13 A.java:2:34 A.java:5:49 A.java:5:58',
          { 5, 71 },
        },
        {
          'a.py',
          'class A:\n  def append(self): pass\nclass B(A):\n  def append(self): self.append(); super().append()\nB.append(1)\nout = []\nout.append(1)\n',
          'a.py:1:6 a.py:3:25 a.py:3:43 a.py:3:6 a.py:4:2',
          { 6, 4 },
        },
        { -- (a method that others have as a field is no rare name: `x.py()` may be that of a library)
          'src/lib.rs',
          'struct A { py: u8 } struct B { py: u8 }\nimpl A { fn py(&self) { self.py() } }\nfn f(x: X) { x.py() }\n',
          'lib.rs:1:12 lib.rs:1:29',
          { 2, 15 },
          'It is not certain',
        },
        { -- (`b.iter()` is likely one of `std`, `self.0.named()` one of what `self.0` is)
          'src/lib.rs',
          'use x::E;\nstruct A; impl A { fn iter(&self) {} fn go(&self, b: B) { self.iter(); b.iter() } }\n',
          'lib.rs:1:22 lib.rs:1:63',
          { 1, 73 },
          'It is not certain',
        },
        {
          'src/lib.rs',
          'struct A; impl A {\nfn named(&self) { self.0.named() }\n}\nfn f(a: A) { a.named() }\n',
          'lib.rs:1:3 lib.rs:3:15',
          { 1, 25 },
          'It is not certain',
        },
        {
          'src/lib.rs',
          'trait T { fn clear(&self); }\nstruct A;\nimpl T for A { fn clear(&self) { self.clear() } }\nfn u() { String::new().clear() }\n',
          'lib.rs:0:13 lib.rs:2:18 lib.rs:2:38',
          { 3, 23 },
        },
        {
          'a.ts',
          'interface S { push(): void }\nclass A implements S { push() { this.push(); } }\nfunction u(n: number[]) { n.push(); }\n',
          'a.ts:0:14 a.ts:1:23 a.ts:1:37',
          { 2, 28 },
        },
        {
          'a.cpp',
          'struct A { virtual int size(); };\nstruct B : A { int size() override { return this->size() + A::size(); } };\nint u(std::vector<int> v) { return v.size(); }\n',
          'a.cpp:0:23 a.cpp:1:19 a.cpp:1:50 a.cpp:1:62',
          { 2, 37 },
        },
      }
      for _, case in ipairs(cases) do
        local file, text, edits, use, refusal = unpack(case)
        project({ [file] = text })
        local buf = open(file)
        local row, col = edits:match(':(%d+):(%d+)')
        local err, locs, skipped =
          await(symbols.rename, buf, { tonumber(row), tonumber(col) }, 'zz')
        assert.same({ edits, 1 }, { err or fmt(locs), skipped })
        assert.matches(
          refusal or 'has 2 possible definitions',
          (await(symbols.rename, buf, use, 'zz'))
        )
        vim.cmd('silent! %bwipeout!')
      end
    end
  )

  it('does not rename an interface that adds to one of the browser', function()
    project({
      ['g.d.ts'] = 'interface Element { tip: string }\n',
      ['a.ts'] = 'export const f = (el: Element) => el.tip;\ndeclare global {\n  interface Window { mine: string }\n}\n',
    })
    local buf = open('a.ts')
    assert.equals(
      '"Element" is a type of the browser; not renaming',
      (await(symbols.rename, buf, { 0, 22 }, 'zz'))
    )
    assert.equals(
      '"Window" is a type of the browser; not renaming',
      (await(symbols.rename, buf, { 2, 12 }, 'zz'))
    )
    project({ ['a.ts'] = 'export interface Window { mine: string }\nlet w: Window;\n' })
    assert.equals(
      'a.ts:0:17 a.ts:1:7',
      fmt(select(2, await(symbols.rename, open('a.ts'), { 0, 17 }, 'zz')))
    )
  end)

  it('counts uses it cannot link when it renames an attribute, a parameter or a global', function()
    for _, case in ipairs({
      {
        'a.py',
        2,
        'a.py:1:2',
        1,
        {
          ['a.py'] = 'class C:\n  name = "c"\nx = C()\nx.name = "q"\n',
        },
      },
      {
        'a.py',
        2,
        'a.py:1:2',
        2,
        { -- what is read there belongs with it
          ['a.py'] = 'class C:\n  name = "c"\nx = C()\nx.name = "q"\nprint(x.name)\n',
        },
      },
      {
        'a.lua',
        2,
        'a.lua:1:2',
        1,
        {
          ['a.lua'] = "local C = {}\nC.name = 'c'\nfunction C.new() return setmetatable({}, { __index = C }) end\nreturn C\n",
          ['b.lua'] = "local d = require('a').new()\nd.name = 'q'\nlocal own = {}\nown.name = 1\n",
        },
      },
      {
        'a.lua',
        2,
        'a.lua:1:2',
        7,
        {
          ['a.lua'] = "local C = {}\nC.name = 'c'\nC.__index = C\nreturn C\n",
          ['b.lua'] = "local C = require('a')\nlocal a\na = C.new()\na.name = 1\nb = C.new()\nb.name = 1\n"
            .. 'local c = x or C.new()\nc.name = 1\nlocal d = setmetatable({}, C)\nd.name = 1\nlocal e = l[1]\ne.name = 1\n'
            .. 'local ok, f = pcall(C.new)\nf.name = 1\nlocal g = a\ng.name = function() end\n',
          ['plain.lua'] = 'local a\na = {}\na.name = 1\nb = b or {}\nb.name = 1\nlocal c = setmetatable({}, { __call = f })\nc.name = 1\n'
            .. 'local M = {}\nM.name = 1\nfunction M:set() self = self or M.new() self.name = 2 end\n'
            .. 'function M.new() local o = setmetatable({}, M) o.name = 3 return o end\nreturn M\n',
        },
      },
      {
        'a.py',
        14,
        'a.py:1:14 a.py:1:28',
        2,
        {
          ['a.py'] = 'class C:\n  def f(self, size): return size\nC().f(size=3)\n',
          ['b.py'] = 'import a\na.C().f(size=3)\nother(size=1)\n',
        },
      },
      {
        'a.py',
        21,
        'a.py:1:21 a.py:1:40',
        1,
        {
          ['a.py'] = 'class C:\n  def __init__(self, size): self.size = size\n',
          ['b.py'] = 'import a\na.C(size=3)\n',
        },
      },
      {
        'a.pyi',
        6,
        'a.pyi:1:6',
        3,
        { -- that of the other overload, and of the module next to the stub
          ['a.pyi'] = '@overload\ndef f(size: int): ...\n@overload\ndef f(size: str): ...\ndef g(size): ...\n',
          ['a.py'] = 'def f(size): return size\n',
        },
      },
      {
        'a.py',
        6,
        'a.py:1:6 a.py:2:23',
        1,
        { -- `startswith` of something unknown is that of a string
          ['a.py'] = 'class C:\n  def startswith(self, s): pass\n  def f(self, x): self.startswith(x); x.startswith(1)\n',
        },
      },
      {
        'a.py',
        2,
        'a.py:1:2 a.py:2:19',
        1,
        { -- while `title` is a method of strings only where it is called
          ['a.py'] = 'class C:\n  title = 1\ndef f(x): return x.title + x.title()\n',
        },
      },
      {
        'Kind.java',
        10,
        'Kind.java:1:10 Kind.java:2:41',
        1,
        { -- `Class` has an `isInstance()`, too
          ['Kind.java'] = 'class Kind {\n  boolean isInstance(Object o) { return true; }\n  boolean f(Kind k, Object o) { return k.isInstance(o) || Kind.class.isInstance(o) || of().isInstance(o); }\n}\n',
        },
      },
      {
        'Lazy.java',
        23,
        'Lazy.java:1:23 Lazy.java:2:27',
        3,
        { -- `Number` of Java declares it, too
          ['Lazy.java'] = 'class Lazy extends Number {\n  @Override public int intValue() { return 1; }\n  public long l() { return intValue(); }\n}\n',
          ['Use.java'] = 'class Use {\n  int f() { return n().intValue() + n().intValue(); }\n}\n',
        },
      },
      {
        'Base.java',
        7,
        'Base.java:1:7 Sub.java:1:17',
        1,
        { -- the use: there are two of them
          ['Base.java'] = 'class Base {\n  void run() {}\n}\n',
          ['Sub.java'] = 'class Sub extends Base {\n  @Override void run() {}\n}\n',
          ['Use.java'] = 'class Use {\n  void f() { b().run(); }\n}\n',
        },
      },
      {
        'conftest.py',
        4,
        'conftest.py:1:4',
        3,
        { -- pytest gives it to every parameter of its name
          ['conftest.py'] = '@pytest.fixture\ndef conn(): pass\ndef other(): conn = 1\n',
          ['t/test_a.py'] = 'def test_a(conn):\n    conn.go()\ndef test_b(conn): pass\n',
        },
      },
      {
        'test_a.py',
        9,
        'test_a.py:1:9',
        1,
        {
          ['conftest.py'] = '@pytest.fixture(scope="module")\ndef db(): pass\n',
          ['test_a.py'] = '\ndef test(db): pass\n',
        },
      },
      {
        'a.py',
        4,
        'a.py:1:4',
        0,
        {
          ['a.py'] = '@cache\ndef db(): pass\ndef f(db): pass\n',
        },
      },
      {
        'a.ts',
        14,
        'a.ts:1:14 a.ts:2:4 a.ts:3:5',
        1,
        {
          ['a.ts'] = '\nconst cfg = { host: 1 };\ncfg.host;\ncfg["host"];\nf()["host"];\n',
        },
      },
      {
        'a.lua',
        9,
        'a.lua:1:9 a.lua:2:3 b.lua:0:0 b.lua:1:3',
        1,
        {
          ['a.lua'] = '\nfunction Run() end\n_G.Run()\n',
          ['b.lua'] = 'Run()\n_G.Run()\nx.Run()\n',
          ['c.lua'] = 'local function f(Run) _G.Run(Run) end\n',
        },
      },
      {
        'a.lua',
        14,
        'a.lua:1:14',
        2,
        { -- the same key of a key of the same name, and the same global in another file
          ['a.lua'] = '\nrun({ env = { PATH = 1 } })\n',
          ['b.lua'] = 'run({ env = { PATH = 1 } })\nx = { env = { PATH = 1 } }\n',
          ['c.lua'] = 'local env = { PATH = 1 }\n',
        },
      },
      {
        'a.lua',
        9,
        'a.lua:1:9',
        2,
        {
          ['a.lua'] = '\nfunction Run() end\n',
          ['b.lua'] = 'function Run() end\nfunction Run() end\n',
        },
      },
      {
        'a.lua',
        3,
        'a.lua:1:3',
        2,
        {
          ['a.lua'] = 'local Run\n_G.Run = 1\n',
          ['b.lua'] = 'Run()\n_G.Run()\n',
        },
      },
      {
        'a.h',
        4,
        'a.h:1:4',
        2,
        { -- in what the parser does not read, but for comments, strings and parameters
          ['a.h'] = '\nint len(int x);\n#define ONE \\\n  len(1) + a.len // len\n#define NO "len" /* len */\n#define P(len) len\n',
          ['b.cpp'] = '/*\n#define NO len\n*/\n#define TWO (len)\n',
        },
      },
      {
        'a.c',
        15,
        'a.c:1:15',
        1,
        {
          ['a.c'] = '\nstruct s { int len; };\n#define LEN(v) ((v)->len)\n',
        },
      },
      {
        'a.hpp',
        16,
        'a.hpp:1:16 a.hpp:1:44',
        2,
        { -- `std::string` has it, too
          ['a.hpp'] = '\nstruct A { void clear(); int own() { return clear(), 1; } };\n',
          ['a.cpp'] = '#include "a.hpp"\nvoid f(std::string s, A a) { s.clear(); a.clear(); }\n',
        },
      },
      {
        'a.hpp',
        15,
        'a.cpp:1:39 a.hpp:1:15',
        1,
        { -- a field is not called, `std::string` has a method
          ['a.hpp'] = '\nstruct A { int size; };\n',
          ['a.cpp'] = '#include "a.hpp"\nint f(A a, std::string s) { return a . size + s.size(); }\n',
        },
      },
      {
        'a.h',
        8,
        'a.c:1:8 a.h:1:8',
        2,
        { -- in what C includes under a name of its own
          ['a.h'] = '\n#define ROW(x) x,\n',
          ['a.c'] = '#include "a.h"\nint f = ROW(1) 2;\n#include "rows.inc"\n',
          ['rows.inc'] = 'ROW(1) // ROW\nROW(2)\n',
        },
      },
      {
        'a.c',
        10,
        'a.c:1:10',
        1,
        {
          ['a.c'] = '\n#define F(x) ((x) + 1)\n#define NO x\n',
        },
      },
    }) do
      local file, col, edits, count, files = unpack(case)
      project(files)
      local err, locs, skipped = await(symbols.rename, open(file), { 1, col }, 'zz')
      assert.same({ edits, count }, { err or fmt(locs), skipped })
      vim.cmd('silent! %bwipeout!')
    end
  end)

  it('tells the field of a struct literal in a macro call from a variable (Rust)', function()
    project({
      ['a.rs'] = 'struct P { x: i32 }\nfn f(x: i32) { m!(P { x: x }, a::P { x, .. }, E::P { x: 1 }, |x: i32| x); }\nfn g() { json!({ x: 1 }) }\n',
    })
    local _, locs, skipped = await(symbols.rename, open('a.rs'), { 0, 11 }, 'zz')
    assert.equals('a.rs:0:11 a.rs:1:22 a.rs:1:37', fmt(locs))
    assert.equals(1, skipped) -- that of `json!`
    _, locs, skipped = await(symbols.rename, open('a.rs'), { 1, 5 }, 'zz')
    assert.equals('a.rs:1:25 a.rs:1:37 a.rs:1:5 a.rs:1:62 a.rs:1:70', fmt(locs))
    assert.same(
      { 'x: zz' },
      vim
        .iter(locs)
        :map(function(loc)
          return loc.text
        end)
        :totable()
    )
    assert.equals(0, skipped)
  end)

  it(
    'takes the block behind a condition or a type in a macro call for no struct literal (Rust)',
    function()
      for text, fields in pairs({
        ['if k == K::Open { x } else { 1 }'] = 0,
        ['if let Some(y) = K::Open { x }'] = 0,
        ['match k { _ if a => 1, _ => if K::B { x } }'] = 0,
        ['for i in Foo { x }'] = 0,
        ['|| -> Foo { x }'] = 0,
        ['if let P { x } = p { 1 }'] = 1,
        ['for P { x } in p { 1 }'] = 1,
        ['if a { 1 } else { 2 }, p == P { x }'] = 1,
      }) do
        project({ ['a.rs'] = 'fn f(x: i32) { m!(' .. text .. '); }\n' })
        local _, locs = await(symbols.rename, open('a.rs'), { 0, 5 }, 'zz')
        assert.same(
          { 2, fields },
          {
            #locs,
            #vim.tbl_filter(function(loc)
              return loc.text == 'x: zz'
            end, locs),
          },
          text
        )
        vim.cmd('silent! %bwipeout!')
      end
      project({ ['a.rs'] = 'struct Error;\nm! { enum Level { Error, Note } }\n' })
      local _, locs = await(symbols.rename, open('a.rs'), { 0, 7 }, 'zz')
      assert.is_nil(locs[2] and locs[2].text)
    end
  )

  it('renames a class in the types of JSDoc comments, and counts a property there', function()
    project({
      ['a.js'] = '/** @type {Map<string, Tree|"Tree">} Tree */\nclass Tree { size = 1 }\n/**\n * @param {(Tree: {\n *   Tree?: ns.Tree } & Tree) => 1} x\n * @property {number} size\n * @type {Tree["size"] | { size?: 1 }}\n */\nmodule.exports = Tree;\nconst s = "/** @type {Tree} */";\n',
      ['b.js'] = "const Tree = require('./a');\n/** @type {typeof Tree} */\nlet t = new Tree();\n",
      ['c.js'] = 'const { Tree } = { };\n/** @type {Tree} */\nlet t = 1;\n',
      ['d.js'] = "const Tree = require('./a');\n/** @template Tree\n * @type {Tree} */\nlet t = new Tree();\n",
      ['e.js'] = "const { Leaf } = require('./f');\n/** @param {Leaf} a @returns {Leaf} */\nnew Leaf();\n",
      ['f.js'] = 'class Leaf {}\nmodule.exports = { Leaf };\n',
      ['g.js'] = "const f = require('./f');\n/** @type {Leaf} */\nnew f.Leaf();\n",
    })
    local _, locs, skipped = await(symbols.rename, open('a.js'), { 1, 6 }, 'zz')
    assert.equals(
      'a.js:0:23 a.js:1:6 a.js:4:24 a.js:6:10 a.js:8:17 b.js:0:6 b.js:1:18 b.js:2:12 d.js:0:6 d.js:3:12',
      fmt(locs)
    )
    assert.equals(1, skipped)
    _, locs, skipped = await(symbols.rename, open('a.js'), { 1, 13 }, 'zz')
    assert.equals('a.js:1:13', fmt(locs))
    assert.equals(3, skipped)
    _, locs = await(symbols.rename, open('f.js'), { 0, 6 }, 'zz')
    assert.equals('e.js:0:8 e.js:1:12 e.js:1:30 e.js:2:4 f.js:0:6 f.js:1:19 g.js:2:6', fmt(locs))
  end)

  it('does not rename `self` of Rust, nor a `constructor` of JavaScript', function()
    project({ ['a.rs'] = 'struct A;\nimpl A { fn me(&self) -> &A { self } }\n' })
    assert.equals(
      'No symbol under the cursor',
      (await(symbols.rename, open('a.rs'), { 1, 16 }, 'zz'))
    )
    assert.is_nil(symbols.prepare_rename(open('a.rs'), { 1, 16 }))
    project({ ['c.js'] = 'class A { constructor() {} }\n' })
    assert.is_nil(symbols.prepare_rename(open('c.js'), { 0, 12 }))
    project({ ['a.js'] = 'function f() { const package = 1; return package }\n' }) -- reserved in strict code only
    assert.equals(
      'a.js:0:21 a.js:0:41',
      fmt(select(2, await(symbols.rename, open('a.js'), { 0, 21 }, 'zz')))
    )
  end)

  it(
    'leaves the keyword arguments of a constructor when it renames an attribute (Python)',
    function()
      project({
        ['a.py'] = 'class S:\n  def __init__(self, size=0): self.size = size\nclass T(S): pass\nclass D:\n  size: int\n',
        ['b.py'] = 'import a\nfrom a import S, T, D\nS(size=1).size\nT(size=1)\na.S(size=1)\nS.size\nD(size=1)\n',
      })
      local _, locs, skipped = await(symbols.rename, open('a.py'), { 1, 35 }, 'zz')
      assert.equals('a.py:1:35 b.py:5:2', fmt(locs))
      assert.equals(5, skipped) -- three arguments, `S(..).size` and that of the other class
      assert.equals(
        'a.py:4:2 b.py:6:2',
        fmt(select(2, await(symbols.rename, open('a.py'), { 4, 2 }, 'zz')))
      )
      assert.matches(
        '^It is not certain what "size" is here',
        (await(symbols.rename, open('b.py'), { 2, 2 }, 'zz'))
      )
    end
  )

  it(
    'refuses to rename a method that something of unknown type most likely has from the language (Python)',
    function()
      project({ ['a.py'] = 'class C:\n  def strip(self): pass\ndef f(x):\n  x.strip()\n' })
      assert.matches(
        '^It is not certain what "strip" is here',
        (await(symbols.rename, open('a.py'), { 3, 4 }, 'zz'))
      )
    end
  )

  it('refuses to rename what is set in a module from outside the project (Python)', function()
    project({ ['a.py'] = 'import warnings\ndef f(x): pass\nwarnings.show = f\nwarnings.show()\n' })
    for row = 2, 3 do
      assert.matches(
        '^No definition of "show" found',
        (await(symbols.rename, open('a.py'), { row, 9 }, 'zz'))
      )
    end
  end)

  it(
    'refuses to give a variable in a format string the name of an argument there (Rust)',
    function()
      for _, case in ipairs({
        { 'let x = 1; println!("{x} {y}", y = 2);' },
        { 'let x = 1; println!("{:x$} {y}", 0, y = 2);' },
        { 'let x = 1; println!("{}", y = 2); println!("{x}");', 'a.rs:0:13 a.rs:0:54' }, -- an argument of another macro
      }) do
        project({ ['a.rs'] = 'fn f() { ' .. case[1] .. ' }\n' })
        local err, locs = await(symbols.rename, open('a.rs'), { 0, 13 }, 'y')
        assert.equals(case[2] or '"y" is already used in the same scope', err or fmt(locs))
        vim.cmd('silent! %bwipeout!')
      end
      project({
        ['a.rs'] = 'pub const FOO: u8 = 1;\n',
        ['b.rs'] = 'use crate::a::FOO;\nfn f() { println!("{FOO} {BAR}", BAR = 2); }\n',
      })
      assert.matches(
        '"BAR" is already used in the same scope in .*b.rs',
        (await(symbols.rename, open('a.rs'), { 0, 10 }, 'BAR'))
      )
    end
  )

  it('follows an edited tsconfig', function()
    local index = require('nvim-treesitter-locals.index')
    project({
      ['tsconfig.json'] = '{ "extends": "./base.json" }',
      ['base.json'] = '{ "compilerOptions": { "paths": { "@/*": ["./one/*"] } } }',
      ['one/x.ts'] = 'export const a = 1;\n',
      ['two/x.ts'] = 'export const a = 2;\n',
      ['main.ts'] = "import { a } from '@/x';\n",
      ['go.mod'] = 'module old\n',
      ['lib/lib.go'] = 'package lib\n',
      ['main.go'] = 'package main\n',
    })
    local function resolve(from, path)
      return vim.tbl_keys(index.resolve(
        await(function(cb)
          index.update(root, cb, true)
        end),
        root .. from,
        path
      ))
    end
    assert.same({ root .. '/one/x.ts' }, resolve('/main.ts', '@/x'))
    assert.same({}, resolve('/main.go', 'brandnew/lib'))
    vim.fn.writefile(
      { '{ "compilerOptions": { "paths": { "@/*": ["./two/*"] } } }' },
      root .. '/base.json'
    )
    assert.same({ root .. '/two/x.ts' }, resolve('/main.ts', '@/x'))
    vim.fn.writefile({ '{ "name": "pkg" }' }, root .. '/lib/package.json')
    vim.fn.writefile({ '' }, root .. '/lib/index.ts')
    assert.same({ root .. '/lib/index.ts' }, resolve('/main.ts', 'pkg'))
    vim.fn.writefile({ '{ "name": "renamed" }' }, root .. '/lib/package.json')
    assert.same({}, resolve('/main.ts', 'pkg'))
    vim.fn.writefile({ 'module brandnew' }, root .. '/go.mod')
    assert.same({ root .. '/lib/lib.go' }, resolve('/main.go', 'brandnew/lib'))
  end)

  --- What `move.edits` makes of a project: the text of the files it edits, and its answer.
  --- With `late` the files are moved on disk before it is asked.
  local function moved(files, moves, late)
    local index = require('nvim-treesitter-locals.index')
    project(files)
    local paths = {}
    local olds = vim.tbl_keys(moves)
    table.sort(olds, function(a, b) -- a folder before what goes into it
      return #a < #b or #a == #b and a < b
    end)
    for _, old in ipairs(olds) do
      local new = moves[old]
      paths[root .. '/' .. old] = root .. '/' .. new
      if late then
        vim.fn.mkdir(vim.fs.dirname(root .. '/' .. new), 'p')
        assert.equals(0, vim.fn.rename(root .. '/' .. old, root .. '/' .. new))
      end
    end
    local move = require('nvim-treesitter-locals.move').edits(
      await(function(cb)
        index.update(root, cb, true)
      end),
      paths
    )
    local out = {}
    for file, edits in pairs(move.edits) do
      local name = file:sub(#root + 2)
      local lines = vim.split(files[name], '\n')
      for i = #edits, 1, -1 do
        local e = edits[i]
        lines[e.row + 1] = lines[e.row + 1]:sub(1, e.col)
          .. e.text
          .. lines[e.row + 1]:sub(e.end_col + 1)
      end
      out[name] = table.concat(lines, '\n')
    end
    return out, move
  end

  it('respells imports of a moved file', function()
    -- name, files, moves, text of the edited files
    local cases = {
      {
        'python: the names it is bound to follow',
        {
          ['helper.py'] = 'def greet(): pass\n',
          ['pkg/__init__.py'] = '',
          ['pkg/util.py'] = 'def go(): pass\n',
          ['pkg/near.py'] = 'from .util import go\nfrom . import util\nutil.go()\n',
          ['a.py'] = 'import helper\nhelper.greet(helper=1)\ndef f():\n    return helper.greet\n',
          ['b.py'] = 'from helper import greet\nimport helper as h\n',
          ['c.py'] = 'from pkg import util\nfrom pkg import util as u\nutil.go()\n',
          ['d.py'] = 'import pkg.util\nimport pkg\npkg.util.go(pkg)\n',
          ['e.py'] = 'import a\na.f(helper=1)\n', -- a keyword argument is no use of `a.helper`
        },
        { ['helper.py'] = 'aid.py', ['pkg/util.py'] = 'pkg/tool.py' },
        {
          ['a.py'] = 'import aid\naid.greet(helper=1)\ndef f():\n    return aid.greet\n',
          ['b.py'] = 'from aid import greet\nimport aid as h\n',
          ['c.py'] = 'from pkg import tool\nfrom pkg import tool as u\ntool.go()\n',
          ['d.py'] = 'import pkg.tool\nimport pkg\npkg.tool.go(pkg)\n',
          ['pkg/near.py'] = 'from .tool import go\nfrom . import tool\ntool.go()\n',
        },
      },
      {
        'python: a folder, and a file that goes to another package',
        {
          ['old/__init__.py'] = '',
          ['old/a.py'] = 'from .b import x\nfrom . import b\n',
          ['old/b.py'] = 'x = 1\n',
          ['lib/__init__.py'] = '',
          ['lib/one.py'] = 'from . import two\n',
          ['lib/two.py'] = '',
          ['m.py'] = 'import old.a\nfrom old import a, b\nold.a.x(old.a)\nfrom lib import one\nfrom lib.one import two\n',
        },
        { old = 'new', ['lib/one.py'] = 'new/one.py' },
        {
          ['m.py'] = 'import new.a\nfrom new import a, b\nnew.a.x(new.a)\nfrom new import one\nfrom new.one import two\n',
        },
        1, -- `lib` and `new` are packages of their own, `..` leads out of both
      },
      {
        'python: a name of the package that is not the module, and one of a class',
        {
          ['pkg/__init__.py'] = 'from .util import util\nfrom . import run\n',
          ['pkg/util.py'] = 'def util(): pass\n',
          ['pkg/run.py'] = '',
          ['m.py'] = 'from pkg import util\nutil()\nfrom pkg import run\nrun.x\n',
          ['helper.py'] = '',
          ['c.py'] = 'import helper\nclass Cfg:\n    log = helper.make()\n    lvl = helper.level\n',
          ['d.py'] = 'import helper\nclass Cfg:\n    def f(self):\n        self.log = helper.make()\n',
        },
        { ['pkg/util.py'] = 'pkg/tool.py', ['pkg/run.py'] = 'pkg/go.py', ['helper.py'] = 'log.py' },
        {
          ['pkg/__init__.py'] = 'from .tool import util\nfrom . import go as run\n',
          ['m.py'] = 'from pkg import util\nutil()\nfrom pkg import go\ngo.x\n',
          ['c.py'] = 'import log as helper\nclass Cfg:\n    log = helper.make()\n    lvl = helper.level\n',
          ['d.py'] = 'import log\nclass Cfg:\n    def f(self):\n        self.log = log.make()\n',
        },
      },
      {
        'python: a package whose modules import each other by their full names',
        {
          ['pkg/__init__.py'] = '',
          ['pkg/util.py'] = 'z = 1\n',
          ['pkg/m.py'] = 'import pkg.util\npkg.util.z\n',
          ['main.py'] = 'import pkg.m\npkg.m.z\n',
        },
        { pkg = 'lib' },
        { ['pkg/m.py'] = 'import lib.util\nlib.util.z\n', ['main.py'] = 'import lib.m\nlib.m.z\n' },
      },
      {
        'python: files that go to a folder together, which the edits make a package, or not',
        {
          ['main.py'] = 'from c import c\n',
          ['a.py'] = 'g = 1\n',
          ['c.py'] = 'from a import g\nc = g\n',
          ['run.py'] = 'import dep\n',
          ['dep.py'] = '',
          ['app/logging.py'] = 'import logging\ndef setup(): pass\n',
          ['app/main.py'] = 'from app.logging import setup\n',
        },
        {
          ['a.py'] = 'x/a.py',
          ['c.py'] = 'x/c.py',
          ['run.py'] = 'bin/run.py',
          ['dep.py'] = 'bin/dep.py',
          ['app/logging.py'] = 'lib/logging.py',
        },
        {
          ['main.py'] = 'from x.c import c\n',
          ['c.py'] = 'from x.a import g\nc = g\n',
          ['app/main.py'] = 'from lib.logging import setup\n',
        },
      },
      {
        'python: imports in a class body, and in a function of the package',
        {
          ['p/__init__.py'] = 'def make():\n    from .auth import auth\n    return auth()\n',
          ['p/auth.py'] = 'def auth(): pass\nkey = 1\n',
          ['helper.py'] = '',
          ['c.py'] = 'class C:\n    from p import auth\n    import helper\nx.helper(C.auth.key)\n',
          ['m.py'] = 'from p import make, auth\nauth.key\n',
        },
        { ['p/auth.py'] = 'p/login.py', ['helper.py'] = 'aid.py' },
        {
          ['p/__init__.py'] = 'def make():\n    from .login import auth\n    return auth()\n',
          ['c.py'] = 'class C:\n    from p import login as auth\n    import aid as helper\nx.helper(C.auth.key)\n',
          ['m.py'] = 'from p import make, login\nlogin.key\n',
        },
      },
      {
        'python: a module the index does not know, in a folder that moves',
        {
          ['p/__init__.py'] = 'from p._version import version\nimport os.path\n',
          ['p/_version.so'] = '',
          ['p/_speed.so'] = '',
          ['n/a.py'] = '',
          ['m.py'] = 'import p._speed\np._speed.f\nfrom n._speed import f\n',
        },
        { p = 'q', n = 'o' },
        {
          ['p/__init__.py'] = 'from q._version import version\nimport os.path\n',
          ['m.py'] = 'import q._speed\nq._speed.f\nfrom n._speed import f\n',
        },
        1, -- `n` has no `__init__.py`: the rest of it may be elsewhere
      },
      {
        'typescript: extension, alias, index and quotes as they were written',
        {
          ['tsconfig.json'] = '{ "compilerOptions": { "paths": { "@/*": ["./src/*"] } } }',
          ['src/dep.ts'] = 'export const d = 1;\n',
          ['src/style.css'] = '',
          ['src/types.d.ts'] = '',
          ['src/util.ts'] = "import { d } from './dep';\nimport './style.css';\nimport './types.js';\nexport const u = d;\n",
          ['src/ui/index.ts'] = "import { d } from '../dep';\nexport const i = d;\n",
          ['src/a.ts'] = "import { u } from './util';\nexport * from \"./util.js\";\nimport { i } from './ui';\nimport('@/util');\n",
          ['src/ui/i.module.css'] = '',
          ['b.ts'] = "import { u } from '@/util';\nimport { i } from '@/ui';\nimport s from '@/ui/i.module.css?raw';\nimport W from './src/util?worker';\n",
        },
        { ['src/util.ts'] = 'src/lib/tool.ts', ['src/ui'] = 'src/view' },
        {
          ['src/a.ts'] = "import { u } from './lib/tool';\nexport * from \"./lib/tool.js\";\nimport { i } from './view';\nimport('@/lib/tool');\n",
          ['src/util.ts'] = "import { d } from '../dep';\nimport '../style.css';\nimport '../types.js';\nexport const u = d;\n",
          ['b.ts'] = "import { u } from '@/lib/tool';\nimport { i } from '@/view';\nimport s from '@/view/i.module.css?raw';\nimport W from './src/lib/tool?worker';\n",
        },
      },
      {
        'typescript: a declaration file, and a stylesheet that has one',
        {
          ['types.d.ts'] = 'export interface A {}\n',
          ['a.css'] = '',
          ['a.css.d.ts'] = '',
          ['m.ts'] = "import { A } from './types';\nimport './types.js';\nimport './a.css';\n",
        },
        { ['types.d.ts'] = 'lib/t.d.ts', ['m.ts'] = 'src/m.ts' },
        { ['m.ts'] = "import { A } from '../lib/t';\nimport '../lib/t.js';\nimport '../a.css';\n" },
      },
      {
        'typescript: a declaration file imported with its `.d`',
        {
          ['types.d.ts'] = 'export interface A {}\n',
          ['m.ts'] = "import { A } from './types.d';\nimport './types';\nimport './types.d.ts';\n",
        },
        { ['types.d.ts'] = 'types2.d.ts' },
        {
          ['m.ts'] = "import { A } from './types2.d';\nimport './types2';\nimport './types2.d.ts';\n",
        },
      },
      {
        'lua: from `lua/`, with dots or slashes',
        {
          ['lua/a/b.lua'] = 'return {}\n',
          ['lua/a/init.lua'] = "return require('a.b')\n",
          ['m.lua'] = "local b = require('a.b')\nlocal a = require \"a\"\nlocal c = require('a/b')\n",
          ['n.lua'] = "local a = require('a.init')\nif pcall(require, 'a.b') then end\n",
        },
        { ['lua/a/b.lua'] = 'lua/a/x/c.lua', ['lua/a/init.lua'] = 'lua/z/init.lua' },
        {
          ['lua/a/init.lua'] = "return require('a.x.c')\n",
          ['m.lua'] = "local b = require('a.x.c')\nlocal a = require \"z\"\nlocal c = require('a/x/c')\n",
          ['n.lua'] = "local a = require('z.init')\nif pcall(require, 'a.x.c') then end\n",
        },
      },
      {
        'python: a name that others reach through `from pkg import module`',
        {
          ['p/__init__.py'] = '',
          ['p/a.py'] = 'from . import b\n',
          ['p/b.py'] = 'c = 1\n',
          ['n.py'] = 'from p import a\na.b.c\n',
        },
        { ['p/b.py'] = 'p/z.py' },
        { ['p/a.py'] = 'from . import z as b\n' },
      },
      {
        'c: next to the file, from the root, and under an include directory',
        {
          ['src/dep.h'] = '',
          ['src/util.h'] = '#include "dep.h"\n#include "gen.inc"\n#include <stdio.h>\n',
          ['src/gen.inc'] = '',
          ['src/a.c'] = '#include "util.h"\n#include "./util.h"\n#include <string.h>\n',
          ['main.c'] = '#include "src/util.h"\n  #  include <src/util.h> // it\n',
          ['include/lib/list.h'] = '',
          ['include/top.h'] = '',
          ['src/b.c'] = '#include "lib/list.h"\n#include <lib/list.h>\n#include <top.h>\n',
        },
        {
          ['src/util.h'] = 'src/in/tool.h',
          ['include/lib/list.h'] = 'include/lib/x/vec.h',
          ['include/top.h'] = 'include/up.h',
        },
        {
          ['src/util.h'] = '#include "../dep.h"\n#include "../gen.inc"\n#include <stdio.h>\n',
          ['src/a.c'] = '#include "in/tool.h"\n#include "./in/tool.h"\n#include <string.h>\n',
          ['main.c'] = '#include "src/in/tool.h"\n  #  include <src/in/tool.h> // it\n',
          ['src/b.c'] = '#include "lib/x/vec.h"\n#include <lib/x/vec.h>\n#include <up.h>\n',
        },
      },
      {
        'c: an include in angle brackets stays when its file moves; includes in a list, a struct and a class',
        {
          ['include/mylib.h'] = '#include <mylib/core.h>\n',
          ['include/mylib/core.h'] = '',
          ['src/a.c'] = '#include <sys/queue.h>\nint t[] = {\n#include "t.inc"\n};\nint n[] = {\n#include "t.inc"\n#include "t.inc"\n  0\n};\nconst char *q =\n#include "t.inc"\n"y";\nstruct s {\n# include "t.inc" // it\n};\n',
          ['src/sys/queue.h'] = '',
          ['src/t.inc'] = '',
          ['b.cpp'] = 'class X { public:\n#include "src/t.inc"  \n  int z; };\n',
        },
        {
          ['include/mylib.h'] = 'include/compat/mylib.h',
          ['src/a.c'] = 'src/core/a.c',
          ['src/t.inc'] = 'src/u.inc',
        },
        {
          ['src/a.c'] = '#include <sys/queue.h>\nint t[] = {\n#include "../u.inc"\n};\nint n[] = {\n#include "../u.inc"\n#include "../u.inc"\n  0\n};\nconst char *q =\n#include "../u.inc"\n"y";\nstruct s {\n# include "../u.inc" // it\n};\n',
          ['b.cpp'] = 'class X { public:\n#include "src/u.inc"  \n  int z; };\n',
        },
      },
      {
        'cpp: a namespace called like the file, and a folder that moves',
        {
          ['main.hpp'] = '',
          ['net/a.hpp'] = '#include "../main.hpp"\n#include "in.hpp"\n',
          ['net/in.hpp'] = '',
          ['util.hpp'] = 'namespace util { int f(); }\n',
          ['a.cpp'] = '#include "net/a.hpp"\n#include "util.hpp"\nusing util::f;\nusing namespace util;\nnamespace u = util;\n',
        },
        { net = 'lib/web', ['util.hpp'] = 'tool.hpp' },
        {
          ['net/a.hpp'] = '#include "../../main.hpp"\n#include "in.hpp"\n',
          ['a.cpp'] = '#include "lib/web/a.hpp"\n#include "tool.hpp"\nusing util::f;\nusing namespace util;\nnamespace u = util;\n',
        },
      },
      {
        'zig: paths, never packages, wherever the import stands',
        {
          ['src/zig/util.zig'] = 'const d = @import("../dep.zig");\nconst c = @import("conf.zon");\n',
          ['src/zig/conf.zon'] = '',
          ['src/dep.zig'] = '',
          ['src/std.zig'] = '',
          ['src/pkg.zig'] = '',
          ['build.zig'] = 'const m = b.addModule("pkg", .{ .root_source_file = b.path("src/pkg.zig") });\n',
          ['src/c.zig'] = 'const p = @import("pkg");\n',
          ['src/zig/a.zig'] = 'const std = @import("std");\nconst f = @import("util.zig").f;\nconst g = @import("./util.zig");\nconst h = g.h;\n',
          ['src/b.zig'] = 'const T = if (x) @import("zig/util.zig") else @import("std");\ntest {\n    _ = @import("zig/util.zig");\n}\n',
        },
        {
          ['src/zig/util.zig'] = 'src/tool.zig',
          ['src/std.zig'] = 'src/my.zig',
          ['src/pkg.zig'] = 'src/zig/pkg.zig',
        },
        {
          ['src/zig/util.zig'] = 'const d = @import("dep.zig");\nconst c = @import("zig/conf.zon");\n',
          ['src/zig/a.zig'] = 'const std = @import("std");\nconst f = @import("../tool.zig").f;\nconst g = @import("../tool.zig");\nconst h = g.h;\n',
          ['src/b.zig'] = 'const T = if (x) @import("tool.zig") else @import("std");\ntest {\n    _ = @import("tool.zig");\n}\n',
        },
      },
    }
    for _, case in ipairs(cases) do
      local name, files, moves, expected, skipped = unpack(case)
      for _, late in ipairs({ false, true }) do
        local out, move = moved(files, moves, late)
        assert.same(expected, out, name)
        assert.same({ skipped or 0, {}, {} }, { move.skipped, move.captured, move.configs }, name)
      end
    end
  end)

  it('leaves imports alone it is not sure of', function()
    local out, move = moved({
      ['main.py'] = 'import logging\nlogging.info(1)\n',
      ['app/logging.py'] = '',
    }, { ['app/logging.py'] = 'app/log.py' })
    assert.same({}, out)
    assert.equals(1, move.skipped)

    -- modules of a folder that is a package, with or without `__init__.py`, do not see each other by
    -- their bare names; also when the edits of the explorer are there already
    for _, dir in ipairs({ 'app', 'src' }) do
      for _, name in ipairs({ 'logging', 'log' }) do
        out, move = moved({
          [dir .. '/logging.py'] = 'import logging\ndef setup(): pass\n',
          [dir .. '/main.py'] = ('import logging\nfrom %s.%s import setup\n'):format(dir, name),
          [dir .. '/db.py'] = 'from logging import INFO\n',
        }, { [dir .. '/logging.py'] = dir .. '/log.py' }, name == 'log')
        assert.same(
          name == 'logging'
              and {
                [dir .. '/main.py'] = ('import logging\nfrom %s.log import setup\n'):format(dir),
              }
            or {},
          out
        )
        assert.equals(2, move.skipped)
      end
    end

    -- names and modules the package does not have: an installed one is meant
    out, move = moved({
      ['alembic/__init__.py'] = 'def mine(): pass\n',
      ['alembic/env.py'] = 'from alembic import context\nfrom alembic.config import Config\nfrom alembic import mine\n',
      ['redis.py'] = 'def mine(): pass\n',
      ['m.py'] = 'from redis import Redis\nfrom redis import mine\n',
    }, { alembic = 'migrations', ['redis.py'] = 'cache.py' })
    assert.same({
      ['alembic/env.py'] = 'from alembic import context\nfrom alembic.config import Config\nfrom migrations import mine\n',
      ['m.py'] = 'from redis import Redis\nfrom cache import mine\n',
    }, out)
    assert.equals(3, move.skipped)

    -- nothing is there: what it meant has moved, too, and may be next to the file again
    for i, files in ipairs({ {}, { ['x/a.ts'] = '', ['x/a.py'] = '' } }) do
      files['c.ts'], files['c.py'] = "import './a';\n", 'from .a import g\n'
      out, move = moved(files, { ['c.ts'] = 'x/c.ts', ['c.py'] = 'x/c.py' })
      assert.same({}, out)
      assert.equals(i == 1 and 2 or 0, move.skipped)
    end

    -- the new name is taken, or others know the module by the old one
    out, move = moved({
      ['helper.py'] = 'import random\n',
      ['a.py'] = 'import helper\ndef f(random):\n    return helper.x(random)\n',
      ['b.py'] = 'import random\n',
      ['c.py'] = 'import helper\n',
      ['d.py'] = 'from c import helper\n',
    }, { ['helper.py'] = 'random.py' })
    assert.same({
      ['a.py'] = 'import random as helper\ndef f(random):\n    return helper.x(random)\n',
      ['c.py'] = 'import random as helper\n',
    }, out)
    assert.same({ root .. '/b.py', root .. '/helper.py' }, move.captured)

    -- `import *` may bind the name to something else; a module reached through its package
    out, move = moved({
      ['pkg/__init__.py'] = 'from .util import *\n',
      ['pkg/util.py'] = 'def util(): pass\n',
      ['a.py'] = 'from pkg import util\nutil()\n',
      ['b.py'] = 'import pkg.util\npkg.util()\n',
      ['c.py'] = 'import pkg\npkg.util.x\npkg.util.y\n',
      ['d.py'] = 'import pkg as p\np.util.x\n',
    }, { ['pkg/util.py'] = 'pkg/tool.py' })
    assert.same({ ['pkg/__init__.py'] = 'from .tool import *\n' }, out)
    assert.equals(4, move.skipped)

    -- a name that importing the submodule binds in the package; a package that is another one now
    out, move = moved({
      ['pkg/__init__.py'] = 'from .events import *\n__all__ = events.__all__\n',
      ['pkg/events.py'] = '__all__ = ()\n',
      ['helper.py'] = '',
      ['m.py'] = 'from logging.handlers import SysLogHandler\nimport os.path\n',
    }, { ['pkg/events.py'] = 'pkg/loop.py', ['helper.py'] = 'logging.py' })
    assert.same({ ['pkg/__init__.py'] = 'from .loop import *\n__all__ = events.__all__\n' }, out)
    assert.equals(1, move.skipped)
    assert.same({ root .. '/m.py' }, move.captured)

    -- a statement that would have to be split, and a config that names the file
    out, move = moved({
      ['pkg/__init__.py'] = '',
      ['pkg/a.py'] = '',
      ['pkg/b.py'] = '',
      ['m.py'] = 'from pkg import a, b\n',
      ['tsconfig.json'] = '{ "extends": "./base.json" }',
      ['base.json'] = '{ "compilerOptions": { "paths": { "@button": ["./src/Button"] } } }',
      ['src/Button.ts'] = '',
      ['m.ts'] = "import '@button';\n",
    }, { ['pkg/a.py'] = 'a.py', ['src/Button.ts'] = 'src/Knob.ts' })
    assert.same({}, out)
    assert.equals(2, move.skipped)
    assert.same({ root .. '/base.json' }, move.configs)

    -- a folder without `__init__.py` may be an installed package; files the index does not know
    out, move = moved({
      ['logging/setup.py'] = 'def run(): pass\n',
      ['m.py'] = 'import logging\nlogging.info(1)\nfrom logging import INFO\nfrom logging import setup, INFO\n',
      ['n.py'] = 'from logging.setup import run\n',
      ['p/__init__.py'] = '',
      ['p/d.py'] = 'from ._speed import f\nfrom . import _speed\n',
      ['p/_speed.so'] = '',
      ['lua/a/m.lua'] = "local x = require('a.ffi_gen')\n",
    }, { logging = 'logs', ['p/_speed.so'] = 'p/_fast.so', ['lua/a'] = 'lua/z' })
    assert.same({ ['n.py'] = 'from logs.setup import run\n' }, out)
    assert.equals(6, move.skipped)

    -- a stylesheet that moves without the file that declares it
    out, move = moved(
      { ['a.css'] = '', ['a.css.d.ts'] = '', ['m.ts'] = "import './a.css';\n" },
      { ['a.css'] = 'b.css' }
    )
    assert.same({}, out)
    assert.equals(1, move.skipped)

    -- a system header, two files an include may mean, one that leaves its include directory
    out, move = moved(
      {
        ['src/string.h'] = '',
        ['src/a.c'] = '#include <string.h>\n#include "string.h"\n',
        ['one/lib/list.h'] = '',
        ['two/lib/list.h'] = '',
        ['one/b.c'] = '#include "lib/list.h"\n',
        ['src/c.c'] = '#include "lib/list.h"\n',
        ['include/x/y.h'] = '',
        ['src/d.c'] = '#include "x/y.h"\n',
        ['src/e.c'] = '#include "z.h"\n#include <stdlib.h>\n',
        ['include/z.h'] = '',
      },
      {
        ['src/string.h'] = 'src/text.h',
        ['two/lib/list.h'] = 'two/lib/vec.h',
        ['include/x/y.h'] = 'src/x.h',
        ['one/b.c'] = 'one/z.h',
      }
    )
    assert.same({ ['src/a.c'] = '#include <string.h>\n#include "text.h"\n' }, out)
    assert.equals(3, move.skipped)
    assert.same({ root .. '/src/e.c' }, move.captured)

    -- in angle brackets: never the file next to it, one of two, a system header, out of its directory
    for _, late in ipairs({ false, true }) do
      out, move = moved(
        {
          ['include/mylib/x.h'] = '',
          ['src/mylib/x.h'] = '',
          ['src/a.c'] = '#include <mylib/x.h>\n#include "mylib/x.h"\n',
          ['src/net/if.h'] = '',
          ['src/m.c'] = '#include <net/if.h>\n#include "net/if.h"\n',
          ['include/mylib/core.h'] = '',
          ['include/mylib.h'] = '#include <mylib/core.h>\n',
        },
        {
          ['src/mylib/x.h'] = 'src/mylib/priv.h',
          ['src/net/if.h'] = 'src/net/iface.h',
          ['include/mylib/core.h'] = 'src/core.h',
        },
        late
      )
      assert.same({
        ['src/a.c'] = '#include <mylib/x.h>\n#include "mylib/priv.h"\n',
        ['src/m.c'] = '#include <net/if.h>\n#include "net/iface.h"\n',
      }, out)
      assert.equals(3, move.skipped)

      -- files the index does not list, and a file that moves next to another header of that name
      out, move = moved(
        {
          ['include/lib/ops.def'] = '',
          ['include/lib/Core'] = '',
          ['include/one.def'] = '',
          ['src/a.c'] = '#include "lib/ops.def"\n#include <lib/Core>\n#include "one.def"\n#include <lib/none.h>\n',
          ['include/util.h'] = '',
          ['tests/util.h'] = '',
          ['src/b.c'] = '#include "util.h"\n',
        },
        {
          ['include/lib'] = 'include/lob',
          ['include/one.def'] = 'include/two.def',
          ['src/b.c'] = 'tests/b.c',
        },
        late
      )
      assert.same({}, out)
      assert.equals(4, move.skipped)
    end
  end)

  --- Our client, attached to a file of a project.
  local function served(files, file)
    project(files)
    require('nvim-treesitter-locals').setup({ cross_file = true, lsp = true })
    return assert(vim.lsp.get_clients({ bufnr = open(file), name = 'ts-locals' })[1])
  end

  local function renames(old, new)
    return {
      files = {
        {
          oldUri = vim.uri_from_fname(root .. '/' .. old),
          newUri = vim.uri_from_fname(root .. '/' .. new),
        },
      },
    }
  end

  local function text(file)
    return table.concat(symbols.read_lines(root .. '/' .. file, nil, 0, 100), '\n')
  end

  it('updates imports when an explorer renames a file', function()
    local files = {
      ['src/dep.ts'] = 'export const d = 1;\n',
      ['src/util.ts'] = "import { d } from './dep';\nexport const u = d;\n",
      ['src/more.ts'] = "import { d } from './dep';\nexport const m = d;\n",
      ['main.ts'] = "import { u } from './src/util'; import { m } from './src/more';\n",
    }
    local moves = { { 'src/util.ts', 'src/lib/tool.ts' }, { 'src/more.ts', 'src/lib/extra.ts' } }
    -- what the explorer does with our edits before the move; how often it reports afterwards
    for _, case in ipairs({ { 'apply', 1 }, { 'none', 1 }, { 'late', 1 }, { 'apply', 2 } }) do
      local before, times = unpack(case)
      local name, late = before .. times, {}
      local client = served(files, 'main.ts')
      assert.is_true(vim.iter(client.workspace_folders):any(function(folder)
        return folder.uri == vim.uri_from_fname(root) -- oil.nvim asks nobody else
      end))
      vim.cmd.edit(root .. '/src/util.ts')
      vim.fn.mkdir(root .. '/src/lib')
      for _, move in ipairs(moves) do
        if before == 'apply' then
          local reply =
            assert(client:request_sync('workspace/willRenameFiles', renames(unpack(move)), 5000, 0))
          assert.same(
            { vim.uri_from_fname(root .. '/main.ts') },
            vim.tbl_keys(reply.result.changes),
            name
          )
          vim.lsp.util.apply_workspace_edit(reply.result, 'utf-8')
        elseif before == 'late' then
          client:request('workspace/willRenameFiles', renames(unpack(move)), function(_, result)
            late[#late + 1] = result
          end, 0)
        end
        assert.equals(0, vim.fn.rename(root .. '/' .. move[1], root .. '/' .. move[2]))
      end
      vim.cmd('silent! bwipeout! ' .. root .. '/src/util.ts')
      for _ = 1, times do
        for _, move in ipairs(moves) do
          client:notify('workspace/didRenameFiles', renames(unpack(move)))
        end
      end
      local function result()
        return { text('main.ts'), text('src/lib/tool.ts'), text('src/lib/extra.ts') }
      end
      local expected = {
        "import { u } from './src/lib/tool'; import { m } from './src/lib/extra';",
        "import { d } from '../dep';\nexport const u = d;",
        "import { d } from '../dep';\nexport const m = d;",
      }
      vim.wait(5000, function()
        return vim.deep_equal(expected, result())
      end)
      vim.wait(200) -- for an edit too many
      assert.same(expected, result(), name)
      assert.same(before == 'late' and { {}, {} } or {}, late) -- the client would apply it on top
      vim.cmd('silent! %bwipeout!')
    end
  end)

  --- Rename a file as snacks.nvim does, which throws its buffer away. Returns what we told the user.
  ---@param hurry? boolean do not wait for what we do after the rename
  local function explore(client, old, new, unannounced, hurry)
    local told, notify = {}, vim.notify
    vim.notify = function(msg)
      told[#told + 1] = msg
    end
    local reply = unannounced and { result = {} }
      or client:request_sync('workspace/willRenameFiles', renames(old, new), 5000, 0)
    local ok, err = pcall(vim.lsp.util.apply_workspace_edit, reply.result, 'utf-8')
    vim.fn.mkdir(vim.fs.dirname(root .. '/' .. new), 'p')
    assert.equals(0, vim.fn.rename(root .. '/' .. old, root .. '/' .. new))
    vim.cmd('silent! bwipeout! ' .. root .. '/' .. old)
    client:notify('workspace/didRenameFiles', renames(old, new))
    vim.wait(hurry and 0 or 1000, function()
      return #told > 0
    end)
    vim.notify = notify
    assert.is_true(ok, err)
    return table.concat(told, ' ')
  end

  it(
    'updates the includes of a C++ file and the imports of a Zig file an explorer moves',
    function()
      local client = served({
        ['src/util.h'] = '#include "dep.h"',
        ['src/dep.h'] = '',
        ['a.cpp'] = '#include "src/util.h"',
        ['m.zig'] = 'const u = @import("src/util.zig");',
        ['src/util.zig'] = 'const d = @import("dep.zig");',
        ['src/dep.zig'] = '',
      }, 'a.cpp')
      explore(client, 'src/util.h', 'src/in/tool.h')
      explore(client, 'src/util.zig', 'src/in/tool.zig')
      assert.same({
        '#include "src/in/tool.h"',
        '#include "../dep.h"',
        'const u = @import("src/in/tool.zig");',
        'const d = @import("../dep.zig");',
      }, { text('a.cpp'), text('src/in/tool.h'), text('m.zig'), text('src/in/tool.zig') })
    end
  )

  it('edits a file at the positions its buffer has', function()
    local import = "import { u } from './util';"
    local client = served({
      ['util.ts'] = '',
      ['main.ts'] = '',
      ['bom.ts'] = '\239\187\191' .. import,
      ['latin1.ts'] = '/* \233\233 */ ' .. import,
      ['m.py'] = 'import h; x = "\233"; h.g()',
      ['h.py'] = '',
      ['again.ts'] = import,
      ['stale.ts'] = import,
    }, 'main.ts')
    vim.cmd.edit(root .. '/again.ts')
    await(symbols.references, 0, { 0, 9 })
    local tick = vim.b.changedtick
    vim.cmd.bwipeout()
    vim.fn.writefile({ '// new', import }, root .. '/again.ts')
    vim.cmd.edit(root .. '/again.ts')
    assert.equals(tick, vim.b.changedtick)
    -- indexed from a buffer that another program made older than the file
    vim.cmd.edit(root .. '/stale.ts')
    vim.fn.writefile({ '// new', import }, root .. '/stale.ts')
    await(symbols.references, 0, { 0, 9 })
    vim.cmd.bwipeout()
    explore(client, 'util.ts', 'a.ts')
    explore(client, 'h.py', 'hello.py')
    import = "import { u } from './a';"
    assert.same(
      {
        import,
        '/* éé */ ' .. import,
        'import hello; x = "é"; hello.g()',
        '// new\n' .. import,
        '// new\n' .. import,
      },
      { text('bom.ts'), text('latin1.ts'), text('m.py'), text('again.ts'), text('stale.ts') }
    )
  end)

  it('keeps unsaved import edits of a file that moves again', function()
    local client = served({
      ['src/dep.ts'] = '',
      ['src/util.ts'] = "import './dep';",
      ['main.ts'] = '',
    }, 'main.ts')
    explore(client, 'src/util.ts', 'src/lib/tol.ts')
    explore(client, 'src/lib/tol.ts', 'src/lib/tool.ts')
    assert.equals("import '../dep';", text('src/lib/tool.ts'))
    explore(client, 'src/lib/tool.ts', 'x/y/tool.ts')
    assert.equals("import '../../src/dep';", text('x/y/tool.ts'))
    -- changed by another program: our text would undo that
    vim.fn.writefile({ "import './dep'; // new" }, root .. '/x/y/tool.ts')
    assert.matches('Left 1 imports', explore(client, 'x/y/tool.ts', 'x/y/t.ts'))
    assert.equals("import './dep'; // new", text('x/y/t.ts'))
  end)

  it('keeps the import edits of files that move right after each other', function()
    local client = served(
      { ['a.ts'] = '', ['c.ts'] = "import './a';", ['main.ts'] = "import './c';" },
      'main.ts'
    )
    explore(client, 'a.ts', 'x/a.ts', false, true)
    explore(client, 'c.ts', 'x/c.ts', false, true)
    explore(client, 'main.ts', 'x/y/main.ts')
    vim.wait(1000, function()
      return text('x/y/main.ts') == "import '../c';"
    end)
    assert.same({ "import './a';", "import '../c';" }, { text('x/c.ts'), text('x/y/main.ts') })
  end)

  it('does not block while it loads the files to edit', function()
    local files = { ['util.ts'] = '', ['main.ts'] = '' }
    for i = 1, 6 do
      files['i' .. i .. '.ts'] = "import './util';"
    end
    local client = served(files, 'main.ts')
    local loaded, turns = {}, {}
    local id = vim.api.nvim_create_autocmd('BufReadPost', {
      callback = function(args)
        vim.uv.sleep(20)
        loaded[#loaded + 1] = args.buf
        vim.schedule(function()
          turns[#loaded] = true
          if #loaded == 2 and #turns == 2 then -- halfway: an edit moves an import, and the file moves again
            vim.api.nvim_buf_set_lines(loaded[1], 0, 0, false, { '// new' })
            explore(client, 'a.ts', 'b.ts', false, true)
          end
        end)
      end,
    })
    explore(client, 'util.ts', 'a.ts', true, true)
    local function result()
      return vim.tbl_map(function(buf)
        return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
      end, loaded)
    end
    local expected = { "// new\nimport './b';" }
    for i = 2, 6 do
      expected[i] = "import './b';"
    end
    vim.wait(3000, function()
      return vim.deep_equal(expected, result())
    end)
    vim.api.nvim_del_autocmd(id)
    await(function(cb) -- the message of the second rename belongs to this test
      require('nvim-treesitter-locals.index').update(root, cb, true)
    end)
    assert.is_true(turns[2])
    assert.same(expected, result())
  end)

  it('edits files that something unloads again', function()
    local client = served(
      {
        ['util.ts'] = '',
        ['main.ts'] = '',
        ['a.ts'] = "import './util';",
        ['b.ts'] = "import './util';",
      },
      'main.ts'
    )
    local id = vim.api.nvim_create_autocmd('BufReadPost', {
      callback = function(args)
        vim.uv.sleep(20) -- a turn each
        vim.schedule(function()
          if not vim.bo[args.buf].modified then
            vim.api.nvim_buf_delete(args.buf, { unload = true })
          end
        end)
      end,
    })
    local told = explore(client, 'util.ts', 'tool.ts', true)
    vim.api.nvim_del_autocmd(id)
    assert.matches('Updated imports in 2 files', told)
    assert.same({ "import './tool';", "import './tool';" }, { text('a.ts'), text('b.ts') })
  end)

  it('follows Python files that move in one request', function() -- as oil.nvim does it
    local client = served(
      { ['main.py'] = 'from c import c', ['a.py'] = 'g = 1', ['c.py'] = 'from a import g\nc = g' },
      'main.py'
    )
    local both, told, notify = renames('a.py', 'x/a.py'), {}, vim.notify
    vim.list_extend(both.files, renames('c.py', 'x/c.py').files)
    vim.notify = function(msg)
      told[#told + 1] = msg
    end
    local reply = client:request_sync('workspace/willRenameFiles', both, 5000, 0)
    vim.lsp.util.apply_workspace_edit(reply.result, 'utf-8')
    vim.fn.mkdir(root .. '/x')
    for _, name in ipairs({ 'a.py', 'c.py' }) do
      assert.equals(0, vim.fn.rename(root .. '/' .. name, root .. '/x/' .. name))
    end
    client:notify('workspace/didRenameFiles', both)
    vim.wait(5000, function()
      return #told > 0
    end)
    vim.notify = notify
    assert.same(
      { 'from x.c import c', 'from x.a import g\nc = g' },
      { text('main.py'), text('x/c.py') }
    )
    assert.same({ 'Updated imports in 2 files (not saved: use :wall).' }, told)
  end)

  it('edits the imports of a file that moves out of the index', function()
    local client = served({
      ['src/dep.ts'] = '',
      ['src/util.ts'] = "import './dep';",
      ['src/in/k.ts'] = "import '../dep';",
      ['main.ts'] = '',
      ['.gitignore'] = 'local/',
    }, 'main.ts')
    vim.fn.delete(root .. '/.git', 'rf')
    vim.system({ 'git', 'init', '-q', root }):wait()
    explore(client, 'src/util.ts', 'local/util.ts')
    explore(client, 'src/in', 'local/deep/in')
    assert.equals("import '../src/dep';", text('local/util.ts'))
    assert.equals("import '../../../src/dep';", text('local/deep/in/k.ts'))
  end)

  it('edits the imports of a file that moves to another top-level folder', function()
    local out = moved(
      { ['a.ts'] = "import './dep';\n", ['dep.ts'] = '' },
      { ['a.ts'] = ('../'):rep(30) .. 'elsewhere/a.ts' }
    )
    assert.same({ ['a.ts'] = "import '.." .. root .. "/dep';\n" }, out)
  end)

  it('lets a rename pass when an importer cannot be modified', function()
    local client = served({ ['util.ts'] = '', ['main.ts'] = "import './util';" }, 'main.ts')
    vim.bo.modifiable = false
    assert.equals('Left 1 imports that may need an edit.', explore(client, 'util.ts', 'a.ts'))
    for _, unannounced in ipairs({ false, true }) do -- the same rename again is not the same report again
      explore(client, 'a.ts', 'util.ts')
      assert.equals(
        'Left 1 imports that may need an edit.',
        explore(client, 'util.ts', 'a.ts', unannounced)
      )
    end
    assert.equals(0, vim.fn.rename(root .. '/a.ts', root .. '/util.ts')) -- undone behind our back
    assert.equals('Left 1 imports that may need an edit.', explore(client, 'util.ts', 'a.ts', true))
  end)

  it('lets a rename pass when an importer has a swap file', function()
    local client =
      served({ ['util.ts'] = '', ['main.ts'] = "import './util';", ['o.ts'] = '' }, 'o.ts')
    local directory = vim.o.directory
    vim.o.directory, vim.o.swapfile = root, true
    vim.cmd.edit(root .. '/main.ts')
    vim.cmd.preserve()
    local swap = vim.fn.swapname('%')
    local left = vim.fn.readblob(swap)
    vim.cmd.bwipeout()
    vim.fn.writefile(left, swap)
    local ok, told = pcall(explore, client, 'util.ts', 'a.ts')
    vim.cmd('silent! %bwipeout!')
    vim.o.directory, vim.o.swapfile = directory, false
    assert.is_true(ok, told)
    assert.equals('Left 1 imports that may need an edit.', told)
    assert.equals("import './util';", text('main.ts'))
  end)

  it('edits the imports in a folder that moves out of the index after that was freed', function()
    local index, now = require('nvim-treesitter-locals.index'), vim.uv.now
    local client = served({
      ['src/util.ts'] = "import '../dep';",
      ['src/more.ts'] = "import '../dep';",
      ['dep.ts'] = '',
      ['.gitignore'] = 'local/',
    }, 'src/util.ts')
    vim.fn.delete(root .. '/.git', 'rf')
    vim.system({ 'git', 'init', '-q', root }):wait()
    local idx = await(index.update, root) -- `src/util.ts` is known from its buffer only
    assert(vim.wait(5000, function()
      return idx.stored
    end))
    vim.cmd('silent! %bwipeout!')
    vim.uv.now = function()
      return now() + 24 * 60 * 60 * 1000
    end
    index.release()
    vim.uv.now = now
    -- another Neovim stores the files it has open no more, or clears the cache
    vim.fn.delete(
      vim.fn.stdpath('cache') .. '/nvim-treesitter-locals/' .. vim.fn.sha256(root) .. '.idx'
    )
    vim.fn.mkdir(root .. '/local')
    assert.equals(0, vim.fn.rename(root .. '/src', root .. '/local/new'))
    client:notify('workspace/didRenameFiles', renames('src', 'local/new'))
    vim.wait(5000, function()
      return text('local/new/util.ts') ~= "import '../dep';"
    end)
    assert.equals("import '../../dep';", text('local/new/util.ts'))
    assert.equals("import '../../dep';", text('local/new/more.ts'))
  end)

  it('hears of renamed files unless `rename_files` is off', function()
    root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/.git', 'p')
    vim.fn.writefile({ 'x = 1' }, root .. '/a.py')
    local function stop() -- what the server offers is settled when it starts
      for _, client in ipairs(vim.lsp.get_clients({ name = 'ts-locals' })) do
        client:stop(true)
      end
      assert(vim.wait(2000, function()
        return #vim.lsp.get_clients({ name = 'ts-locals' }) == 0
      end))
    end
    for _, on in ipairs({ true, false }) do
      stop()
      require('nvim-treesitter-locals').setup({ cross_file = true, lsp = true, rename_files = on })
      vim.cmd.edit(root .. '/a.py')
      vim.bo.filetype = 'python'
      local client = assert(vim.lsp.get_clients({ name = 'ts-locals', bufnr = 0 })[1])
      assert.equals(on, client:supports_method('workspace/willRenameFiles'))
      assert.equals(on, client:supports_method('workspace/didRenameFiles'))
      assert.is_true(client:supports_method('textDocument/rename'))
      vim.cmd('silent! %bwipeout!')
    end
    stop()
  end)

  it('leaves file renames to a server that handles them', function()
    for glob, ours in pairs({ ['**/*.py'] = false, ['**/*.lua'] = true }) do
      local client = served({ ['helper.py'] = '', ['a.py'] = 'import helper\n' }, 'a.py')
      local ops = { willRename = { filters = { { pattern = { glob = glob, matches = 'file' } } } } }
      local id = fake_server('moves ' .. glob, { workspace = { fileOperations = ops } })
      local reply =
        client:request_sync('workspace/willRenameFiles', renames('helper.py', 'aid.py'), 5000, 0)
      assert.equals(ours, next(reply.result) ~= nil, glob)
      vim.fn.rename(root .. '/helper.py', root .. '/aid.py')
      client:notify('workspace/didRenameFiles', renames('helper.py', 'aid.py'))
      vim.wait(ours and 5000 or 500, function()
        return text('a.py') == 'import aid'
      end)
      assert.equals(ours and 'import aid' or 'import helper', text('a.py'), glob)
      vim.lsp.buf_detach_client(0, id)
      vim.cmd('silent! %bwipeout!')
    end
  end)

  --- The files of the project on disk, and the text of the buffers that differ from them.
  local function state()
    local disk, unsaved = {}, {}
    for name, kind in vim.fs.dir(root, { depth = 9 }) do
      if kind ~= 'directory' then
        disk[name] = table.concat(vim.fn.readfile(root .. '/' .. name), '\n')
      end
    end
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.bo[buf].modified then
        unsaved[vim.api.nvim_buf_get_name(buf):sub(#root + 2)] =
          table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
      end
    end
    return { disk = disk, unsaved = unsaved }
  end

  --- Rename what is at a position with a rename key, answering its questions. Returns what we told the user.
  ---@param meanwhile? fun() what happens while the question is open
  local function press(rename, row, col, new, agree, meanwhile)
    local told, asked, notify, input = {}, {}, vim.notify, vim.ui.input
    vim.notify = function(msg)
      told[#told + 1] = msg
    end
    vim.ui.input = function(_, cb)
      cb(new)
    end
    vim.fn.confirm = function(msg)
      asked[#asked + 1] = msg
      if meanwhile then
        meanwhile()
      end
      return agree and 1 or 2
    end
    vim.api.nvim_win_set_cursor(0, { row + 1, col })
    local ok, err = pcall(rename)
    vim.wait(agree and 5000 or 1000, function()
      return #told > 0 or not agree and #asked > 0
    end)
    vim.wait(50) -- the server replies later
    vim.notify, vim.ui.input, vim.fn.confirm = notify, input, nil
    assert.is_true(ok, err)
    return table.concat(told, ' '), table.concat(asked, ' ')
  end

  it('renames a module from its import', function()
    -- files, file and position of the cursor, new name, files on disk and unsaved text that change
    local cases = {
      {
        {
          ['helper.py'] = 'x = 1',
          ['a.py'] = 'import helper\nhelper.x',
          ['b.py'] = 'from helper import x',
        },
        { 'a.py', 0, 9 },
        'aid',
        { 'helper.py', 'aid.py' },
        { ['a.py'] = 'import aid\naid.x', ['b.py'] = 'from aid import x' },
      },
      { -- on a use
        { ['helper.py'] = 'x = 1', ['a.py'] = 'import helper\nhelper.x' },
        { 'a.py', 1, 2 },
        'aid',
        { 'helper.py', 'aid.py' },
        { ['a.py'] = 'import aid\naid.x' },
      },
      {
        { ['pkg/__init__.py'] = '', ['pkg/util.py'] = '', ['a.py'] = 'from pkg import util as u' },
        { 'a.py', 0, 17 },
        'tool',
        { 'pkg/util.py', 'pkg/tool.py' },
        { ['a.py'] = 'from pkg import tool as u' },
      },
      {
        {
          ['src/util.ts'] = 'export const u = 1;',
          ['a.ts'] = "import { u } from './src/util.js';",
          ['src/b.ts'] = "export * from './util';",
        },
        { 'a.ts', 0, 25 },
        'my-tool',
        { 'src/util.ts', 'src/my-tool.ts' },
        {
          ['a.ts'] = "import { u } from './src/my-tool.js';",
          ['src/b.ts'] = "export * from './my-tool';",
        },
      },
      {
        {
          ['types.d.ts'] = 'export interface A {}',
          ['a.ts'] = "import { A } from './types';",
          ['b.ts'] = "import { A } from './types.d';",
        },
        { 'a.ts', 0, 22 },
        'foo',
        { 'types.d.ts', 'foo.d.ts' },
        { ['a.ts'] = "import { A } from './foo';", ['b.ts'] = "import { A } from './foo.d';" },
      },
      {
        { ['lua/a/b.lua'] = 'return {}', ['m.lua'] = "local b = require('a.b')" },
        { 'm.lua', 0, 21 },
        'c',
        { 'lua/a/b.lua', 'lua/a/c.lua' },
        { ['m.lua'] = "local b = require('a.c')" },
      },
      {
        {
          ['include/lib/util.h'] = 'int u;',
          ['src/a.c'] = '#include <lib/util.h>',
          ['b.cpp'] = '#include "include/lib/util.h"',
        },
        { 'src/a.c', 0, 19 },
        'my-tool',
        { 'include/lib/util.h', 'include/lib/my-tool.h' }, -- on the extension
        {
          ['src/a.c'] = '#include <lib/my-tool.h>',
          ['b.cpp'] = '#include "include/lib/my-tool.h"',
        },
      },
      {
        {
          ['src/util.zig'] = 'pub const u = 1;',
          ['a.zig'] = 'const u = @import("src/util.zig").u;',
        },
        { 'a.zig', 0, 23 },
        'tool',
        { 'src/util.zig', 'src/tool.zig' },
        { ['a.zig'] = 'const u = @import("src/tool.zig").u;' },
      },
    }
    for _, case in ipairs(cases) do
      local files, at, new, names, unsaved = unpack(case)
      for _, rename in ipairs({
        require('nvim-treesitter-locals.rename').smart_rename_ts,
        vim.lsp.buf.rename,
      }) do
        served(files, at[1])
        local _, asked = press(rename, at[2], at[3], new, false)
        assert.same({ disk = files, unsaved = {} }, state())
        for _, name in ipairs(names) do
          assert.is_truthy(asked:find(name, 1, true), asked)
        end

        local told = press(rename, at[2], at[3], new, true)
        local disk = vim.deepcopy(files)
        disk[names[1]], disk[names[2]] = nil, files[names[1]]
        assert.same({ disk = disk, unsaved = unsaved }, state())
        assert.is_truthy(told:find(':wall', 1, true), told)
        vim.cmd('silent! %bwipeout!')
      end
    end
  end)

  it('keeps the import edits of a module rename when the importer moves', function()
    local client = served({ ['helper.py'] = '', ['p/main.py'] = 'import helper' }, 'p/main.py')
    press(vim.lsp.buf.rename, 0, 8, 'aid', true)
    explore(client, 'p', 'q')
    assert.equals('import aid', text('q/main.py'))
  end)

  it('keeps the renamed file intact under a BufWritePre hook', function()
    for _, opened in ipairs({ false, true }) do
      served({
        ['util.ts'] = "import * as me from './util';\nme;",
        ['a.ts'] = "import './util';",
      }, 'a.ts')
      local buf = vim.api.nvim_get_current_buf()
      if opened then
        vim.cmd.edit(root .. '/util.ts')
        vim.api.nvim_buf_set_lines(0, -1, -1, false, { 'let y;' })
        vim.api.nvim_set_current_buf(buf)
      end
      local hook = vim.api.nvim_create_autocmd('BufWritePre', {
        callback = function(ev)
          vim.api.nvim_buf_set_lines(ev.buf, 0, 0, false, { '// header' })
        end,
      })
      press(vim.lsp.buf.rename, 0, 10, 'tool', true)
      vim.api.nvim_del_autocmd(hook)
      assert.same({
        disk = {
          ['tool.ts'] = "// header\nimport * as me from './tool';\nme;"
            .. (opened and '\nlet y;' or ''),
          ['a.ts'] = "import './util';",
        },
        unsaved = { ['a.ts'] = "import './tool';" },
      }, state())
      vim.cmd('silent! %bwipeout!')
    end
  end)

  it('refuses to rename a module when unsure', function()
    -- files, file and position of the cursor, new name, what we say
    local python = { ['helper.py'] = '', ['a.py'] = 'import helper' }
    local function with(more)
      return vim.tbl_extend('force', python, more)
    end
    local cases = {
      { with({ ['aid.py'] = '' }), { 'a.py', 0, 8 }, 'aid', 'exists' },
      { with({ ['aid/__init__.py'] = '' }), { 'a.py', 0, 8 }, 'aid', 'cannot follow' },
      {
        python,
        { 'a.py', 0, 8 },
        'open',
        'exists',
        function()
          vim.fn.bufload(vim.fn.bufadd(root .. '/open.py'))
        end,
      },
      {
        python,
        { 'a.py', 0, 8 },
        'aid',
        'symbolic link',
        function()
          vim.fn.delete(root .. '/.git', 'rf') -- git lists links, ripgrep does not
          vim.system({ 'git', 'init', '-q', root }):wait()
          vim.fn.rename(root .. '/helper.py', root .. '/real.txt')
          vim.uv.fs_symlink(root .. '/real.txt', root .. '/helper.py')
        end,
      },
      {
        python,
        { 'a.py', 0, 8 },
        'aid',
        'changed on disk',
        function() -- saving would undo that
          local buf = vim.fn.bufadd(root .. '/helper.py')
          vim.fn.bufload(buf)
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'mine' })
          vim.fn.writefile({ 'theirs' }, root .. '/helper.py')
        end,
      },
      { python, { 'a.py', 0, 8 }, 'Helper', 'case' },
      { python, { 'a.py', 0, 8 }, 'my-aid', 'not a valid' },
      { python, { 'a.py', 0, 8 }, 'class', 'reserved' },
      { python, { 'a.py', 0, 8 }, '__init__', 'folder' },
      { with({ ['b.py'] = 'import random' }), { 'a.py', 0, 8 }, 'random', 'b.py' },
      { with({ ['aid/x.py'] = '', ['c.py'] = 'import aid.x' }), { 'a.py', 0, 8 }, 'aid', 'c.py' }, -- a file hides that folder
      {
        with({ ['aid/x.py'] = '', ['c.py'] = 'from aid.x import y' }),
        { 'a.py', 0, 8 },
        'aid',
        'c.py',
      },
      {
        with({ ['aid/x.py'] = '', ['c.py'] = 'from aid import x' }),
        { 'a.py', 0, 8 },
        'aid',
        'c.py',
      },
      {
        {
          ['p/__init__.py'] = '',
          ['p/m.py'] = '',
          ['p/n/x.py'] = '',
          ['a.py'] = 'import p.m',
          ['c.py'] = 'import p.n.x',
        },
        { 'a.py', 0, 9 },
        'n',
        'c.py',
      },
      {
        {
          ['p/__init__.py'] = '',
          ['p/m.py'] = '',
          ['p/n/x.py'] = '',
          ['a.py'] = 'import p.m',
          ['p/c.py'] = 'from .n import x',
        },
        { 'a.py', 0, 9 },
        'n',
        'c.py',
      },
      {
        {
          ['p/__init__.py'] = '',
          ['p/m.py'] = '',
          ['p/n/x.py'] = '',
          ['a.py'] = 'import p.m',
          ['c.py'] = 'from p import n',
        },
        { 'a.py', 0, 9 },
        'n',
        'c.py',
      },
      {
        { ['main.py'] = 'import logging', ['app/logging.py'] = '' },
        { 'main.py', 0, 8 },
        'log',
        'not certain',
      },
      {
        { ['app/main.py'] = 'import logging\nimport app.logging', ['app/logging.py'] = '' },
        { 'app/main.py', 0, 8 },
        'log',
        'not certain',
      },
      {
        { ['p/__init__.py'] = '', ['p/m.py'] = '', ['a.py'] = 'import p.m' },
        { 'a.py', 0, 7 },
        'q',
        'last part',
      },
      { { ['p/__init__.py'] = '', ['a.py'] = 'import p' }, { 'a.py', 0, 7 }, 'q', 'folder' },
      {
        { ['ui/index.ts'] = '', ['a.ts'] = "import './ui';" },
        { 'a.ts', 0, 10 },
        'view',
        'folder',
      },
      {
        { ['a.css'] = '', ['a.css.d.ts'] = '', ['a.ts'] = "import './a.css';" },
        { 'a.ts', 0, 10 },
        'b',
        'not certain',
      }, -- of the stylesheet
      { { ['u.ts'] = '', ['a.ts'] = "import './u';" }, { 'a.ts', 0, 10 }, '../v', 'not a valid' },
      { { ['u.ts'] = '', ['a.ts'] = "import './u';" }, { 'a.ts', 0, 10 }, 'v.ts', 'not a valid' },
      {
        { ['src/string.h'] = '', ['src/a.c'] = '#include <string.h>' },
        { 'src/a.c', 0, 12 },
        'text',
        'not certain',
      },
      {
        { ['src/sys/types.h'] = '', ['src/a.c'] = '#include <sys/types.h>' },
        { 'src/a.c', 0, 16 },
        'my',
        'not certain',
      },
      {
        { ['a/u.h'] = '', ['b/u.h'] = '', ['src/a.c'] = '#include "u.h"' },
        { 'src/a.c', 0, 10 },
        'v',
        'not certain',
      },
      { { ['b/u.h'] = '', ['a.c'] = '#include "b/u.h"' }, { 'a.c', 0, 10 }, 'v', 'last part' },
      { { ['u.h'] = '', ['a.c'] = '#include "u.h"' }, { 'a.c', 0, 10 }, 'v.h', 'not a valid' },
      {
        { ['u.h'] = '', ['a.c'] = '#include "u.h"', ['b.c'] = '#include <math.h>' },
        { 'a.c', 0, 10 },
        'math',
        'b.c',
      },
      {
        {
          ['go.mod'] = 'module m',
          ['u/u.go'] = 'package u\nfunc F() {}',
          ['a.go'] = 'package m\nimport "m/u"\nvar x = u.F()',
        },
        { 'a.go', 2, 8 },
        'v',
        'modules cannot be renamed',
      },
      {
        { ['util.rs'] = 'pub fn f() {}', ['main.rs'] = 'mod util;\nfn main() { util::f() }' },
        { 'main.rs', 0, 4 },
        'v',
        'modules cannot be renamed',
      },
      {
        { ['util.rs'] = 'pub fn f() {}', ['main.rs'] = 'mod util;\nfn main() { util::f() }' },
        { 'main.rs', 1, 12 },
        'v',
        'modules cannot be renamed',
      },
    }
    for _, case in ipairs(cases) do
      local files, at, new, reason, prepare = unpack(case)
      for _, rename in ipairs({
        require('nvim-treesitter-locals.rename').smart_rename_ts,
        vim.lsp.buf.rename,
      }) do
        served(files, at[1])
        if prepare then
          prepare()
        end
        local before = state()
        for _ = 1, 2 do -- trying again does not help
          local told, asked = press(rename, at[2], at[3], new, true)
          assert.is_truthy(told:find(reason, 1, true), ('%s: %s'):format(new, told))
          assert.equals('', asked)
          assert.same(before, state(), new)
        end
        vim.cmd('silent! %bwipeout!')
      end
    end
  end)

  it('looks again once the user has agreed to rename a module', function()
    local files = {
      ['helper.py'] = 'x = 1',
      ['a.py'] = 'import helper\nhelper.x',
      ['b.py'] = 'from helper import x',
    }
    local function write(name, line)
      vim.fn.writefile({ line, 'from helper import x' }, root .. '/' .. name, 'b')
    end
    -- what happens meanwhile, what we say; no reason when the rename still works
    local cases = {
      {
        function()
          write('helper.py', 'theirs')
        end,
        'changed on disk',
      },
      {
        function()
          write('b.py', '# new')
        end,
      },
      {
        function()
          write('c.py', '# new')
        end,
        'try again',
      },
      {
        function()
          write('aid.py', 'other')
        end,
        'exists',
      },
      {
        function()
          vim.fn.delete(root .. '/helper.py')
        end,
        'not on disk',
      },
    }
    for i, case in ipairs(cases) do
      for _, rename in ipairs({
        require('nvim-treesitter-locals.rename').smart_rename_ts,
        vim.lsp.buf.rename,
      }) do
        served(files, 'a.py')
        local buf = vim.fn.bufadd(root .. '/helper.py')
        vim.fn.bufload(buf)
        vim.api.nvim_buf_set_lines(buf, -1, -1, false, { 'mine' })
        local before
        local told = press(rename, 0, 8, 'aid', true, function()
          case[1]()
          before = state()
        end)
        if case[2] then
          assert.is_truthy(told:find(case[2], 1, true), i .. ': ' .. told)
          assert.is_nil(told:find('Renamed', 1, true), told)
          assert.same(before, state(), i)
        else
          assert.same(
            { ['a.py'] = 'import aid\naid.x', ['b.py'] = '# new\nfrom aid import x' },
            state().unsaved
          )
          assert.equals('x = 1\nmine', state().disk['aid.py'])
        end
        vim.cmd('silent! %bwipeout!')
      end
    end
  end)

  it('renames a module that was saved without BufWritePost', function()
    for _, theirs in ipairs({ false, true }) do
      for _, rename in ipairs({
        require('nvim-treesitter-locals.rename').smart_rename_ts,
        vim.lsp.buf.rename,
      }) do
        served({ ['helper.py'] = 'x = 1', ['a.py'] = 'import helper' }, 'a.py')
        vim.cmd.split(root .. '/helper.py')
        vim.api.nvim_buf_set_lines(0, -1, -1, false, { "y = 'é'" })
        local save = vim.api.nvim_create_autocmd('User', { command = 'silent update' }) -- as autosave does, not nested
        vim.api.nvim_exec_autocmds('User', { pattern = 'Save' })
        vim.api.nvim_del_autocmd(save)
        vim.api.nvim_buf_set_lines(0, -1, -1, false, { 'z = 2' }) -- and edited again
        if theirs then -- another program's change that Neovim has told of already
          vim.fn.writefile({ 'theirs' }, root .. '/helper.py')
          vim.cmd('silent! checktime')
        end
        vim.cmd.close()
        local told = press(rename, 0, 8, 'aid', true)
        assert.is_truthy(told:find(theirs and 'changed on disk' or 'Renamed', 1, true), told)
        assert.same(theirs and 'theirs' or nil, state().disk['helper.py'])
        assert.same(
          theirs and { ['helper.py'] = "x = 1\ny = 'é'\nz = 2" } or { ['a.py'] = 'import aid' },
          state().unsaved
        )
        vim.cmd('silent! %bwipeout!')
      end
    end
  end)

  it('tells what became of a module rename that failed', function()
    for _, rename in ipairs({
      require('nvim-treesitter-locals.rename').smart_rename_ts,
      vim.lsp.buf.rename,
    }) do
      -- the file has moved but is not saved: the imports follow
      served({ ['helper.py'] = 'x = 1', ['a.py'] = 'import helper' }, 'a.py')
      local buf = vim.fn.bufadd(root .. '/helper.py')
      vim.fn.bufload(buf)
      vim.api.nvim_buf_set_lines(buf, -1, -1, false, { 'mine' })
      local hook = vim.api.nvim_create_autocmd('BufWritePre', {
        callback = function()
          error('no saving')
        end,
      })
      local told = press(rename, 0, 8, 'aid', true)
      vim.api.nvim_del_autocmd(hook)
      assert.same({
        disk = { ['aid.py'] = 'x = 1', ['a.py'] = 'import helper' },
        unsaved = { ['aid.py'] = 'x = 1\nmine', ['a.py'] = 'import aid' },
      }, state())
      assert.is_truthy(
        told:find('aid.py is not saved', 1, true) and told:find('no saving', 1, true),
        told
      )
      vim.cmd('silent! %bwipeout!')

      -- the file cannot move: nothing changes
      served(
        { ['d/util.ts'] = "import * as me from './util';", ['a.ts'] = "import './d/util';" },
        'a.ts'
      )
      vim.uv.fs_chmod(root .. '/d', 365) -- r-xr-xr-x
      local before = state()
      told = press(rename, 0, 13, 'tool', true)
      vim.uv.fs_chmod(root .. '/d', 493)
      assert.same(before, state())
      assert.is_truthy(
        told:find('not renamed', 1, true) and told:find('Permission denied', 1, true),
        told
      )
      assert.is_nil(told:find('Renamed', 1, true), told)
      vim.cmd('silent! %bwipeout!')
    end
  end)
end)

it('fades no import of a Python file that another one takes from it', function()
  project({
    ['compat.py'] = 'import json\nimport sys\nimport re\nimport local\nfrom m import one, two',
    ['a.py'] = 'import re, typing\nfrom compat import json, one\nre.sub, typing.two',
    ['b.py'] = 'import compat as c\nc.sys',
    ['local.py'] = 'register()',
  })
  local buf, unused = open('compat.py'), require('nvim-treesitter-locals.unused')
  unused.enable(buf)
  local faded
  vim.wait(3000, function()
    faded = vim.tbl_map(
      function(mark)
        return mark[2] .. ':' .. mark[3]
      end,
      vim.api.nvim_buf_get_extmarks(
        buf,
        vim.api.nvim_create_namespace('nvim-treesitter-locals-unused'),
        0,
        -1,
        {}
      )
    )
    return #faded > 0
  end, 20)
  unused.disable(buf)
  assert.same({ '2:7', '4:19' }, faded)
  vim.cmd('silent! %bwipeout!')
end)
