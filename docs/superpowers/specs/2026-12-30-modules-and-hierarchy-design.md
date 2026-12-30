# JS/TS config, module rename, type hierarchy

Status: approved 2026-12-30. Three features, built and committed in this order.

## Why

Aliased imports (`@components/Button`) are guessed from path endings, renaming a file breaks its
imports, and `goto_implementation` lists usages rather than implementations. All of it has to work
from Treesitter alone, with no language server.

Rule for everything below: refuse or skip and say so, never guess, whenever a guess could edit code.

Non-goals: package.json `imports`/`exports`, bundler aliases, renaming folders or packages from an
import, module names in other strings (`jest.mock`), module rename for Rust, Go and Java, type hierarchy for Go, Lua, Zig and C. No new dependencies.

## Approaches

- Config: read the JSON ourselves (picked); `tsc --showConfig` is exact but needs Node.
- Rename: one engine that resolves imports before and after the move (picked); text replacement is
  shorter but wrong for same-named modules.
- Hierarchy: repair the `bases` the index stores (picked); using it as it is gives wrong answers, a
  supertype query per language is about eight queries to maintain.

## 1. tsconfig.json / jsconfig.json

- Nearest config upward from the importing file, not above the project root. Comments, trailing
  commas and a BOM are accepted; strings such as `"@/*"` must survive the clean-up. Must work on
  Neovim 0.11 (`vim.json.decode` has no `skip_comments` there).
- `extends`: relative, array, package in node_modules. Depth-capped. Take `uv.fs_realpath` of the
  extended file before using its directory. `paths` and `baseUrl` are each replaced whole; each
  belongs to the config that wrote it.
- `references` are followed one level, only when the nearest config has neither `paths` nor
  `baseUrl`. When references disagree the result is the union of their files, which rename already
  reports as ambiguous.
- Matching: exact pattern, then longest prefix. Targets of one pattern in order, first that finds a
  file. `baseUrl` only when no pattern matched.
- An alias that finds no file falls back to today's suffix matching. An empty result means
  "external" to the engine, and a rename would miss that import without a word.
- `.js` in an import may mean a `.ts` file, for aliases as for relative paths.
- A malformed config (wrong types, `null`, broken JSON) never throws and counts as no config.
- Edits to a config, or a new nearer one, are noticed at the next scan. The same goes for `go.mod`
  and `Cargo.toml`, which go stale today.

## 2. Renaming files and modules (Python, JS/TS, Lua)

One engine: given the index and a map of old to new paths, return the edits, and what was skipped.

- Imports are respelled in the style they are written in: relative, dotted, alias, with or without
  extension, `index`/`init` dropped or not, quotes kept.
- A new spelling is accepted only when it resolves to exactly the moved file after the move.
- An absolute import is rewritten only when its written path is anchored at a known root: project
  root, `src/`, the importing file's folder (Python), `lua/` (Lua), or a configured alias.
  Otherwise skip and count. `import logging` must stay when `app/logging.py` is renamed.
  A folder is no Python root when it has an `__init__.py` or the project imports its modules as
  `folder.module` or `.module`. A name or module that the found one lacks may be an installed one: skip.
- Python uses follow: `helper.greet()` after `import helper`. If the new name is already taken in
  that file, write `import new as helper`.
- Python prefers an installed package to a folder without `__init__.py`, so an import of such a folder
  is skipped and counted. Known limit: one of a file in it (`folder.mod`) is edited.
- Known limit: Lua modules loaded in another way than `require('x')` or `pcall(require, 'x')` are missed.
- When `paths` in a config names the moved file itself, warn: the config needs the edit.

File to imports (LSP `workspace/willRenameFiles`, `didRenameFiles`):

- Capabilities with a `**/*` filter; the client gets the project root as workspace folder, or oil
  never calls it.
- `willRename` returns only edits to other files. The moved file's own imports are recomputed from
  disk and applied at `didRename`, because explorers delete the old buffer.
- An explorer that only reports after the move works too, and nothing is edited twice.
- Stand down when another server's filters and workspace folder cover the file. Reply `{}`, not
  nil: oil stops asking other servers on nil.
- If importers could not be updated in time, warn. A rename reported twice may be warned of twice.

