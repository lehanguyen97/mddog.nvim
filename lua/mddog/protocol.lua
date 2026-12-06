-- The mdd headless JSON protocol, kept pure so it can be tested without a UI.
-- Mirrors plugins/claude-code/hooks/headless.ts from qu8n/mddog.
local M = {}

M.PROTOCOL = 1
M.UPDATE_MDD = 'curl -fsSL https://mddog.pages.dev/install.sh | sh'
M.UPDATE_PLUGIN = 'update mddog.nvim, then restart Neovim'

---The message the Claude plugin shows when the two protocol numbers differ.
---@param protocol unknown
---@return string|nil
function M.mismatch(protocol)
  if protocol == M.PROTOCOL then
    return nil
  end
  if type(protocol) == 'number' and protocol > M.PROTOCOL then
    return ('mddog is older than mdd (protocol %d, mdd prints %d). %s.')
      :format(M.PROTOCOL, protocol, M.UPDATE_PLUGIN)
  end
  return ('mdd is older than mddog (protocol %d, mdd prints %s). Update mdd with `%s`, then reopen the preview.')
    :format(M.PROTOCOL, type(protocol) == 'number' and tostring(protocol) or 'none', M.UPDATE_MDD)
end

---A line-buffered reader for jobstart's stdout chunks.
---jobstart calls on_stdout with a list of lines; the last item can be partial.
---@return { rest: string, push: fun(self: table, data: string[]|string|nil): string[] }
function M.line_buffer()
  local buf = { rest = '' }

  ---@param data string[]|string|nil
  ---@return string[]
  function buf:push(data)
    local out = {}
    if type(data) == 'string' then
      data = { data }
    end
    for _, chunk in ipairs(data or {}) do
      local text = self.rest .. (chunk or '')
      local i = 1
      while true do
        local nl = text:find('\n', i, true)
        if not nl then
          self.rest = text:sub(i)
          break
        end
        local line = text:sub(i, nl - 1)
        out[#out + 1] = line:gsub('\r$', '')
        i = nl + 1
      end
    end
    return out
  end

  ---The on_stdout shape: every item but the last is a complete line, the last
  ---is this chunk's partial line, and a trailing newline shows up as a final
  ---empty item. The previous partial line is prepended to item one.
  ---@param data string[]|string|nil
  ---@return string[]
  function buf:push_job(data)
    if type(data) == 'string' then
      data = { data }
    end
    data = data or {}
    local out = {}
    if #data == 0 then
      return out
    end
    for i = 1, #data - 1 do
      out[#out + 1] = ((i == 1 and self.rest or '') .. (data[i] or '')):gsub('\r$', '')
    end
    local last = (#data == 1 and self.rest or '') .. (data[#data] or '')
    if #data > 1 and data[#data] == '' then
      self.rest = ''
    else
      self.rest = last
    end
    return out
  end

  return buf
end

---@param line string
---@return table|nil
function M.decode(line)
  if type(line) ~= 'string' then
    return nil
  end
  line = vim.trim(line)
  if line == '' or line:sub(1, 1) ~= '{' then
    return nil
  end
  local ok, out = pcall(vim.json.decode, line)
  if ok and type(out) == 'table' then
    return out
  end
  return nil
end

---@class mddog.Tile
---@field file string
---@field rows integer
---@field width? number
---@field height? number
---@field bytes? number
---@field small? table

---@class mddog.Accept
---@field kind 'tiles'|'mismatch'|'invalid'
---@field tiles? mddog.Tile[]
---@field keep? integer
---@field message? string

---Turn one decoded JSON object into either tiles, a protocol mismatch, or an invalid line.
---@param out table
---@return mddog.Accept
function M.accept(out)
  if type(out) ~= 'table' then
    return { kind = 'invalid', message = 'mdd printed a non-object JSON line' }
  end

  local wrong = M.mismatch(out.protocol)
  if wrong then
    return { kind = 'mismatch', message = wrong }
  end

  if type(out.tiles) ~= 'table' then
    return { kind = 'invalid', message = 'mdd JSON has no tiles array' }
  end

  local tiles = {}
  for i, tile in ipairs(out.tiles) do
    if type(tile) ~= 'table'
      or type(tile.file) ~= 'string'
      or tile.file == ''
      or type(tile.rows) ~= 'number'
      or tile.rows < 0
      or tile.rows % 1 ~= 0
    then
      return { kind = 'invalid', message = ('mdd tile %d is malformed'):format(i) }
    end
    tiles[#tiles + 1] = tile
  end

  local keep = type(out.keep) == 'number' and math.floor(out.keep) or #tiles
  if keep < 0 then
    keep = 0
  end

  return { kind = 'tiles', tiles = tiles, keep = keep }
end

---The last non-empty stderr line is mdd's status error.
---@param previous string|nil
---@param data string[]|string|nil
---@return string|nil
function M.stderr_line(previous, data)
  if type(data) == 'string' then
    data = { data }
  end
  local line = previous
  for _, chunk in ipairs(data or {}) do
    local text = vim.trim(chunk or '')
    if text ~= '' then
      line = text
    end
  end
  return line
end

---mdd accepts a column count from 1 to 255.
---@param cols number
---@return integer
function M.cap_cols(cols)
  cols = math.floor(tonumber(cols) or 1)
  if cols < 1 then
    cols = 1
  elseif cols > 255 then
    cols = 255
  end
  return cols
end

---@param bin string
---@param cols number
---@param path string
---@return string[]
function M.argv(bin, cols, path)
  return { bin, '--headless', tostring(M.cap_cols(cols)), '--', path }
end

return M
