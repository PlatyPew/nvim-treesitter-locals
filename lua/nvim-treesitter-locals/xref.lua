local symbols = require('nvim-treesitter-locals.symbols')

local M = {}

--- List every occurrence of the symbol under the cursor, definitions included, across the
--- project when `cross_file` is enabled.
---@param bufnr? integer
function M.find_references(bufnr)
  bufnr = (not bufnr or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  symbols.references(bufnr, symbols.cursor(bufnr), function(locs)
    require('nvim-treesitter-locals.ui').show(locs, 'References')
  end)
end

return M
