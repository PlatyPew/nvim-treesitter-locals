local api = vim.api

local M = {}

---@class NvimTreesitterLocalsCrossFileOpts
---@field root_markers? string[] Project root markers, in priority order (default: {".git", "Makefile", "compile_commands.json"})
---@field file_patterns? string[] Only index files matching one of these globs (default: every file whose language has a locals query)

---@class NvimTreesitterLocalsOpts
---@field highlight_definitions? boolean Highlight the symbol under the cursor on CursorHold (default: false)
---@field keymaps? NvimTreesitterLocalsKeymaps Buffer-local keybindings
---@field cross_file? NvimTreesitterLocalsCrossFileOpts|boolean Work across the whole project (default: false)
---@field lsp? boolean Attach an in-process LSP server answering from treesitter (default: false)
---@field rename_files? boolean Update imports when a file explorer renames a file, with `lsp` and `cross_file` (default: true)
---@field parsers? boolean Download a prebuilt parser when a language has none installed (default: false)
---@field unused? boolean Fade unused local variables and imports (default: false)
---@field ensure_installed? string[] Languages to download a prebuilt parser for after startup when none is installed (default: {})

---@class NvimTreesitterLocalsKeymaps
---@field goto_definition? string|false Go to definition (LSP -> treesitter fallback)
---@field goto_definition_ts? string|false Go to definition (treesitter only)
---@field goto_declaration? string|false Go to declaration, a prototype or import (LSP -> treesitter fallback)
---@field goto_declaration_ts? string|false Go to declaration (treesitter only)
---@field goto_next_usage? string|false Next usage (wraps around)
---@field goto_previous_usage? string|false Previous usage (wraps around)
---@field smart_rename? string|false Rename symbol (LSP -> treesitter fallback)
---@field smart_rename_ts? string|false Rename symbol (treesitter only)
---@field goto_implementation? string|false Go to subtypes or overriding methods, else to the body (LSP -> treesitter fallback)
---@field goto_implementation_ts? string|false Go to subtypes or overriding methods, else to the body (treesitter only)
---@field goto_type_definition? string|false Go to the type of a variable, field or function (LSP -> treesitter fallback)
---@field goto_type_definition_ts? string|false Go to the type of a variable, field or function (treesitter only)
---@field list_usages? string|false List all usages, definitions excluded
---@field list_importers? string|false List the imports of the current file in the project (needs cross_file)
---@field find_references_xref? string|false List all occurrences, definitions included (LSP -> treesitter fallback)
---@field find_references_xref_ts? string|false List all occurrences (treesitter only)

---@type NvimTreesitterLocalsOpts
local defaults = {
  highlight_definitions = false,
  keymaps = {},
  cross_file = false,
  lsp = false,
  rename_files = true,
  parsers = false,
  unused = false,
  ensure_installed = {},
}

local config = defaults

-- action -> { module, function, description }
local keymap_actions = {
  goto_definition = { 'navigation', 'goto_definition', 'Go to definition' },
  goto_definition_ts = { 'navigation', 'goto_definition_ts', 'Go to definition (treesitter)' },
  goto_declaration = { 'navigation', 'goto_declaration', 'Go to declaration' },
  goto_declaration_ts = { 'navigation', 'goto_declaration_ts', 'Go to declaration (treesitter)' },
  goto_next_usage = { 'navigation', 'goto_next_usage', 'Next usage' },
  goto_previous_usage = { 'navigation', 'goto_previous_usage', 'Previous usage' },
  smart_rename = { 'rename', 'smart_rename', 'Smart rename' },
  smart_rename_ts = { 'rename', 'smart_rename_ts', 'Smart rename (treesitter)' },
  goto_implementation = { 'navigation', 'goto_implementation', 'Go to implementation' },
  goto_implementation_ts = {
    'navigation',
    'goto_implementation_ts',
    'Go to implementation (treesitter)',
  },
  goto_type_definition = { 'navigation', 'goto_type_definition', 'Go to type definition' },
  goto_type_definition_ts = {
    'navigation',
    'goto_type_definition_ts',
    'Go to type definition (treesitter)',
  },
  list_usages = { 'navigation', 'list_usages', 'List usages' },
  list_importers = { 'navigation', 'list_importers', 'List importers' },
  find_references_xref = { 'xref', 'find_references', 'Find references (cross-file)' },
  find_references_xref_ts = { 'xref', 'find_references_ts', 'Find references (treesitter)' },
}

local REMOVED = { 'extract_variable', 'inline_variable', 'signature_help', 'signature_help_ts' } -- keymaps of earlier versions

