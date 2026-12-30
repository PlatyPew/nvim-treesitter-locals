local api = vim.api
local symbols = require('nvim-treesitter-locals.symbols')

local M = {}

local function warn(msg)
  vim.notify('nvim-treesitter-locals: ' .. msg, vim.log.levels.WARN)
end

--- Rename the symbol under the cursor with treesitter, in every file that uses it when
--- `cross_file` is enabled. Changed buffers are left unsaved. On the name of a module in an import the
--- file is renamed as well.
---@param bufnr? integer
function M.smart_rename_ts(bufnr)
  bufnr = (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
  local pos = symbols.cursor(bufnr)
  local tick = api.nvim_buf_get_changedtick(bufnr)

  local function rename(new_name)
    symbols.rename(bufnr, pos, new_name, function(err, locs, skipped, unread)
      if err or not locs then
        return warn(err or 'rename failed')
      end
      local files = {}
      for _, loc in ipairs(locs) do
        local buf = loc.bufnr or vim.fn.bufnr(loc.file)
        if buf ~= -1 and api.nvim_buf_is_loaded(buf) and not vim.bo[buf].modifiable then
          return warn(vim.fn.fnamemodify(loc.file, ':~:.') .. ' is not modifiable, rename cancelled')
        end
        files[loc.file] = true
      end
      local edit = require('nvim-treesitter-locals.lsp').workspace_edit(locs, new_name)
      if api.nvim_buf_get_name(bufnr) == '' then -- no URI leads back to it, and nothing else uses it
        vim.lsp.util.apply_text_edits(select(2, next(edit.changes)), bufnr, 'utf-8')
      else
        vim.lsp.util.apply_workspace_edit(edit, 'utf-8')
      end
      require('nvim-treesitter-locals.ui').renamed(#locs, vim.tbl_count(files), skipped, unread)
    end)
  end

  local function rename_module(new_name)
    require('nvim-treesitter-locals.lsp').rename_module(bufnr, pos, new_name, function(err, edit)
      if err then
        warn(err)
      elseif edit then
        vim.lsp.util.apply_workspace_edit(edit, 'utf-8')
      end
    end)
  end

  symbols.module_at(bufnr, pos, function(module, err)
    local target = module or not err and symbols.prepare_rename(bufnr, pos)
    if not target then
      return warn(err or 'nothing to rename here')
    end
    vim.ui.input({ prompt = 'New name: ', default = target.name }, function(new_name)
      if not new_name or new_name == '' or new_name == target.name then
        return
      end
      if not api.nvim_buf_is_valid(bufnr) or api.nvim_buf_get_changedtick(bufnr) ~= tick then
        return warn('the buffer changed, rename cancelled')
      end
      (module and rename_module or rename)(new_name)
    end)
  end)
end

--- Rename the symbol under the cursor: a language server when one is attached, treesitter
--- otherwise.
---@param bufnr? integer
function M.smart_rename(bufnr)
  bufnr = (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
  if require('nvim-treesitter-locals.lsp').has_server(bufnr, 'textDocument/rename') then
    vim.lsp.buf.rename()
  else
    M.smart_rename_ts(bufnr)
  end
end

return M
