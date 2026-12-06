-- Approximate source/preview scroll mapping. There are no anchors in the mdd
-- headless protocol, so this intentionally works on proportions and blank-line
-- (plus fenced-code aware) block boundaries.
local M = {}

local function clamp(n, lo, hi)
  if n < lo then
    return lo
  elseif n > hi then
    return hi
  end
  return n
end

local function blank(line)
  return line == nil or line:match('^%s*$') ~= nil
end

---@class mddog.Fence
---@field ch string
---@field len integer
---@field closing boolean

---A fence line: at least three backticks or tildes after up to three spaces.
---@param line string
---@return mddog.Fence|nil
local function fence(line)
  local only = line:match('^%s*([`~]+)%s*$')
  if only and #only >= 3 then
    return { ch = only:sub(1, 1), len = #only, closing = true }
  end
  local open = line:match('^%s*([`~]+)')
  if open and #open >= 3 then
    return { ch = open:sub(1, 1), len = #open, closing = false }
  end
  return nil
end

---The top-level block containing a 1-based line: the first non-blank line after
---the previous blank line, except that blank lines inside a fenced code block
---do not split it. For a line inside a fence, the fence's opening line wins.
---@param lines string[]
---@param line integer
---@return integer
function M.snap_block(lines, line)
  if #lines == 0 then
    return 1
  end
  line = clamp(math.floor(line or 1), 1, #lines)

  local start, pending, open = nil, true, nil
  for i = 1, line do
    local text = lines[i] or ''
    local f = fence(text)
    if open then
      if f and f.ch == open.ch and f.len >= open.len and f.closing then
        open = nil
        pending = true
      end
    elseif f then
      if pending or not start then
        start = i
      end
      pending = false
      open = f
    elseif blank(text) then
      pending = true
    else
      if pending or not start then
        start = i
      end
      pending = false
    end
  end

  return start or line
end

---Last line of the top-level block that starts at `start`.
---@param lines string[]
---@param start integer
---@return integer
function M.block_end(lines, start)
  if #lines == 0 then
    return 1
  end
  start = clamp(math.floor(start or 1), 1, #lines)
  local open, seen = nil, false
  for i = start, #lines do
    local text = lines[i] or ''
    local f = fence(text)
    if open then
      seen = true
      if f and f.ch == open.ch and f.len >= open.len and f.closing then
        return i
      end
    elseif f then
      seen = true
      open = f
    elseif blank(text) and seen then
      return i - 1
    else
      seen = true
    end
  end
  return #lines
end

---Map a 1-based source line to a zero-based page row by proportion.
---@param block_start integer
---@param total_lines integer
---@param total_rows integer
---@return integer
function M.estimate_row(block_start, total_lines, total_rows)
  total_lines = math.max(0, math.floor(total_lines or 0))
  total_rows = math.max(0, math.floor(total_rows or 0))
  if total_lines == 0 or total_rows == 0 then
    return 0
  end
  block_start = clamp(math.floor(block_start or 1), 1, total_lines)
  local row = math.floor(((block_start - 1) / total_lines) * total_rows + 0.5)
  return clamp(row, 0, total_rows - 1)
end

---Whether a block is at least one viewport tall: its start should be pinned
---near the top of the preview instead of centered.
---@param lines string[]
---@param start integer
---@param total_lines integer
---@param total_rows integer
---@param viewport integer
---@return boolean
function M.is_tall_block(lines, start, total_lines, total_rows, viewport)
  if total_lines <= 0 or total_rows <= 0 then
    return false
  end
  local last = M.block_end(lines, start)
  local span = math.max(1, last - start + 1)
  local rows = (span / total_lines) * total_rows
  return rows >= math.max(1, viewport or 1)
end

---Decide whether the preview should scroll for a source estimate.
---Only scroll when the estimate is outside the viewport margins. A tall block
---pins its start at the top margin instead of centering.
---@param estimate integer zero-based page row
---@param top integer zero-based current top row
---@param height integer viewport height
---@param margin integer rows of slack at each edge
---@param total_rows integer
---@param opts? { tall?: boolean, force?: boolean }
---@return { scroll: boolean, top: integer, inside: boolean }
function M.ensure_visible(estimate, top, height, margin, total_rows, opts)
  opts = opts or {}
  height = math.max(1, math.floor(height or 1))
  total_rows = math.max(0, math.floor(total_rows or 0))
  estimate = clamp(math.floor(estimate or 0), 0, math.max(0, total_rows - 1))
  top = clamp(math.floor(top or 0), 0, math.max(0, total_rows - height))

  if total_rows <= height then
    return { scroll = top ~= 0, top = 0, inside = true }
  end

  margin = clamp(math.floor(margin or 0), 0, math.floor((height - 1) / 2))
  local lo, hi = top + margin, top + height - 1 - margin
  local inside = estimate >= lo and estimate <= hi
  if inside and not opts.force then
    return { scroll = false, top = top, inside = true }
  end

  -- Both normal and tall blocks are brought in only when outside the margin
  -- band. A tall block pins its start at the top margin so the reader does not
  -- land in the middle of it; a normal block is centered.
  local target
  if opts.tall then
    target = estimate - margin
  else
    target = estimate - math.floor(height / 2)
  end
  target = clamp(target, 0, math.max(0, total_rows - height))
  return { scroll = target ~= top, top = target, inside = inside }
end

---A preview row (zero-based) to a source line (1-based) by proportion.
---@param row integer
---@param total_rows integer
---@param total_lines integer
---@return integer
function M.source_line_for_preview(row, total_rows, total_lines)
  total_rows = math.max(0, math.floor(total_rows or 0))
  total_lines = math.max(0, math.floor(total_lines or 0))
  if total_rows <= 1 or total_lines <= 1 then
    return 1
  end
  row = clamp(math.floor(row or 0), 0, total_rows - 1)
  local line = math.floor((row / (total_rows - 1)) * (total_lines - 1) + 0.5) + 1
  return clamp(line, 1, total_lines)
end

return M
