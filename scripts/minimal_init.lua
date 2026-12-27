vim.opt.runtimepath:append(os.getenv('PLENARY'))
vim.opt.runtimepath:append('.')
-- parsers + queries (installed by nvim-treesitter / tree-sitter-manager) live in the site dir
vim.opt.runtimepath:append(vim.fn.stdpath('data') .. '/site')
vim.opt.swapfile = false
-- keep the index cache of test projects out of the real cache directory
vim.env.XDG_CACHE_HOME = vim.fn.tempname()
