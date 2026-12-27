local api = vim.api
local symbols = require('nvim-treesitter-locals.symbols')

local M = {}

local ns = api.nvim_create_namespace('nvim-treesitter-locals-highlight')
local augroup_name = 'NvimTreesitterLocalsHighlight'
local enabled_bufs = {} ---@type table<integer, boolean>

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
  if enabled_bufs[bufnr] then
    return
  end
  enabled_bufs[bufnr] = true

  local group = api.nvim_create_augroup(augroup_name .. bufnr, { clear = true })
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
  api.nvim_create_autocmd('BufWipeout', {
    group = group,
    buffer = bufnr,
    callback = function()
      enabled_bufs[bufnr] = nil
    end,
  })
end

--- Disable automatic highlight of definitions for a buffer.
---@param bufnr? integer
function M.disable(bufnr)
  bufnr = (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
  if not enabled_bufs[bufnr] then
    return
  end
  enabled_bufs[bufnr] = nil
  M.clear_highlights(bufnr)
  api.nvim_del_augroup_by_name(augroup_name .. bufnr)
end

--- Toggle automatic highlight of definitions for a buffer.
---@param bufnr? integer
function M.toggle(bufnr)
  bufnr = (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
  if enabled_bufs[bufnr] then
    M.disable(bufnr)
  else
    M.enable(bufnr)
  end
end

return M
