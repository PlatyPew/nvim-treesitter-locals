local ts = require('nvim-treesitter-locals.lang.typescript')

return vim.tbl_extend('force', ts, { query = ts.query .. ts.jsx })
