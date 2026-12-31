local navigation = require('nvim-treesitter-locals.navigation')

-- List every occurrence of the symbol under the cursor, definitions included, across the project when
-- `cross_file` is enabled. Both take `bufnr?`.
return {
  find_references = navigation.goto_references, -- a language server when one is attached, treesitter otherwise
  find_references_ts = navigation.goto_references_ts,
}
