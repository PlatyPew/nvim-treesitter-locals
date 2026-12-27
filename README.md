# nvim-treesitter-locals

LSP-like navigation and refactoring powered by Treesitter: go to definition, find references, rename, hover, document and workspace symbols, and highlighting of the symbol under the cursor. It works in the current buffer and across every file of the project, with no language server.

This project is a rewrite of [nvim-treesitter-refactor](https://github.com/nvim-treesitter/nvim-treesitter-refactor) which is no longer compatible with nvim-treesitter on the main branch.

## Requirements

- Neovim >= 0.11
- A parser and a `locals.scm` query for each language (as installed by nvim-treesitter or tree-sitter-manager.nvim)
- Optional: `git` or [ripgrep](https://github.com/BurntSushi/ripgrep) so project scans respect `.gitignore`; [snacks.nvim](https://github.com/folke/snacks.nvim) for a picker (the quickfix list is used otherwise)

## Installation

Using [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "PlatyPew/nvim-treesitter-locals",
  opts = {
    highlight_definitions = true,
    cross_file = true,
    lsp = true,
    keymaps = {
      smart_rename = "gnr",
      goto_next_usage = "]]",
      goto_previous_usage = "[[",
      goto_implementation = "gni",
      goto_definition = "gnd",
    },
  },
}
```

## Setup Options

| Option                  | Type           | Default | Description                                                    |
| ----------------------- | -------------- | ------- | -------------------------------------------------------------- |
| `highlight_definitions` | boolean        | `false` | Highlight the symbol under the cursor on `CursorHold`          |
| `keymaps`               | table          | `{}`    | Buffer-local keybindings (see below)                           |
| `cross_file`            | boolean\|table | `false` | Work across the whole project instead of the buffer only       |
| `lsp`                   | boolean        | `false` | Attach an in-process LSP server that answers from Treesitter   |

Features are enabled in every buffer whose language has a parser and a `locals` query.

### In-process LSP server

With `lsp = true` a server named `ts-locals` attaches to supported buffers. It runs inside Neovim and makes the standard LSP entry points work without a language server:

| Request                 | Through                                              |
| ----------------------- | ---------------------------------------------------- |
| Definition              | `vim.lsp.buf.definition()`, `<C-]>`                  |
| References              | `vim.lsp.buf.references()`, `grr`                    |
| Rename (whole project)  | `vim.lsp.buf.rename()`, `grn`                        |
| Hover                   | `vim.lsp.buf.hover()`, `K`                           |
| Document highlight      | `vim.lsp.buf.document_highlight()`                   |
| Document symbols        | `vim.lsp.buf.document_symbol()`, `gO`                |
| Workspace symbols       | `vim.lsp.buf.workspace_symbol()`                     |

LSP pickers (Snacks, Telescope, fzf-lua) work with it too. For each request the server stands down when a real language server attached to the buffer supports that request, so results are never duplicated.

### Available Keymaps

| Key                    | Description                                         |
| ---------------------- | --------------------------------------------------- |
| `goto_definition`      | Go to definition (LSP → treesitter fallback)        |
| `goto_definition_ts`   | Go to definition (treesitter only)                  |
| `goto_next_usage`      | Next usage in the buffer (wraps around)             |
| `goto_previous_usage`  | Previous usage in the buffer (wraps around)         |
| `smart_rename`         | Rename symbol (LSP → treesitter fallback)           |
| `smart_rename_ts`      | Rename symbol (treesitter only)                     |
| `goto_implementation`  | List all usages, definitions excluded               |
| `find_references_xref` | List all occurrences, definitions included          |

### Cross-File Options

`cross_file = true` indexes the project the buffer belongs to. Pass a table to adjust it:

```lua
cross_file = {
  root_markers = { ".git", "Makefile", "compile_commands.json" }, -- default, in priority order
  file_patterns = { "*.c", "*.h" }, -- only index matching files (default: every supported language)
}
```

The index holds the symbols files share (top-level definitions, members, and names a file uses but does not define). It is built in the background on first use, refreshed when files change, follows unsaved buffers, and is stored in `stdpath('cache')/nvim-treesitter-locals/`. Ignored files, files over 1 MB and a project root equal to your home directory are skipped.

## How accurate is it?

Names are resolved through real scopes: shadowing, declaration order, closures, and fields kept apart from variables of the same name. Across files, a top-level definition is linked to the files that use the name without defining it themselves.

Treesitter has no type information, so members (`obj.name`) are matched by name and then narrowed by how they are reached: `self.name`, `Class.name` and `module.name` find their definition; `some_variable.name` matches every definition of `name`. When a rename meets occurrences that could belong to another definition it leaves them alone and tells you how many.

Language-specific rules exist for C, C++, Go, Java, JavaScript, Lua, Python, Rust, TSX, TypeScript and Zig. Other languages work from their `locals` query alone, which is usually less precise.

## Lua API

All features are plain functions; `setup()` is only needed for options, keymaps and the LSP server.

| Function                                       | Description                                        |
| ---------------------------------------------- | -------------------------------------------------- |
| `navigation.goto_definition(bufnr?)`           | Go to definition (LSP → treesitter fallback)       |
| `navigation.goto_definition_ts(bufnr?)`        | Go to definition (treesitter only)                 |
| `navigation.goto_next_usage(bufnr?)`           | Next usage (wraps around)                          |
| `navigation.goto_previous_usage(bufnr?)`       | Previous usage (wraps around)                      |
| `navigation.goto_implementation(bufnr?)`       | List all usages                                    |
| `xref.find_references(bufnr?)`                 | List all occurrences                               |
| `rename.smart_rename(bufnr?)`                  | Rename symbol (LSP → treesitter fallback)          |
| `rename.smart_rename_ts(bufnr?)`               | Rename symbol (treesitter only)                    |
| `highlight.enable(bufnr?)` / `disable` / `toggle` | Auto-highlight for a buffer                     |
| `highlight.highlight_definitions(bufnr?)`      | Highlight once                                     |
| `highlight.clear_highlights(bufnr?)`           | Clear                                              |

Modules live under `require('nvim-treesitter-locals.<module>')`. One result jumps directly; several open a picker. A rename edits every affected buffer and leaves them unsaved (`:wall` to write).

The engine itself is `require('nvim-treesitter-locals.symbols')`: `definition`, `references`, `rename`, `hover`, `workspace` (asynchronous, take a callback) and `highlights`, `document`, `prepare_rename` (synchronous).

## Commands

Available when `cross_file` is enabled:

| Command                 | Description                                       |
| ----------------------- | ------------------------------------------------- |
| `:TSLocalsIndexRebuild` | Rebuild the index of the current project          |
| `:TSLocalsIndexClear`   | Forget every index, in memory and on disk         |

## Highlight Groups

| Group               | Default     | Description         |
| ------------------- | ----------- | ------------------- |
| `TSDefinition`      | `Search`    | The definition      |
| `TSDefinitionUsage` | `CurSearch` | Usages              |

## Development

`make tests` runs the specs in `tests/` with plenary.nvim. They need the parsers and queries for Lua, Python and the other covered languages in `stdpath('data')/site`.

## Misc

Did I vibe-code this? Yes, I did.
Am I proud of it? No, I'm not.
I'm so sorry but I just needed this plugin so badly I had to vibe-code it myself.
Sorry to all software developers out there, I have failed you.
