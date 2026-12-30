# Modules and Hierarchy Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Resolve JS/TS imports through tsconfig, keep imports and file names in step, and answer go to implementation and type hierarchy.

**Architecture:** Config reading sits in front of `resolve()` in `index.lua`. A new `move.lua` computes import edits by resolving imports before and after a move; the LSP server and the rename keys both call it. Hierarchy repairs `bases` in `locals.lua` and reads them through `entity()` in `symbols.lua`.

**Tech Stack:** Lua, Neovim >= 0.11, Treesitter, plenary.nvim for tests.

**Spec:** docs/superpowers/specs/2026-12-30-modules-and-hierarchy-design.md

## Global Constraints

- Neovim >= 0.11; no new dependencies, no external programs.
- Refuse or skip and say so, never guess, whenever a guess could edit code.
- Paths in the index are absolute and free of symlinks; positions are 0-based byte columns.
- Few tests: only those named here plus one per bug found. Table cases go in `IMPORTS` (`tests/workspace_spec.lua`).
- Deliberate shortcuts get a `-- ponytail:` comment naming the limit.
- README stays short (one line or table row per feature); details go in `doc/nvim-treesitter-locals.txt`.
- Suite, all three must pass before a commit, `<t>` being `workspace`, `locals`, `parsers`:
  `PLENARY=$HOME/.local/share/nvim/lazy/plenary.nvim nvim --headless --clean -u scripts/minimal_init.lua -c "PlenaryBustedFile tests/<t>_spec.lua"`

## Review Focus

1. A project with no config, or a broken one: imports resolve as they do today (Task 1).
2. `import logging` with an `app/logging.py` in the project: never rewritten, never renamed (Tasks 2, 4).
3. A format-on-save hook during a module rename: the renamed file is intact (Task 4).
4. Another language server that already handles file renames: imports are edited once (Task 3).
5. Renaming an overridden method still reports the override it left (Task 5).

### Task 1: tsconfig.json and jsconfig.json

**Files:** Modify `lua/nvim-treesitter-locals/index.lua`, README, help file. Test `tests/workspace_spec.lua`.

**Interfaces:**
- Produces: `index.config_paths(idx, dir) -> { pattern: string, targets: string[] }[], string[]`: the patterns that hold for files in `dir`, with absolute targets that may hold one `*`, and the config files read. Empty when there is none. `index.resolve_path` and `index.resolve` keep their signatures.

- [ ] **Step 1:** Failing `IMPORTS` case: root `tsconfig.json` with only `references` to `tsconfig.app.json`, which has a comment, a trailing comma, and `"@/*": ["./src/*"]`; `scripts/lib/x.ts` is a nearer decoy for `src/lib/x.ts`. `definition` from `import { hi } from '@/lib/x'` in `scripts/main.ts` gives `src/lib/x.ts` (make rows differ, `fmt` prints base names only).
- [ ] **Step 2:** Failing test `follows an edited tsconfig`: resolve, rewrite the target on disk, `index.update(root, cb, true)`, resolve gives the new file. Same assertion for an edited `go.mod` module name.
- [ ] **Step 3:** Failing test for the fallback: an alias whose target does not exist, and `paths: 5`, both resolve `@/lib/x` as with no config.
- [ ] **Step 4:** Run; all fail for the stated reason (the fallback one may pass already; then keep it as a guard).
- [ ] **Step 5:** Implement per spec section 1. Clean the JSON with a string-aware `vim.lpeg` substitution before `vim.json.decode`. Stamp config files (mtime and size) in the loop of `M.update` that runs before `file_patterns` applies; a changed stamp clears `modules`, `resolved` and `links`.
- [ ] **Step 6:** Suite green, docs updated (they say tsconfig is not read), commit `feat: resolve JS/TS imports through tsconfig.json and jsconfig.json`.

### Task 2: the move engine

**Files:** Create `lua/nvim-treesitter-locals/move.lua`. Test `tests/workspace_spec.lua`.

**Interfaces:**
- Consumes: `index.config_paths`, `index.resolve`, `entry.imports[i].path_pos`.
- Produces: `move.edits(idx, moves) -> tsl.Move`, with `moves` a table of old to new absolute paths (files or folders), and `tsl.Move = { edits: table<string, {row, col, end_col, text}[]>, skipped: integer, captured: string[], configs: string[] }`. `edits` is keyed by the path before the move. `captured`: files with an import that would newly point at the moved file. `configs`: configs that name the moved file. It must not modify `idx`, and accepts a move that already happened on disk.

- [ ] **Step 1:** Failing table test `respells imports of a moved file`, asserting the resulting text of each file for: Python `import helper` + `helper.greet()`, `from helper import x`, `from pkg import helper`, `.helper`; TS `./util`, `./util.js`, `@/util` with a config, `index.ts` dropped, the moved file's own `../dep` after a folder change; Lua `require('a.b')` under `lua/`, and `init.lua`.
- [ ] **Step 2:** Failing test `leaves imports alone it is not sure of`: `import logging` in `main.py` with `app/logging.py` moved to `app/log.py` gives no edit and `skipped == 1`; an importer that already uses the new name gets `import new as helper`; moving `helper.py` to `random.py` with an `import random` elsewhere lists that file in `captured`.
- [ ] **Step 3:** Run, see them fail; implement per spec section 2; suite green; commit `feat: compute the import edits a moved file needs`.

