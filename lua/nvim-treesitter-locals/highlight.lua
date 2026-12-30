local api = vim.api
local symbols = require('nvim-treesitter-locals.symbols')

local M = {}

local ns = api.nvim_create_namespace('nvim-treesitter-locals-highlight')
-- The autocmds of a buffer in this group are what makes it enabled; they go away with the buffer.
local group = api.nvim_create_augroup('NvimTreesitterLocalsHighlight', { clear = true })

--- Highlight the definition and all usages of the symbol under the cursor.
---@param bufnr? integer
function M.highlight_definitions(bufnr)
  bufnr = (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
  M.clear_highlights(bufnr)
  for _, loc in ipairs(symbols.highlights(bufnr, symbols.cursor(bufnr))) do
    api.nvim_buf_set_extmark(bufnr, ns, loc.row, loc.col, {
      end_col = loc.end_col,
      hl_group = loc.def and 'TSDefinition' or 'TSDefinitionUsage',
      priority = 200,
    })
  end
end

--- Clear all definition/usage highlights in the buffer.
---@param bufnr? integer
function M.clear_highlights(bufnr)
  api.nvim_buf_clear_namespace(bufnr or 0, ns, 0, -1)
end

--- Enable automatic highlight of definitions on CursorHold for a buffer.
---@param bufnr? integer
function M.enable(bufnr)
  bufnr = (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
  api.nvim_clear_autocmds({ group = group, buffer = bufnr }) -- enabled before: do not add them twice
  api.nvim_create_autocmd('CursorHold', {
    group = group,
    buffer = bufnr,
    callback = function()
      M.highlight_definitions(bufnr)
    end,
  })
  api.nvim_create_autocmd({ 'CursorMoved', 'InsertEnter' }, {
    group = group,
    buffer = bufnr,
    callback = function()
      M.clear_highlights(bufnr)
    end,
  })
end

--- Disable automatic highlight of definitions for a buffer, and clear what is highlighted.
---@param bufnr? integer
function M.disable(bufnr)
  bufnr = (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
  if not api.nvim_buf_is_valid(bufnr) then
    return
  end
  api.nvim_clear_autocmds({ group = group, buffer = bufnr })
  M.clear_highlights(bufnr)
end

--- Toggle automatic highlight of definitions for a buffer.
---@param bufnr? integer
function M.toggle(bufnr)
  bufnr = (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
  if #api.nvim_get_autocmds({ group = group, buffer = bufnr }) > 0 then
    M.disable(bufnr)
  else
    M.enable(bufnr)
  end
end

return M
