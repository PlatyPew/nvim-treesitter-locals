# nvim-treesitter-locals

Go to definition, find references, rename, hover, completion and more, powered by Treesitter instead of a language server. Works in the current buffer or across the whole project.

A rewrite of [nvim-treesitter-refactor](https://github.com/nvim-treesitter/nvim-treesitter-refactor), which no longer works with nvim-treesitter's main branch.

## Install

Needs Neovim >= 0.12 (tag `0.5.4` is the last version for 0.11) and a Treesitter parser for each language (Neovim bundles C and Lua; for others see [Prebuilt parsers](#prebuilt-parsers)). Optional: `git` or `ripgrep` so project scans respect `.gitignore`, and [snacks.nvim](https://github.com/folke/snacks.nvim) for a picker instead of the quickfix list.

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "PlatyPew/nvim-treesitter-locals",
  opts = {
    lsp = true,                   -- make Neovim's LSP keys work (see below)
    cross_file = true,            -- work across the project, not just the buffer
    highlight_definitions = true, -- highlight the symbol under the cursor
    unused = false,               -- true: fade unused local variables and imports
    parsers = false,              -- true: download a missing parser when a file needs it (see below)
    ensure_installed = {},        -- parsers to download after startup, e.g. { "cpp", "go" }
    keymaps = {
      goto_definition = "gd",
      goto_declaration = "gD",
      goto_next_usage = "]]",
      goto_previous_usage = "[[",
    },
  },
}
```

With any other plugin manager, pass the same `opts` table to `require("nvim-treesitter-locals").setup()`. Every option is off by default, except `rename_files`.

## Keymaps

No keys are set by default. Give any of these a key in `keymaps`:

| Name                     | Description                                                     |
| ------------------------ | --------------------------------------------------------------- |
| `goto_definition` *      | Go to definition                                                |
| `goto_declaration` *     | Go to declaration (prototype, or the import)                    |
| `goto_next_usage`        | Next usage in the buffer                                        |
| `goto_previous_usage`    | Previous usage in the buffer                                    |
| `smart_rename` *         | Rename                                                          |
| `goto_implementation` *  | Go to subtypes or overriding methods, else to the body          |
| `goto_type_definition` * | Go to the type of a variable, field or function's result        |
| `list_usages`            | List all usages, without definitions                            |
| `list_importers`         | List what imports the current file (needs `cross_file`)         |
| `find_references_xref` * | List all usages and definitions                                 |

\* Uses a language server when one that supports it is attached, Treesitter otherwise. Add `_ts` to the name (`goto_definition_ts`) to always use Treesitter.

Removed in 0.6: `extract_variable` and `inline_variable`, with the code actions for them, and `signature_help` (with `lsp = true`, use Neovim's `<C-s>` in insert mode).

A rename can change many files. It leaves the buffers unsaved, so review them and write with `:wall`.

On a module name in an import (Python, JavaScript/TypeScript, Lua, C, C++, Zig; needs `cross_file`), rename asks first, then renames the file and updates its imports.

## In-process LSP server

With `lsp = true`, a small server named `ts-locals` runs inside Neovim and answers from Treesitter. Neovim's own LSP keys and functions, LSP pickers and completion plugins then work without a language server:

- `K` hover, `grn` rename, `grr` references, `gri` implementations, `grt` type definition
- Renaming a file or folder in snacks.nvim, oil.nvim or another explorer that tells language servers updates the imports of it (Python, JavaScript/TypeScript, Lua, C, C++, Zig; needs `cross_file`). Turn it off with `rename_files = false`; `:help nvim-treesitter-locals-file-rename` lists the known problems
- `vim.lsp.buf.typehierarchy('subtypes')` or `('supertypes')` lists the subtypes or supertypes of a type
- `gO` document symbols, `<C-s>` signature help and `<C-x><C-o>` completion (both in insert mode)
- The completion menu of Neovim, blink.cmp, mini.completion and others shows the declaration of the selected name and the comment above it, as `K` does

When a real language server supports a request, `ts-locals` leaves that request to it, so there are no duplicate results.

## Unused names

With `unused = true`, local variables and imports that nothing uses are shown faded, and nothing else happens: no diagnostics, signs or messages. It looks once you pause after a change, never in insert mode, and leaves buffers with a language server alone. Only names that are certainly unused are faded, so it misses many: `:help nvim-treesitter-locals-unused`.

## Prebuilt parsers

With `parsers = true`, opening a C++, Go, Java, JavaScript, Python, Rust, TSX, TypeScript or Zig file with no parser installed downloads one with `curl`. These are binaries from this repository's [GitHub releases](https://github.com/PlatyPew/nvim-treesitter-locals/releases), checked against SHA-256 hashes shipped with the plugin before they are loaded. Builds exist for macOS arm64 and for Linux arm64 and x86_64 (glibc).

`ensure_installed = { "cpp", "go", "typescript" }` downloads the listed ones shortly after startup instead, before you open such a file. It works with or without `parsers = true`: alone, only the listed languages are ever downloaded. Installed parsers are left alone, and one that is downloaded already costs nothing until a file needs it.

They come without highlight queries. If your config calls `vim.treesitter.start()` for every filetype, see `:help nvim-treesitter-locals-parsers` first, or those files lose their highlighting.

## How it works

- **Scopes**: Treesitter parses the file, and a `locals` query finds its scopes, definitions and references. Names are resolved through those scopes, so shadowed variables stay apart.
- **Project index**: with `cross_file`, the project's files are scanned in the background for the names they share, and imports link them together (JS/TS aliases through `tsconfig.json` or `jsconfig.json`). The index is cached on disk (compressed when `zstd` or `gzip` is installed) and refreshed when files change.
- **No types**: Treesitter does not know what type a variable has. `self.member`, `Class.member` and `module.member` find their definition, but `obj.member` matches every definition of `member`, except in Java where the code names the class of `obj`. A rename skips the uses it is unsure about and tells you how many. Go to type works where the code names the type (`user: User`, `user = User()`).

There are built-in rules for C, C++, Go, Java, JavaScript, Lua, Python, Rust, TSX, TypeScript and Zig. Other languages need a parser and a `locals` query, and are usually less precise.

For all options, the Lua API, commands, highlight groups, accuracy limits and adding a language, see `:help nvim-treesitter-locals`.

## Misc

Did I vibe-code this? Yes, I did.
Am I proud of it? No, I'm not.
I'm so sorry but I just needed this plugin so badly I had to vibe-code it myself.
Sorry to all software developers out there, I have failed you.
