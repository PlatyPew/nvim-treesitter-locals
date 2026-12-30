local api = vim.api
local symbols = require('nvim-treesitter-locals.symbols')
local ui = require('nvim-treesitter-locals.ui')

local M = {}

local function resolve(bufnr)
  return (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
end

--- Go to the definition of the symbol under the cursor (treesitter only).
---@param bufnr? integer
function M.goto_definition_ts(bufnr)
  bufnr = resolve(bufnr)
  symbols.definition(bufnr, symbols.cursor(bufnr), function(locs)
    ui.show(locs, 'Definition')
  end)
end

--- Go to the definition of the symbol under the cursor: a language server when one is
--- attached, treesitter otherwise.
---@param bufnr? integer
function M.goto_definition(bufnr)
  bufnr = resolve(bufnr)
  if require('nvim-treesitter-locals.lsp').has_server(bufnr, 'textDocument/definition') then
    vim.lsp.buf.definition()
  else
    M.goto_definition_ts(bufnr)
  end
end

--- Go to the declaration of the symbol under the cursor: its prototype, or the import that
--- brings it into the file (treesitter only).
---@param bufnr? integer
function M.goto_declaration_ts(bufnr)
  bufnr = resolve(bufnr)
  symbols.declaration(bufnr, symbols.cursor(bufnr), function(locs)
    ui.show(locs, 'Declaration')
  end)
end

--- Go to the declaration of the symbol under the cursor: a language server when one is
--- attached, treesitter otherwise.
---@param bufnr? integer
function M.goto_declaration(bufnr)
  bufnr = resolve(bufnr)
  if require('nvim-treesitter-locals.lsp').has_server(bufnr, 'textDocument/declaration') then
    vim.lsp.buf.declaration()
  else
    M.goto_declaration_ts(bufnr)
  end
end

--- Go to what implements the symbol under the cursor: the subtypes of a type, the methods that
--- override a method (treesitter only).
---@param bufnr? integer
function M.goto_implementation_ts(bufnr)
  bufnr = resolve(bufnr)
  symbols.implementation(bufnr, symbols.cursor(bufnr), function(locs)
    ui.show(locs, 'Implementations')
  end)
end

--- Go to what implements the symbol under the cursor: a language server when one is attached,
--- treesitter otherwise.
---@param bufnr? integer
function M.goto_implementation(bufnr)
  bufnr = resolve(bufnr)
  if require('nvim-treesitter-locals.lsp').has_server(bufnr, 'textDocument/implementation') then
    vim.lsp.buf.implementation()
  else
    M.goto_implementation_ts(bufnr)
  end
end

--- List every usage of the symbol under the cursor (definitions excluded), across the project
--- when `cross_file` is enabled.
---@param bufnr? integer
function M.list_usages(bufnr)
  bufnr = resolve(bufnr)
  symbols.references(bufnr, symbols.cursor(bufnr), function(locs)
    ui.show(vim.tbl_filter(function(loc)
      return not loc.def
    end, locs), 'Usages')
  end)
end

--- Jump `step` occurrences forward (or backward) in the buffer, wrapping around.
local function goto_usage(bufnr, step)
  bufnr = resolve(bufnr)
  local pos = symbols.cursor(bufnr)
  local locs = symbols.highlights(bufnr, pos)
  for i, loc in ipairs(locs) do
    if loc.row == pos[1] and loc.col <= pos[2] and pos[2] <= loc.end_col then
      return ui.jump(locs[(i - 1 + step) % #locs + 1])
    end
  end
end

--- Go to the next usage of the symbol under the cursor (wraps around).
---@param bufnr? integer
function M.goto_next_usage(bufnr)
  goto_usage(bufnr, 1)
end

--- Go to the previous usage of the symbol under the cursor (wraps around).
---@param bufnr? integer
function M.goto_previous_usage(bufnr)
  goto_usage(bufnr, -1)
end

return M
