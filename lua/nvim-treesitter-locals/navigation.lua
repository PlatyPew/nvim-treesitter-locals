local api = vim.api
local locations = require('nvim-treesitter-locals.locations')
local lookup = require('nvim-treesitter-locals.lookup')
local symbols = require('nvim-treesitter-locals.symbols')
local ui = require('nvim-treesitter-locals.ui')

local M = {}

local function resolve(bufnr)
  return (not bufnr or bufnr == 0) and api.nvim_get_current_buf() or bufnr
end

-- What to go to, and the title of the list when there are several. Defines, each taking `bufnr?`:
--   M.goto_definition,     M.goto_definition_ts
--   M.goto_declaration,    M.goto_declaration_ts: a prototype, or the import that brings the symbol
--                          into the file
--   M.goto_implementation, M.goto_implementation_ts: the subtypes of a type, the methods that
--                          override a method, else the body of the symbol
--   M.goto_type_definition, M.goto_type_definition_ts: the type of a variable, field or function
local TARGETS = {
  definition = 'Definition',
  declaration = 'Declaration',
  implementation = 'Implementations',
  type_definition = 'Type definitions',
  references = 'References', -- public in xref.lua
}

for target, title in pairs(TARGETS) do
  local name = 'goto_' .. target
  local name_ts = name .. '_ts'

  --- Go to the target of the symbol under the cursor (treesitter only).
  ---@param bufnr? integer
  M[name_ts] = function(bufnr)
    bufnr = resolve(bufnr)
    symbols[target](bufnr, locations.cursor(bufnr), function(locs)
      ui.show(locs, title)
    end)
  end

  --- Go to the target of the symbol under the cursor: a language server when one is attached,
  --- treesitter otherwise.
  ---@param bufnr? integer
  M[name] = function(bufnr)
    bufnr = resolve(bufnr)
    if
      require('nvim-treesitter-locals.lsp').has_server(
        bufnr,
        'textDocument/' .. target:gsub('_d', 'D')
      )
    then
      vim.lsp.buf[target]()
    else
      M[name_ts](bufnr)
    end
  end
end

--- List every usage of the symbol under the cursor (imports included, definitions not), across the project
--- when `cross_file` is enabled.
---@param bufnr? integer
function M.list_usages(bufnr)
  bufnr = resolve(bufnr)
  lookup.usages(bufnr, locations.cursor(bufnr), function(locs)
    ui.show(locs, 'Usages')
  end)
end

--- List the imports of the buffer's file in the project. Needs `cross_file`.
---@param bufnr? integer
function M.list_importers(bufnr)
  bufnr = resolve(bufnr)
  local name = ui.short(api.nvim_buf_get_name(bufnr)) -- (the buffer may be gone when the answer is there)
  lookup.importers(bufnr, function(locs, err)
    if err then
      return ui.warn(err)
    end
    ui.show(locs, 'Importers', 'nothing imports ' .. name)
  end)
end

--- Jump `step` occurrences forward (or backward) in the buffer, times the count, wrapping around.
local function goto_usage(bufnr, step)
  bufnr = resolve(bufnr)
  local pos = locations.cursor(bufnr)
  local locs = lookup.highlights(bufnr, pos)
  for i, loc in ipairs(locs) do
    if loc.row == pos[1] and loc.col <= pos[2] and pos[2] <= loc.end_col then
      return ui.jump(locs[(i - 1 + step * vim.v.count1) % #locs + 1], #locs == 1)
    end
  end
  ui.show({}, 'Usages')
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
