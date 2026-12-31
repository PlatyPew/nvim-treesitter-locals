-- Default highlight groups
vim.api.nvim_set_hl(0, 'TSDefinition', { default = true, link = 'Search' })
vim.api.nvim_set_hl(0, 'TSDefinitionUsage', { default = true, link = 'CurSearch' })
vim.api.nvim_set_hl(0, 'TSUnused', { default = true, link = 'DiagnosticUnnecessary' })