--- Get resolved config. Returns defaults if setup() hasn't been called.
---@return NvimTreesitterLocalsOpts
function M.get_config()
  return config
end

--- Whether the plugin brings a locals query for the buffer's language and its parser is there. No look at
--- the query itself: to parse that and the parser's own takes up to 80 ms, which can wait until the
--- file is on the screen.
---@param buf integer
local function own(buf)
  local lang = vim.treesitter.language.get_lang(vim.bo[buf].filetype)
  if
    not lang
    or #api.nvim_get_runtime_file('lua/nvim-treesitter-locals/locals/' .. lang .. '.scm', false)
      == 0
  then
    return false
  end
  local ok, added = pcall(vim.treesitter.language.add, lang)
  return ok and added
end

--- Take back what attach() did to a buffer that turns out to have no query that fits its parser.
---@param buf integer
local function detach(buf)
  require('nvim-treesitter-locals.highlight').disable(buf)
  if config.unused then
    require('nvim-treesitter-locals.unused').disable(buf)
  end
  local ours =
    vim.lsp.get_clients({ bufnr = buf, name = require('nvim-treesitter-locals.lsp').name })[1]
  if ours then
    vim.lsp.buf_detach_client(buf, ours.id)
  end
  if not ours or #vim.lsp.get_clients({ bufnr = buf }) > 0 then
    return
  end
  -- Neovim resets its LSP defaults only when a server exits, and ours may have other buffers
  for _, option in ipairs({ 'tagfunc', 'omnifunc' }) do
    local value = vim.bo[buf][option]
    if value == vim.lsp[option] or value == 'v:lua.vim.lsp.' .. option then -- (the text: before 0.13)
      vim.bo[buf][option] = nil
    end
  end
  api.nvim_buf_call(buf, function()
    local map = vim.fn.maparg('K', 'n', false, true)
    if map.buffer == 1 and map.desc == 'vim.lsp.buf.hover()' then
      vim.keymap.del('n', 'K', { buffer = buf })
    end
  end)
end

