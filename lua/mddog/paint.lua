-- Image backend adapter. The plugin speaks only Kitty graphics protocol bytes
-- through an image library: image.nvim is preferred when present, snacks.image
-- is the supported fallback. No `kitty @`, KITTY_* env checks, wmctrl, xdotool,
-- or terminal-emulator shortcuts are used here.
local M = {}

local cfg = {
  backend = 'auto', -- 'auto' | 'image.nvim' | 'snacks' | 'none'
  force = false,
}

local state = {
  backend = nil,
  reason = nil,
  module = nil,
}

---@param opts? { backend?: string, force?: boolean }
function M.setup(opts)
  cfg = vim.tbl_extend('force', cfg, opts or {})
  state = { backend = nil, reason = nil, module = nil }
end

---@return string|nil
local function image_nvim()
  local ok, mod = pcall(require, 'image')
  if ok and type(mod) == 'table' and type(mod.from_file) == 'function' then
    if type(mod.is_enabled) == 'function' then
      local _, enabled = pcall(mod.is_enabled, mod)
      if not enabled then
        pcall(mod.setup, {})
        _, enabled = pcall(mod.is_enabled, mod)
      end
      if not enabled then
        return nil
      end
    end
    return mod
  end
  return nil
end

---@return table|nil
local function snacks_image()
  local ok = pcall(require, 'snacks')
  if not ok then
    return nil
  end
  local ok2, img = pcall(require, 'snacks.image')
  if ok2 and type(img) == 'table' and img.placement and type(img.placement.new) == 'function' then
    return img
  end
  return nil
end

---Detect once. Returns supported, reason.
---@return boolean, string|nil
function M.detect()
  if state.backend then
    return state.backend ~= 'none', state.reason
  end

  local wanted = cfg.backend or 'auto'
  if wanted == 'none' then
    state.backend, state.reason = 'none', 'no image backend was requested (backend = "none")'
    return false, state.reason
  end

  if wanted == 'auto' or wanted == 'image.nvim' or wanted == 'image' then
    local mod = image_nvim()
    if mod then
      state.backend, state.module = 'image', mod
      return true
    end
    if wanted ~= 'auto' then
      state.backend = 'none'
      state.reason = 'image.nvim was requested but require("image") did not provide from_file()'
      return false, state.reason
    end
  end

  if wanted == 'auto' or wanted == 'snacks' then
    local img = snacks_image()
    if img then
      local supported = cfg.force
      if not supported then
        local ok, value = pcall(img.supports_terminal)
        supported = ok and value == true
      end
      if supported then
        pcall(img.setup)
        state.backend, state.module = 'snacks', img
        return true
      end
      state.reason = 'the terminal does not answer as Kitty-graphics capable (kitty, ghostty, or wezterm; set force = true to try anyway)'
    elseif wanted == 'snacks' then
      state.reason = 'snacks.nvim (snacks.image) was requested but is not installed'
    end
  end

  state.backend = 'none'
  state.reason = state.reason or 'no image library found: install image.nvim or snacks.nvim'
  return false, state.reason
end

---@return string
function M.backend_name()
  M.detect()
  return state.backend or 'none'
end

---@return string|nil
function M.reason()
  return state.reason
end

---@return boolean, string|nil
function M.supported()
  return M.detect()
end

---Place one tile at a zero-based buffer row.
---@param buf integer preview buffer
---@param win integer preview window
---@param file string PNG tile
---@param row integer zero-based start row
---@param rows integer tile height in cells
---@param cols integer tile width in cells
---@return table handle
function M.place(buf, win, file, row, rows, cols)
  local ok, reason = M.detect()
  if not ok then
    error(reason or 'no image backend', 2)
  end

  if state.backend == 'snacks' then
    local mod = state.module
    local placement = mod.placement.new(buf, file, {
      pos = { row + 1, 0 },
      range = { row + 1, 0, row + rows, 0 },
      width = cols,
      height = rows,
      inline = true,
      conceal = true,
      auto_resize = false,
    })
    -- mdd lays tiles out on 8x16 px cells, but snacks.image fits an image to
    -- the terminal's real pixel cell size, which would shrink a tile. Force the
    -- placement back to the grid mdd used: cols x rows cells.
    local state_fn = placement and placement.state
    if type(state_fn) == 'function' then
      placement.state = function(self)
        local value = state_fn(self)
        if value and value.loc then
          value.loc.width = cols
          value.loc.height = rows
        end
        return value
      end
    end
    if not placement then
      error('snacks.image returned no placement', 2)
    end
    return { kind = 'snacks', handle = placement }
  end

  if state.backend == 'image' then
    -- image.nvim's API is best-effort here: it is not installed in the
    -- environment this plugin was built against, so snacks.image is the
    -- tested path. `y` is a zero-based row for the geometry options.
    local image = state.module
    local handle = image.from_file(file, {
      window = win,
      buffer = buf,
      x = 0,
      y = row,
      width = cols,
      height = rows,
      inline = true,
      with_virtual_padding = false,
      overlap = rows,
    })
    if handle and type(handle.render) == 'function' then
      handle:render()
    end
    if not handle then
      error('image.nvim returned no image handle', 2)
    end
    return { kind = 'image', handle = handle }
  end

  error('no image backend', 2)
end

---Re-render a placement after a scroll (needed by fallback renderers).
---@param handle table
function M.refresh(handle)
  if not handle then
    return
  end
  if handle.kind == 'snacks' and handle.handle and type(handle.handle.update) == 'function' then
    pcall(handle.handle.update, handle.handle)
  elseif handle.kind == 'image' and handle.handle and type(handle.handle.render) == 'function' then
    pcall(handle.handle.render, handle.handle)
  end
end

---@param handle table|nil
function M.remove(handle)
  if not handle then
    return
  end
  if handle.kind == 'snacks' and handle.handle then
    if type(handle.handle.close) == 'function' then
      pcall(handle.handle.close, handle.handle)
    end
  elseif handle.kind == 'image' and handle.handle then
    if type(handle.handle.clear) == 'function' then
      pcall(handle.handle.clear, handle.handle)
    end
  end
end

---@param handles table<integer, table>
function M.clear(handles)
  for index, handle in pairs(handles or {}) do
    M.remove(handle)
    handles[index] = nil
  end
end

return M
