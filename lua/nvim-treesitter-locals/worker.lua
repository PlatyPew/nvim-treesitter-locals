-- Run with `nvim -l` by index.lua, as a process of its own: reads and analyzes files for the index.
-- Takes a table on stdin and writes `{ number of the file, its entry }` for each file it could read, or what is
-- unused in one text.

local uv = vim.uv
uv.os_setpriority(0, 10) -- what the user does goes first; where that is not allowed, nothing happens
local job = require('string.buffer').decode(io.read('*a'))
vim.o.runtimepath = job.runtimepath
vim.o.packpath = job.packpath
vim.o.fileencodings = job.fileencodings
local index = require('nvim-treesitter-locals.index')

if job.parsers then
  local langs = {}
  for _, file in pairs(job.files or { job.unused }) do
    langs[file[2]] = true
  end
  require('nvim-treesitter-locals.parsers').load_stored(langs)
end

if job.unused then
  return io.write(
    vim.mpack.encode(require('nvim-treesitter-locals.unused').scan(unpack(job.unused)))
  )
end

for n, file in pairs(job.files) do
  local path, lang = unpack(file)
  local ok, analysis = pcall(index.analyze_file, path, lang)
  if ok and analysis then
    io.write(index.encode({ n, index.pack(index.entry(analysis, path)) }))
  end
  if uv.os_getppid() ~= job.parent then -- Neovim was closed
    return
  end
end
