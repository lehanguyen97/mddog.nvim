-- Hidden temp-file naming. mdd confines local images to the nearest git root,
-- home, or file folder, so a buffer with unsaved edits is mirrored to a dotfile
-- in the same directory as the real file instead of /tmp.
local M = {}

---@param file string|nil absolute or relative source file
---@param tag string|number unique session tag (pid, buffer number)
---@return string
function M.hidden_path(file, tag)
  tag = tostring(tag or '0'):gsub('[^%w_-]', '')
  if file and file ~= '' then
    local dir = vim.fs.dirname(file)
    local base = vim.fs.basename(file)
    if base == '' then
      base = 'buffer'
    end
    return vim.fs.joinpath(dir, '.' .. base .. '.mddog-' .. tag .. '.md')
  end
  return vim.fs.joinpath(vim.fn.getcwd(), '.mddog-' .. tag .. '.md')
end

---@param path string
---@return boolean
function M.is_preview_temp(path)
  return type(path) == 'string' and path:match('%.mddog%-[%w_-]+%.md$') ~= nil and path:match('/%.[^/]*%.mddog%-') ~= nil
end

---A restored corpse: a session file brings the preview window back as
---`mddog://<tag>/<file>`, but the mdd job behind it is gone.
---@param name string|nil
---@return boolean
function M.is_preview_uri(name)
  return type(name) == 'string' and name:match('^mddog://') ~= nil
end

return M