### Task 3: files renamed by an explorer

**Files:** Modify `lsp.lua`, `index.lua` (let `M.root` take a path), docs. Test `tests/workspace_spec.lua`.

**Interfaces:**
- Consumes: `move.edits`.
- Produces: `lsp.move_edits(edits) -> lsp.WorkspaceEdit` turning `tsl.Move.edits` into `changes`.

- [ ] **Step 1:** Failing test `updates imports when an explorer renames a file`: request `workspace/willRenameFiles`, apply the reply, `vim.fn.rename`, wipe the old buffer, notify `workspace/didRenameFiles`; importers and the moved file's own relative import are right. Same end state when only `didRenameFiles` is sent, and no double edit when both are.
- [ ] **Step 2:** Failing test `leaves file renames to a server that handles them`: a fake server whose filters and folder cover the file: we reply `{}` and edit nothing; one whose filter is `**/*.lua` does not silence us for a `.py` file.
- [ ] **Step 3:** Implement per spec section 2, "File to imports"; suite green; docs; commit `feat: update imports when a file is renamed`.

### Task 4: rename a module from its import

**Files:** Modify `symbols.lua`, `rename.lua`, `lsp.lua`, docs. Test `tests/workspace_spec.lua`.

**Interfaces:**
- Consumes: `move.edits`, `lsp.move_edits`.
- Produces: `symbols.module_at(bufnr, pos, cb)`, `cb(target?: {file: string, name: string, row, col, end_col}, err?: string)`; `symbols.rename_module(bufnr, pos, new_name, cb)`, `cb(err?, move?: tsl.Move, old?: string, new?: string)`. `rename.smart_rename_ts` and the LSP rename and prepareRename handlers use them when the cursor is on a module name.

- [ ] **Step 1:** Failing test `renames a module from its import` for a Python name, a TS string and a Lua string: file renamed on disk, importers changed and unsaved, nothing at all changed when the confirmation is declined.
- [ ] **Step 2:** Failing test `keeps the renamed file intact under a BufWritePre hook` that inserts a header line; the moved file has an import of its own to edit.
- [ ] **Step 3:** Failing test `refuses to rename a module when unsure`: target exists, symlink, `import logging` with `app/logging.py`, new name captures another import, invalid name, middle part, `index`; each leaves disk and buffers untouched.
- [ ] **Step 4:** Implement per spec section 2, "Import to file"; suite green; docs; commit `feat: rename a module and its file from an import`.

### Task 5: repair the base classes

**Files:** Modify `locals.lua`, `index.lua` (`VERSION`). Test `tests/workspace_spec.lua`, `tests/locals_spec.lua`.

**Interfaces:**
- Produces: `analysis.bases[owner] = string[]` as today (names, `ns.Base` for `ns::Base`), plus `at = { row, col, end_col }` of the owner's name on that table when known.

- [ ] **Step 1:** Failing table test on `bases`, one row per item of the "Out" and "In" lists in spec section 3.
- [ ] **Step 2:** Guards that must pass before and after: renaming an overridden method reports `skipped > 0` for Rust `trait S where Self: Sup`, and for a Python class head over several lines with a comment, in a modified buffer. Failing test: renaming a method of a base that a TS `abstract class` extends also edits its `this.m()`.
- [ ] **Step 3:** Implement; suite green; commit `fix: store the base classes a declaration really names`. Say in the message what changes for rename.

### Task 6: go to implementation and type hierarchy

**Files:** Modify `symbols.lua`, `lsp.lua`, `navigation.lua`, `init.lua`, docs. Test `tests/workspace_spec.lua`.

**Interfaces:**
- Consumes: `bases` of Task 5.
- Produces: `symbols.implementation(bufnr, pos, cb)`, `symbols.supertypes(bufnr, pos, cb)`, `symbols.subtypes(bufnr, pos, cb)`, each `cb(locs: tsl.Location[])`; `navigation.goto_implementation` (server first), `goto_implementation_ts`, `list_usages`; keymap actions of the same names.

- [ ] **Step 1:** Failing `IMPORTS` cases for `implementation`: Python with two files that each define `Base`, one subclass through an alias, one grandchild, and a `self.m = 1` that must not be listed; TS interface with an unexported class; Rust `impl crate::shape::Shape for Sq` in another file, with two traits on one type that share a method name.
- [ ] **Step 2:** Failing test through the client: `prepareTypeHierarchy`, `subtypes`, `supertypes`, `implementation`; an item's `range.start` equals its `selectionRange.start`.
- [ ] **Step 3:** Extend `asks a language server first, and treesitter when none is attached` with `textDocument/implementation`.
- [ ] **Step 4:** Implement per spec section 3; suite green; docs: `goto_implementation` changed meaning, `list_usages` replaces it; commit `feat: go to implementation and type hierarchy`.