--- Enable the configured features in a buffer whose language has a locals query.
---@param buf integer
---@param now? boolean do not wait for the first screen
local function attach(buf, now)
  if not api.nvim_buf_is_loaded(buf) or vim.bo[buf].buftype ~= '' or vim.bo[buf].filetype == '' then
    return
  end
  local commands = vim
    .iter(vim.v.argv)
    :any(function(arg) -- they run before the first screen, and may ask our server
      return arg == '-c' or arg:sub(1, 1) == '+'
    end)
  if not now and not commands and vim.v.vim_did_enter == 0 and #api.nvim_list_uis() > 0 then
    -- Neovim starts: show the file first. Later on, a request sent right after a file is opened has to
    -- find our server.
    return vim.schedule(function()
      attach(buf, true) -- (whatever the time: a vim.wait() in the user's config runs this, too)
    end)
  end
  if not own(buf) and not require('nvim-treesitter-locals.locals').supported(buf) then
    if config.parsers or #config.ensure_installed > 0 then
      require('nvim-treesitter-locals.parsers').ensure(buf, attach)
    end
    return
  end
  if config.highlight_definitions then
    require('nvim-treesitter-locals.highlight').enable(buf)
  end
  if config.unused then
    require('nvim-treesitter-locals.unused').enable(buf)
  elseif package.loaded['nvim-treesitter-locals.unused'] then -- set up again without it
    require('nvim-treesitter-locals.unused').disable(buf)
  end
  if config.lsp then
    require('nvim-treesitter-locals.lsp').start(buf)
  end
  if config.cross_file then
    -- Index ahead of the first request, unless a language server answers those or is about to: whoever
    -- starts it, by now it is attached, even when it takes long to get ready.
    -- ponytail: one that has not been started after a second costs an index nobody uses.
    vim.defer_fn(function()
      if
        not api.nvim_buf_is_valid(buf)
        or require('nvim-treesitter-locals.lsp').has_server(buf, 'textDocument/definition')
      then
        return
      end
      -- (no public way to see these; without that filter they are left out, nothing fails)
      local starting = vim
        .iter(vim.lsp.get_clients({ bufnr = buf, _uninitialized = true }))
        :any(function(client)
          return not client.initialized
        end)
      if not starting then
        local index = require('nvim-treesitter-locals.index')
        local root = index.root(buf)
        if root then
          index.update(root, function() end, nil, nil, true)
        end
      end
    end, 1000)
  end
  -- deferred so the maps win over the ones filetype plugins set (`[[`, `]]`), and to have the queries
  -- parsed before the first request without holding up the file
  vim.schedule(function()
    if not api.nvim_buf_is_loaded(buf) then
      return
    end
    if not require('nvim-treesitter-locals.locals').supported(buf) then
      return detach(buf)
    end
    for action, lhs in pairs(config.keymaps or {}) do
      local spec = keymap_actions[action]
      if lhs and spec then
        vim.keymap.set('n', lhs, function()
          require('nvim-treesitter-locals.' .. spec[1])[spec[2]]()
        end, { buffer = buf, desc = spec[3] })
      end
    end
  end)
end

--- Remember which version of its file a buffer holds: Neovim tells of a change by another program only
--- once, and a module rename saves the buffer. With the number of times it was saved, which grows
--- without BufWritePost, too.
---@param buf integer
---@param foreign? boolean the file is not what the buffer was read from or written to
local function note_version(buf, foreign)
  local name = api.nvim_buf_get_name(buf)
  if api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' and name ~= '' then
    vim.b[buf].ts_locals_version = {
      foreign and '' or require('nvim-treesitter-locals.index').stamp(name),
      vim.fn.undotree(buf).save_last,
    }
  end
end

---@param opts? NvimTreesitterLocalsOpts
function M.setup(opts)
  if vim.fn.has('nvim-0.12') == 0 then
    return vim.notify(
      'nvim-treesitter-locals needs Neovim 0.12 or newer; use tag 0.5.4 on older versions',
      vim.log.levels.WARN
    )
  end
  vim.validate('ensure_installed', opts and opts.ensure_installed, function(names)
    return vim.islist(names)
      and vim.iter(names):all(function(name)
        return type(name) == 'string'
      end)
  end, true, "a list of languages like { 'cpp', 'go' }")
  config = vim.tbl_deep_extend('force', defaults, opts or {})
  local gone = vim.tbl_filter(function(name)
    return config.keymaps and config.keymaps[name]
  end, REMOVED)
  if #gone > 0 then
    vim.notify(
      'nvim-treesitter-locals: removed in 0.6, take it out of `keymaps`: '
        .. table.concat(gone, ', '),
      vim.log.levels.WARN
    )
  end

  local group = api.nvim_create_augroup('NvimTreesitterLocalsSetup', { clear = true })
  api.nvim_create_autocmd('FileType', {
    group = group,
    callback = function(args)
      attach(args.buf)
    end,
  })
  if config.cross_file then
    api.nvim_create_autocmd({ 'BufReadPost', 'BufWritePost' }, {
      group = group,
      callback = function(args)
        -- (`:w other` leaves the buffer as far from its own file as it was)
        if
          args.event == 'BufReadPost'
          or vim.uv.fs_realpath(args.match) == vim.uv.fs_realpath(api.nvim_buf_get_name(args.buf))
        then
          note_version(args.buf)
        end
      end,
    })
    api.nvim_create_autocmd('FileChangedShellPost', {
      group = group,
      callback = function(args)
        local noted = vim.b[args.buf].ts_locals_version
        -- (after BufReadPost, when the file was read again)
        if
          noted
          and noted[1]
            ~= require('nvim-treesitter-locals.index').stamp(api.nvim_buf_get_name(args.buf))
        then
          note_version(args.buf, true)
        end
      end,
    })
  end
  -- buffers opened before setup(), e.g. the one that triggered lazy-loading
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if config.cross_file and not vim.b[buf].ts_locals_version then
      note_version(buf)
    end
    attach(buf)
  end

  if #config.ensure_installed > 0 then
    vim.defer_fn(function() -- not while Neovim starts
      require('nvim-treesitter-locals.parsers').install(config.ensure_installed)
    end, 500)
  end

  if config.cross_file then
    api.nvim_create_user_command('TSLocalsIndexRebuild', function()
      local index = require('nvim-treesitter-locals.index')
      local root = index.root(api.nvim_get_current_buf())
      if not root then
        return vim.notify('nvim-treesitter-locals: no project for this buffer', vim.log.levels.WARN)
      end
      index.rebuild(root, function(idx)
        vim.notify(
          ('nvim-treesitter-locals: indexed %d files in %s'):format(vim.tbl_count(idx.files), root)
        )
      end)
    end, { desc = 'Rebuild cross-file symbol index' })

    api.nvim_create_user_command('TSLocalsIndexClear', function()
      require('nvim-treesitter-locals.index').clear()
      vim.notify('nvim-treesitter-locals: index cache cleared')
    end, { desc = 'Clear cross-file symbol index cache' })
  end
end

return M
