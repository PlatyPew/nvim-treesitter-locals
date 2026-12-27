local ts = require('nvim-treesitter-locals.lang.typescript')

local pack = vim.tbl_extend('force', ts, { query = ts.query .. ts.jsx })
pack._query = nil -- never share the parsed typescript query

return pack