Import to file (the usual rename keys and LSP rename, cursor on a module name in an import):

- Asks for confirmation, naming both files. Then renames on disk and edits importers, which stay
  unsaved. The renamed file is saved, unsaved edits included. The message says to `:wall` and that
  `u` does not undo the file rename.
- Order: the renamed file's own edits under its old name, then the rename, then the rest. The other
  way round a format-on-save hook corrupts the file. The plugin applies them itself and answers the
  LSP request with `{}`, so that it reports only what was done.
- Everything is checked and computed again after the confirmation. A rename that fails changes
  nothing; when only saving the file fails, the importers follow and the user is told.
- Refuse when: the target exists on disk or as a buffer; the source is a symlink; the new name would
  capture an import that did not point at the file, or hide a folder without `__init__.py` that is
  imported; the file was changed on disk since its buffer was read; the name is invalid; the cursor
  is on a middle part of a path or a name that means a folder (`init`, `index`, `__init__`); the
  module is ambiguous or outside the project; only the letter case changes.

## 2b. The same for C, C++ and Zig

Approved 2026-12-30, after the rest. Same engine, both directions, same safety rules. These imports
are paths with an extension, so only the path is respelled; no names in the code follow.

- Zig: `@import("util.zig")`, relative to the importing file. A leading `./` is kept. A name without
  an extension (`std`, a module of build.zig) is a package: never edited.
- C and C++: `#include "x.h"` found next to the including file, or by its path from the project
  root, is certain. Quotes or angle brackets stay as they are.
- An include that is found through an include directory (`"lib/list.h"` in `include/lib/list.h`)
  keeps that directory as its root. It is edited only when a single project file ends in that path,
  before and after the move, and the new path is still under that root. Otherwise skip and count.
- An include in angle brackets is never looked for next to the including file, and may be a system
  header (`<string.h>`, `<sys/types.h>`): skip and count, unless its path starts in a directory named
  `include` or, when it has a `/`, in the project root.
- Known limit: `#include <x>` between the values of an initializer is missed.
- C++ `using` and namespace aliases are recorded as imports as well. They name namespaces, not
  files: never edited, never counted.
- A moved file's own relative includes and imports follow.
- From an import: the prompt shows the name without its extension, the file keeps its extension.
  The cursor may be on any part of the last path component. Same refusals as in section 2.
- Not done, stated in the help file: renaming `util.c` along with `util.h`, include guards, build
  files (CMakeLists.txt, Makefile, build.zig), C++20 modules, `@embedFile`, `@cImport`.

## 3. Type hierarchy and go to implementation

Repair `bases` first (`locals.lua`, bump the index `VERSION`):

- Out: Java `permits`, annotations, comments, Python keyword arguments, C++ `final`.
- In: abstract classes and class expressions with a name in TS, impls with an empty body in Rust.
- `ns::Base` stays one name. An object literal or type in the head does not hide the class.
- Rust: `impl` reads the trait field only; a trait keeps `where Self: Sup`, which is a supertrait.
- Comments are dropped by node, not by text: open buffers are joined without newlines.
- Rename uses `bases` to warn about overrides left behind. Those warnings must survive: test
  `where Self: Sup`, and a multi-line Python head with a comment in a modified buffer.

Then:

- `goto_implementation`: a type gives all its subtypes, transitively; a method gives the methods of
  that name in subtypes. Only methods, not a field assigned in a subclass. Language server first;
  `goto_implementation_ts` for Treesitter only. Nothing found is said, not replaced by a jump.
- `list_usages` takes over what `goto_implementation` did.
- LSP: `textDocument/implementation`, `prepareTypeHierarchy`, `typeHierarchy/supertypes` and
  `subtypes` (direct ones). An item's `range` starts at the name.
- Known limits, documented: same-named classes in one file are merged; methods of one Rust type
  from different traits must not be mixed up, or the limit is stated; a base class named through an
  alias made in the code (`using Al = Base;`, `Al = Base`) is not followed, one made in an import is.

## Tests

Few, each seen failing first. A test per rule above that protects user code; table cases where the
existing tables in `tests/workspace_spec.lua` fit. README and help file updated with each feature.
