-- Tile geometry: mdd tiles are page-wide strips stacked vertically.
-- Pure functions only, so tests can exercise windowing without a terminal.
local M = {}

---@param tiles mddog.Tile[]
---@return integer
function M.total_rows(tiles)
  local n = 0
  for _, tile in ipairs(tiles or {}) do
    n = n + math.max(0, math.floor(tile.rows or 0))
  end
  return n
end

---Zero-based top row of every tile.
---@param tiles mddog.Tile[]
---@return integer[]
function M.starts(tiles)
  local starts, top = {}, 0
  for i, tile in ipairs(tiles or {}) do
    starts[i] = top
    top = top + math.max(0, math.floor(tile.rows or 0))
  end
  return starts
end

---A cheap signature that changes when the placeholder layout changes.
---@param tiles mddog.Tile[]
---@return string
function M.layout_sig(tiles)
  local parts = {}
  for _, tile in ipairs(tiles or {}) do
    parts[#parts + 1] = ('%d'):format(math.floor(tile.rows or 0))
  end
  return table.concat(parts, ',')
end

---One blank placeholder line per tile row, with at least one line so the
---preview buffer is never empty.
---@param tiles mddog.Tile[]
---@return string[]
function M.placeholder_lines(tiles)
  local lines = {}
  for _, tile in ipairs(tiles or {}) do
    for _ = 1, math.max(0, math.floor(tile.rows or 0)) do
      lines[#lines + 1] = ''
    end
  end
  if #lines == 0 then
    lines = { '' }
  end
  return lines
end

---The tile containing a zero-based page row, or nil.
---@param tiles mddog.Tile[]
---@param row integer
---@return integer|nil
function M.tile_at(tiles, row)
  local top = 0
  for i, tile in ipairs(tiles or {}) do
    local rows = math.max(0, math.floor(tile.rows or 0))
    if row >= top and row < top + rows then
      return i
    end
    top = top + rows
  end
  return nil
end

---Indices of tiles near the viewport. One tile of padding on each side keeps
---the next tile from popping in only after it is already on screen.
---@param tiles mddog.Tile[]
---@param top integer zero-based first visible page row
---@param height integer visible rows
---@param pad? integer tiles of padding (default 1)
---@return table<integer, true>
function M.visible(tiles, top, height, pad)
  tiles = tiles or {}
  top = math.max(0, math.floor(top or 0))
  height = math.max(1, math.floor(height or 1))
  pad = pad == nil and 1 or math.max(0, math.floor(pad))

  local hit = {}
  if #tiles == 0 then
    return hit
  end

  local starts = M.starts(tiles)
  local first, last
  for i, tile in ipairs(tiles) do
    local rows = math.max(0, math.floor(tile.rows or 0))
    if rows > 0 and starts[i] < top + height and starts[i] + rows > top then
      first = first or i
      last = i
    end
  end

  -- An empty view (or a view past the end) still gets its nearest tile.
  if not first then
    local best, best_gap = 1, math.huge
    for i, tile in ipairs(tiles) do
      local gap = math.abs(starts[i] - top)
      if gap < best_gap then
        best, best_gap = i, gap
      end
      local rows = math.max(0, math.floor(tile.rows or 0))
      local other = math.abs(starts[i] + rows - 1 - top)
      if other < best_gap then
        best, best_gap = i, other
      end
    end
    first, last = best, best
  end

  for i = math.max(1, first - pad), math.min(#tiles, last + pad) do
    hit[i] = true
  end
  return hit
end

---Move a zero-based page row into the preview viewport without scrolling past
---the end of the page.
---@param row integer
---@param top integer
---@param height integer
---@param total_rows integer
---@param margin? integer
---@return integer
function M.scroll_top_for(row, top, height, total_rows, margin)
  height = math.max(1, math.floor(height or 1))
  total_rows = math.max(0, math.floor(total_rows or 0))
  margin = math.max(0, math.floor(margin or 0))
  top = math.max(0, math.floor(top or 0))
  local max_top = math.max(0, total_rows - height)
  return math.max(0, math.min(max_top, math.floor(row or 0) - margin))
end

---The nearest page row whose tile should be drawn, used when the viewport is
---empty or between tiles.
---@param tiles mddog.Tile[]
---@param row integer
---@return integer
function M.nearest_row(tiles, row)
  local starts = M.starts(tiles)
  if #starts == 0 then
    return 0
  end
  local best, best_gap = 0, math.huge
  for i, start in ipairs(starts) do
    local rows = math.max(0, math.floor(tiles[i].rows or 0))
    for _, candidate in ipairs({ start, start + rows - 1 }) do
      local gap = math.abs(candidate - row)
      if gap < best_gap then
        best, best_gap = candidate, gap
      end
    end
  end
  return best
end

return M
