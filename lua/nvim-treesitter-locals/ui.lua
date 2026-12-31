-- Showing locations: jump when there is one, pick when there are several.

local api = vim.api

local M = {}

---@param msg string
function M.warn(msg)
  vim.notify('nvim-treesitter-locals: ' .. msg, vim.log.levels.WARN)
end

---@param path string
---@return string the path as we show it
function M.short(path)
  return vim.fn.fnamemodify(path, ':~:.')
end

---@param loc tsl.Location
---@param only? boolean it is the only result: say so when the cursor is on it
function M.jump(loc, only)
  local buf, cur = loc.bufnr or vim.fn.bufadd(loc.file), api.nvim_win_get_cursor(0)
  if
    only
    and buf == api.nvim_get_current_buf()
    and cur[1] == loc.row + 1
    and loc.col <= cur[2]
    and cur[2] <= loc.end_col
  then
    return vim.notify('nvim-treesitter-locals: already at the only result', vim.log.levels.INFO)
  end
  vim.cmd("normal! m'") -- so <C-o> comes back
  vim.bo[buf].buflisted = true
  api.nvim_win_set_buf(0, buf)
  api.nvim_win_set_cursor(0, { loc.row + 1, loc.col })
  vim.cmd('normal! zv')
end

--- What `symbols.hover` found, for the protocol: with file and line when it is in another file.
---@param hover { lines: string[], filetype: string, loc: tsl.Location }
---@return lsp.MarkupContent
function M.markdown(hover)
  local value = ('```%s\n%s\n```'):format(hover.filetype, table.concat(hover.lines, '\n'))
  if not hover.loc.bufnr then
    value = value .. ('\n\n*%s:%d*'):format(M.short(hover.loc.file), hover.loc.row + 1)
  end
  return { kind = 'markdown', value = value }
end

--- Jump to the only location, or list several in Snacks.picker (when installed) or quickfix.
---@param locs tsl.Location[]
---@param title string
---@param none? string what to say when there is none
function M.show(locs, title, none)
  if #locs == 0 then
    return vim.notify('nvim-treesitter-locals: ' .. (none or 'nothing found'), vim.log.levels.INFO)
  elseif #locs == 1 then
    return M.jump(locs[1], true)
  end
  local items
  if locs[1].file == '' then -- an unnamed buffer: all of them are in it, and no URI leads back to it
    items = vim.tbl_map(function(loc)
      local line = api.nvim_buf_get_lines(loc.bufnr, loc.row, loc.row + 1, false)[1]
      return {
        bufnr = loc.bufnr,
        lnum = loc.row + 1,
        col = loc.col + 1,
        end_col = loc.end_col + 1,
        text = line,
      }
    end, locs)
  else
    -- (required here: lsp.lua requires this module when it loads)
    local location = require('nvim-treesitter-locals.lsp').location
    items = vim.lsp.util.locations_to_items(vim.tbl_map(location, locs), 'utf-8')
  end

  local snacks = rawget(_G, 'Snacks')
  if snacks and snacks.picker then
    snacks.picker({
      title = title,
      items = vim.tbl_map(function(item)
        return {
          text = (item.filename or '') .. ' ' .. item.text,
          file = item.filename,
          buf = item.bufnr,
          pos = { item.lnum, item.col - 1 },
          line = item.text,
        }
      end, items),
      format = 'file',
      preview = 'file',
    })
  else
    vim.fn.setqflist({}, ' ', { title = title, items = items })
    vim.cmd('botright copen')
  end
end

--- Report a rename that touched other files or may be incomplete.
---@param locs tsl.Location[]
---@param edit lsp.WorkspaceEdit
---@param new_name string
---@param skipped integer? this and what follows: see rename_symbol.rename
---@param unread integer?
---@param overrides integer? how many of the skipped are methods that may override it, or be overridden
---@param file string? the file that has to be called like the renamed class
---@param macros integer? how many of the skipped stand in the body of a `#define`
function M.renamed(locs, edit, new_name, skipped, unread, overrides, file, macros)
  skipped, unread = skipped or 0, unread or 0
  local parts, files = {}, vim.tbl_count(edit.changes)
  if files > 1 then
    parts[1] = ('Renamed %d occurrences in %d files (not saved: use :wall).'):format(#locs, files)
  end
  if skipped > 0 then
    parts[#parts + 1] = ('Left %d occurrences that may belong to another definition.'):format(
      skipped
    )
    if (overrides or 0) > 0 then
      parts[#parts + 1] = ('%d of them are methods that may override this one, or be overridden by it.'):format(
        overrides
      )
    end
    if (macros or 0) > 0 then
      parts[#parts + 1] = ('%d of them stand in the body of a #define, which the parser does not read.'):format(
        macros
      )
    end
  end
  if unread > 0 then
    parts[#parts + 1] = ('Did not look in %d files of related languages without a usable parser.'):format(
      unread
    )
  end
  if file then
    parts[#parts + 1] = ('Now rename the file %s to %s.java: a public class needs a file of its name.'):format(
      M.short(file),
      new_name
    )
  end
  if #parts > 0 then
    vim.notify(
      table.concat(parts, ' '),
      (file or skipped + unread > 0) and vim.log.levels.WARN or vim.log.levels.INFO
    )
  end
end

--- Report what a moved file or folder did to the imports of the project.
---@param files string[] files with edited imports
---@param move tsl.Move
---@param renamed? string what else was done
function M.moved(files, move, renamed)
  local function names(paths)
    return table.concat(vim.tbl_map(M.short, paths), ', ')
  end
  local parts = { renamed }
  if #files > 0 then
    local unsaved = vim.iter(files):any(function(file)
      return vim.bo[vim.fn.bufadd(file)].modified
    end)
    parts[#parts + 1] = ('Updated imports in %d files%s.'):format(
      #files,
      unsaved and ' (not saved: use :wall)' or ''
    )
  end
  local fine = #parts
  if move.skipped > 0 then
    parts[#parts + 1] = ('Left %d imports that may need an edit.'):format(move.skipped)
  end
  if #move.captured > 0 then
    parts[#parts + 1] = ('Imports now mean the moved file in: %s.'):format(names(move.captured))
  end
  if #move.configs > 0 then
    parts[#parts + 1] = ('The old path is still named in: %s.'):format(names(move.configs))
  end
  if (move.unread or 0) > 0 then
    parts[#parts + 1] = ('Did not look in %d files of related languages without a usable parser.'):format(
      move.unread
    )
  end
  if #parts > 0 then
    vim.notify(
      table.concat(parts, ' '),
      #parts > fine and vim.log.levels.WARN or vim.log.levels.INFO
    )
  end
end

return M
