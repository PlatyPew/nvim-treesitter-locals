# nvim-treesitter-locals

LSP-like navigation and refactoring powered by Treesitter, with no language server:

- go to definition and declaration, find references, call hierarchy
- rename across the project, extract variable, inline variable
- hover, signature help, completion of names in scope
- document and workspace symbols, highlighting of the symbol under the cursor

It works in the current buffer and across every file of the project.

This project is a rewrite of [nvim-treesitter-refactor](https://github.com/nvim-treesitter/nvim-treesitter-refactor) which is no longer compatible with nvim-treesitter on the main branch.

## Requirements

- Neovim >= 0.11
- A parser for each language. Neovim bundles C and Lua; get others from nvim-treesitter or tree-sitter-manager.nvim, or let this plugin [download them](#prebuilt-parsers)
- A `locals.scm` query for each language. This plugin brings one for the languages it has rules for (see [below](#how-accurate-is-it)), used only when none is installed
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
      goto_definition = "gd",
      goto_declaration = "gD",
      goto_next_usage = "]]",
      goto_previous_usage = "[[",
    },
  },
}
```

Or with Neovim 0.12's built-in `vim.pack` and nothing else, parsers included:

```lua
vim.pack.add({ "https://github.com/PlatyPew/nvim-treesitter-locals" })
require("nvim-treesitter-locals").setup({ parsers = true, lsp = true, cross_file = true })
```

## Setup Options

| Option                  | Type           | Default | Description                                                    |
| ----------------------- | -------------- | ------- | -------------------------------------------------------------- |
| `highlight_definitions` | boolean        | `false` | Highlight the symbol under the cursor on `CursorHold`          |
| `keymaps`               | table          | `{}`    | Buffer-local keybindings (see below)                           |
| `cross_file`            | boolean\|table | `false` | Work across the whole project instead of the buffer only       |
| `lsp`                   | boolean        | `false` | Attach an in-process LSP server that answers from Treesitter   |
| `parsers`               | boolean        | `false` | Download a prebuilt parser when a language has none installed  |

Features are enabled in every buffer whose language has a parser and a `locals` query. `.jsx` and `.tsx` files use the `javascript` and `tsx` parsers: the plugin registers these filetypes with Neovim (`vim.treesitter.language.register()`) unless something else has, so `vim.treesitter.start()` works in them too.

### Prebuilt parsers

With `parsers = true`, opening a C++, Go, Java, JavaScript, Python, Rust, TSX, TypeScript or Zig file for which no parser is installed downloads one, in the background, from this repository's [GitHub releases](https://github.com/PlatyPew/nvim-treesitter-locals/releases). It needs `curl`.

- **Platforms**: macOS arm64, Linux arm64 and Linux x86_64 (glibc; musl systems such as Alpine are not supported).
- **Verification**: the file must match the SHA-256 in [`parsers.json`](lua/nvim-treesitter-locals/parsers.json), which comes with the plugin, before it is stored or loaded. It is checked again in every session that uses it.
- **Installed parsers win**: nothing is downloaded or loaded when a parser is on the `runtimepath`.
- **Failures** (offline, wrong checksum) are reported once per language and retried in the next session.
- **Project index**: it covers every language downloaded so far, but never starts a download. In a project that mixes languages (`.ts` with `.tsx` or `.js`), references and rename miss the files of a language until you have opened one of them once. A rename that leaves such files out warns you.
- **Removal**: delete `stdpath('data')/nvim-treesitter-locals/parsers/`.

Only the parser is downloaded, not highlight queries. If your config calls `vim.treesitter.start()` for every filetype, it now succeeds for these languages and turns off the regular syntax highlighting with nothing to replace it. Check for a query first:

```lua
vim.api.nvim_create_autocmd("FileType", {
  callback = function(args)
    local lang = vim.treesitter.language.get_lang(args.match)
    if lang and vim.treesitter.language.add(lang) and vim.treesitter.query.get(lang, "highlights") then
      vim.treesitter.start(args.buf, lang)
    end
  end,
})
```

### In-process LSP server

With `lsp = true` a server named `ts-locals` attaches to supported buffers. It runs inside Neovim and makes the standard LSP entry points work without a language server:

| Request                 | Through                                              |
| ----------------------- | ---------------------------------------------------- |
| Definition              | `vim.lsp.buf.definition()`, `<C-]>`                  |
| Declaration             | `vim.lsp.buf.declaration()`                          |
| References              | `vim.lsp.buf.references()`, `grr`                    |
| Call hierarchy          | `vim.lsp.buf.incoming_calls()`, `outgoing_calls()`   |
| Rename (whole project)  | `vim.lsp.buf.rename()`, `grn`                        |
| Code actions            | `vim.lsp.buf.code_action()`, `gra` (extract / inline variable) |
| Hover                   | `vim.lsp.buf.hover()`, `K`                           |
| Signature help          | `vim.lsp.buf.signature_help()`, insert-mode `<C-s>`  |
| Completion              | `vim.lsp.omnifunc` (`<C-x><C-o>`), `vim.lsp.completion`, completion plugins |
| Document highlight      | `vim.lsp.buf.document_highlight()`                   |
| Document symbols        | `vim.lsp.buf.document_symbol()`, `gO`                |
| Workspace symbols       | `vim.lsp.buf.workspace_symbol()`                     |

LSP pickers (Snacks, Telescope, fzf-lua) work with it too. For each request the server stands down when a real language server attached to the buffer supports that request, so results are never duplicated.

### Available Keymaps

| Key                    | Description                                         |
| ---------------------- | --------------------------------------------------- |
| `goto_definition`      | Go to definition (LSP → treesitter fallback)        |
| `goto_definition_ts`   | Go to definition (treesitter only)                  |
| `goto_declaration`     | Go to declaration (prototype, or the import)        |
| `goto_next_usage`      | Next usage in the buffer (wraps around)             |
| `goto_previous_usage`  | Previous usage in the buffer (wraps around)         |
| `smart_rename`         | Rename symbol (LSP → treesitter fallback)           |
| `smart_rename_ts`      | Rename symbol (treesitter only)                     |
| `goto_implementation`  | List all usages, definitions excluded               |
| `find_references_xref` | List all occurrences, definitions included          |
| `signature_help`       | Signature of the call around the cursor (normal and insert mode) |
| `extract_variable`     | Extract the selected expression into a variable (visual mode) |
| `inline_variable`      | Replace the variable under the cursor by its value  |

No keys are set by default. With `lsp = true` Neovim's own keys already cover rename, references, code actions (extract and inline), hover and signature help, so the four in the example above are enough. Without it, this is a complete set on the same keys:

```lua
keymaps = {
  goto_definition = "gd",
  goto_declaration = "gD",
  goto_next_usage = "]]",
  goto_previous_usage = "[[",
  smart_rename = "grn",
  find_references_xref = "grr",
  goto_implementation = "gri",
  signature_help = "<C-s>",
  extract_variable = "<Leader>rv", -- visual mode
  inline_variable = "<Leader>ri",
}
```

### Cross-File Options

`cross_file = true` indexes the project the buffer belongs to. Pass a table to adjust it:

```lua
cross_file = {
  root_markers = { ".git", "Makefile", "compile_commands.json" }, -- default, in priority order
  file_patterns = { "*.c", "*.h" }, -- only index matching files (default: every supported language)
}
```

The index holds the symbols files share (top-level definitions, members, and names a file uses but does not define). It is built in the background when you open a file that no language server handles, otherwise on first use, refreshed when files change, follows unsaved buffers, and is stored in `stdpath('cache')/nvim-treesitter-locals/`. Ignored files, files over 1 MB and a project root equal to your home directory are skipped.

## How accurate is it?

Names are resolved through real scopes: shadowing, declaration order, closures, and fields kept apart from variables of the same name. Across files, a top-level definition is linked to the files that import it. In Go the files of a package see each other's names without an import, and so do files in C, C++, Java, Lua, Zig and JavaScript or TypeScript scripts where a name is global. In Python, Rust and for `export`ed names of JavaScript and TypeScript only an import counts: a name nothing in the file brings in is a builtin or comes from a library.

Treesitter has no type information, so members (`obj.name`) are matched by name and then narrowed by how they are reached: `self.name`, `Class.name` and `module.name` find their definition; `some_variable.name` matches every definition of `name`. When a rename meets occurrences that could belong to another definition, or other definitions that may have to change with it (an overridden method), it leaves them alone and tells you how many.

What the other features can and cannot do follows from that:

- **Declaration** is a prototype or forward declaration where the language has them, otherwise the import that brings the name into the file.
- **Imports** are followed to the file they name (`require('a.b')`, `from a import b`, `import { b } from './a'`, `use a::b`), so an alias or imported name finds the right file even when several files define the name. References include the uses of an alias (`say` in `import { notify as say }`), a rename leaves the alias as it is. `tsconfig.json` is not read: `@/lib/x` and `~/lib/x` match files whose path ends in `lib/x`.
- **Call hierarchy** groups references by the function they sit in. Every use counts, not only calls.
- **Signature help** shows the text of the declaration. Among overloads it picks the one that takes as many arguments as are written; types are not compared. A call that creates an object shows the constructor. Calls through values (function pointers, lambdas) give nothing.
- **Completion** offers names visible at the cursor, exports of other files and keywords. After `a.` it offers the members of the module or class `a` names when that can be told, otherwise every member with the typed prefix.
- **Extract and inline variable** only act when the result still parses, and refuse instead of guessing (a variable that is written again is not inlined, nor is a value with a call in it into several uses, a loop or a closure; an expression in a loop header is not extracted).

Language-specific rules exist for C, C++, Go, Java, JavaScript, Lua, Python, Rust, TSX, TypeScript and Zig. Other languages work from their `locals` query alone, which is usually less precise.

## Lua API

All features are plain functions; `setup()` is only needed for options, keymaps and the LSP server.

| Function                                       | Description                                        |
| ---------------------------------------------- | -------------------------------------------------- |
| `navigation.goto_definition(bufnr?)`           | Go to definition (LSP → treesitter fallback)       |
| `navigation.goto_definition_ts(bufnr?)`        | Go to definition (treesitter only)                 |
| `navigation.goto_declaration(bufnr?)`          | Go to declaration                                  |
| `navigation.goto_next_usage(bufnr?)`           | Next usage (wraps around)                          |
| `navigation.goto_previous_usage(bufnr?)`       | Previous usage (wraps around)                      |
| `navigation.goto_implementation(bufnr?)`       | List all usages                                    |
| `xref.find_references(bufnr?)`                 | List all occurrences                               |
| `rename.smart_rename(bufnr?)`                  | Rename symbol (LSP → treesitter fallback)          |
| `rename.smart_rename_ts(bufnr?)`               | Rename symbol (treesitter only)                    |
| `refactor.extract_variable(bufnr?, range?, name?)` | Extract an expression (default: the visual selection) into a variable; asks for the name when omitted |
| `refactor.inline_variable(bufnr?, pos?)`       | Inline the local variable at the cursor            |
| `signature.signature_help()`                   | Show the signature of the call around the cursor   |
| `highlight.enable(bufnr?)` / `disable` / `toggle` | Auto-highlight for a buffer                     |
| `highlight.highlight_definitions(bufnr?)`      | Highlight once                                     |
| `highlight.clear_highlights(bufnr?)`           | Clear                                              |

Modules live under `require('nvim-treesitter-locals.<module>')`. One result jumps directly; several open a picker. A rename edits every affected buffer and leaves them unsaved (`:wall` to write).

The engine itself is `require('nvim-treesitter-locals.symbols')`: `definition`, `declaration`, `references`, `rename`, `hover`, `workspace`, `incoming_calls`, `outgoing_calls` (asynchronous, take a callback) and `highlights`, `document`, `prepare_rename` (synchronous). `signature.signature(bufnr, pos, cb)` and `completion.complete(bufnr, pos, cb)` work the same way.

### Adding a language

A language works as soon as it has a parser and a `locals` query. To make it precise, add `lua/nvim-treesitter-locals/lang/<language>.lua` returning a table of rules; the fields are documented in `lang.lua`, and the existing packs are examples.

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
