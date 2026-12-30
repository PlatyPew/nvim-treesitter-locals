local symbols = require('nvim-treesitter-locals.symbols')

local M = {}

--- List every occurrence of the symbol under the cursor, definitions included, across the
--- project when `cross_file` is enabled (treesitter only).
---@param bufnr? integer
function M.find_references_ts(bufnr)
  bufnr = (not bufnr or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  symbols.references(bufnr, symbols.cursor(bufnr), function(locs)
    require('nvim-treesitter-locals.ui').show(locs, 'References')
  end)
end

--- List every occurrence of the symbol under the cursor, definitions included: a language server
--- when one is attached, treesitter otherwise.
---@param bufnr? integer
function M.find_references(bufnr)
  bufnr = (not bufnr or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  if require('nvim-treesitter-locals.lsp').has_server(bufnr, 'textDocument/references') then
    vim.lsp.buf.references()
  else
    M.find_references_ts(bufnr)
  end
end

return M
