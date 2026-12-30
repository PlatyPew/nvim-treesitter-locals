# Faster Completion in Large Files (0.5.2): Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A key that needs an analysis costs about 10 ms in a C file of 10,000 lines instead of more than 200.

**Architecture:** While text changes only inside one top-level node (a function), what the rest of the file defines stays the same. So completion keeps the symbols of the last full analysis and analyses that one node again. The idea is coq_nvim's "partial document". A stale index answers a completion at once and is brought up to date afterwards.

**Tech Stack:** Lua, Neovim >= 0.11, treesitter, plenary for tests.

**Spec:** none; decided in conversation. The Global Constraints of `2026-12-30-speed-0.4.2-to-0.5.1.md` hold here, too. `VERSION` stays 26.

## Global Constraints

- Completion offers what the full analysis offers: the same labels, kinds and ranks. When that is in doubt, analyse in full.
- A partial analysis goes nowhere else: not into the cache of `locals.get`, not into the index, not into references, rename or anything that edits.

## Review Focus

- An edit outside of the function, or in two functions in turn: names from before the edit are not offered (Task 1).
- Half-typed code that moves the end of the function, or an `ERROR` node: full analysis (Task 1).
- A name that is local in the function and defined in the file as well: the local one, with its kind (Task 1).
- Undo, `:e!`, another buffer of the same file, injected languages (Task 1).
- A file changed by another program: the completion after the next one knows it (Task 2).

### Task 1: Analyse only the top-level node that is typed in

**Files:** `completion.lua` (`analyze`); test `tests/workspace_spec.lua`, or `tests/locals_spec.lua` when it needs no project

**Interfaces:** Consumes `locals.analyze(root, text, lang)`, `locals.get(bufnr)`. Produces nothing new for other modules.

- [ ] Failing test, for at least C, C++, Go, Java, JavaScript, Lua, Python, Rust, TypeScript and Zig: type words letter by letter in a function, after a member operator, too; compare each answer with that of a fresh full analysis, and count that `locals.analyze` got the root of the file only for the first key
- [ ] Reuse the names of the file only while the text before and after the node is the same as in the full analysis; symbols of the node that the file sees (`vis` other than local, members, imports) come from the new analysis
- [ ] Remove the reuse of a word's first letters (`last`, `shape`, `repeated`) if this replaces it; keep `require` right
- [ ] Compare with the full analysis on real files of every language, thousands of keys: no difference
- [ ] Time per key before and after, small files included

### Task 2: Answer from the index first

**Files:** `index.lua` (`M.update`), `completion.lua`; test `tests/workspace_spec.lua`

- [ ] Completion takes a loaded index as it is, even when its last look at the disk is over 2 s old, and starts the update behind it; every other request waits as before

### Task 3: Signature help

- [ ] Use Task 1 for signature help while typing if its answers are the same and it takes only a few lines; else leave it, and say so here
- [ ] Highlighting a name keeps the full analysis: a name of the whole file needs all of it

### Task 4: Release 0.5.2

- [ ] Reviews, all spec files on 0.13.0, 0.12.7, 0.11.7 and 0.11.0, typing in a full configuration with `lsp = true`
- [ ] `git merge --ff-only` into `main`, tag `0.5.2`, push both together
