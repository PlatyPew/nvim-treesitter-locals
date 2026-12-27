-- Showing locations: jump when there is one, pick when there are several.

local api = vim.api

local M = {}

---@param loc tsl.Location
function M.jump(loc)
  vim.cmd("normal! m'") -- so <C-o> comes back
  local buf = loc.bufnr or vim.fn.bufadd(loc.file)
  vim.bo[buf].buflisted = true
  api.nvim_win_set_buf(0, buf)
  api.nvim_win_set_cursor(0, { loc.row + 1, loc.col })
  vim.cmd('normal! zv')
end

--- Jump to the only location, or list several in Snacks.picker (when installed) or quickfix.
---@param locs tsl.Location[]
---@param title string
function M.show(locs, title)
  if #locs == 0 then
    return vim.notify('nvim-treesitter-locals: nothing found', vim.log.levels.INFO)
  elseif #locs == 1 then
    return M.jump(locs[1])
  end
  local items = vim.lsp.util.locations_to_items(vim.tbl_map(function(loc)
    return {
      uri = loc.bufnr and vim.uri_from_bufnr(loc.bufnr) or vim.uri_from_fname(loc.file),
      range = { start = { line = loc.row, character = loc.col }, ['end'] = { line = loc.row, character = loc.end_col } },
    }
  end, locs), 'utf-8')

  local snacks = rawget(_G, 'Snacks')
  if snacks and snacks.picker then
    snacks.picker({
      title = title,
      items = vim.tbl_map(function(item)
        return { text = item.filename .. ' ' .. item.text, file = item.filename, pos = { item.lnum, item.col - 1 }, line = item.text }
      end, items),
      format = 'file',
      preview = 'file',
    })
  else
    vim.fn.setqflist({}, ' ', { title = title, items = items })
    vim.cmd('botright copen')
  end
end

return M
