-- mddog.nvim: live mdd Markdown preview inside one Neovim tab.
--
-- One mdd --headless child per preview, one scratch preview buffer, and one
-- buffer-local key that moves the focus between the Markdown window and the
-- preview window. Images are painted through image.nvim or snacks.image, i.e.
-- Kitty graphics protocol bytes only.
local api = vim.api
local uv = vim.uv or vim.loop

local protocol = require 'mddog.protocol'
local tilesmod = require 'mddog.tiles'
local scroll = require 'mddog.scroll'
local tempfile = require 'mddog.tempfile'
local paint = require 'mddog.paint'

local M = {}

---@class mddog.Config
---@field mdd string mdd executable
---@field debounce integer milliseconds after the last edit before writing the temp mirror
---@field width_ratio number preview split fraction of the tab width
---@field min_width integer minimum preview window width
---@field max_cols integer hard cap for mdd's column count (never above 255)
---@field sync boolean follow the Markdown cursor
---@field scroll_margin number fraction of the preview height kept as a no-scroll band
---@field manual_scroll_grace integer milliseconds to leave a manually scrolled preview alone
---@field backend 'auto'|'image.nvim'|'snacks'|'none'
---@field force boolean try an image backend even if terminal detection fails
---@field keymap string|false buffer-local key that toggles focus (false disables)
---@field restore_session boolean replace a session-restored dead preview with a live one
---@field notify_status boolean notify when mdd writes a status error while tiles are shown
M.config = {
  mdd = 'mdd',
  debounce = 200,
  width_ratio = 0.5,
  min_width = 20,
  max_cols = 255,
  sync = true,
  scroll_margin = 1 / 3,
  manual_scroll_grace = 1200,
  backend = 'auto',
  force = false,
  keymap = '<C-p>',
  restore_session = true,
  notify_status = true,
}

local S -- one live preview session, or nil

local function notify(msg, level)
  vim.notify('mddog: ' .. msg, level or vim.log.levels.INFO)
end

local function valid_buf(buf)
  return type(buf) == 'number' and api.nvim_buf_is_valid(buf)
end

local function valid_win(win)
  return type(win) == 'number' and api.nvim_win_is_valid(win)
end

local function clamp(n, lo, hi)
  if n < lo then
    return lo
  elseif n > hi then
    return hi
  end
  return n
end

local function stop_timer(timer)
  if timer then
    timer:stop()
    if not timer:is_closing() then
      timer:close()
    end
  end
end

local function buf_name(buf)
  local name = api.nvim_buf_get_name(buf)
  return name ~= '' and vim.fs.basename(name) or '[No Name]'
end

local function path_name(path)
  if type(path) ~= 'string' or path == '' then
    return '[No Name]'
  end
  return vim.fs.basename(path)
end

---@param buf integer
---@return boolean
local function is_markdown_buffer(buf)
  if not valid_buf(buf) then
    return false
  end
  local ft = api.nvim_get_option_value('filetype', { buf = buf })
  if ft == 'markdown' or ft == 'md' or ft == 'rmd' or ft == 'pandoc' then
    return true
  end
  local name = api.nvim_buf_get_name(buf):lower()
  return name:match('%.md$') ~= nil
    or name:match('%.markdown$') ~= nil
    or name:match('%.mdown$') ~= nil
    or name:match('%.mkd$') ~= nil
end

local function get_cols()
  if not (S and valid_win(S.win_prev)) then
    return nil
  end
  local width = api.nvim_win_get_width(S.win_prev)
  if width < 1 then
    return nil
  end
  return protocol.cap_cols(math.min(width, M.config.max_cols))
end

local function preview_top()
  if not (S and valid_win(S.win_prev)) then
    return 0
  end
  local w0 = api.nvim_win_call(S.win_prev, function()
    return vim.fn.line('w0')
  end)
  return math.max(0, w0 - 1)
end

local function set_preview_top(top)
  if not (S and valid_win(S.win_prev) and S.total_rows and S.total_rows > 0) then
    return
  end
  local height = api.nvim_win_get_height(S.win_prev)
  top = clamp(math.floor(top or 0), 0, math.max(0, S.total_rows - height))
  S.programmatic_until = uv.now() + 200
  S.last_preview_top = top
  api.nvim_win_call(S.win_prev, function()
    local last = api.nvim_buf_line_count(S.buf_prev)
    api.nvim_win_set_cursor(S.win_prev, { math.max(1, math.min(top + 1, last)), 0 })
    vim.cmd 'normal! zt'
  end)
end

local function set_lines(buf, lines)
  if not valid_buf(buf) then
    return false
  end
  local current = api.nvim_buf_get_lines(buf, 0, -1, false)
  if vim.deep_equal(current, lines) then
    return false
  end
  local was = api.nvim_get_option_value('modifiable', { buf = buf })
  api.nvim_set_option_value('modifiable', true, { buf = buf })
  local ok = pcall(api.nvim_buf_set_lines, buf, 0, -1, false, lines)
  api.nvim_set_option_value('modifiable', was, { buf = buf })
  if not ok then
    return false
  end
  return true
end

local function clear_placements()
  if not S then
    return
  end
  paint.clear(S.placements or {})
  S.placements = {}
end

local function show_message(message)
  if not (S and valid_buf(S.buf_prev)) then
    return
  end
  clear_placements()
  S.layout_sig = ''
  S.total_rows = 0
  set_lines(S.buf_prev, vim.split(message, '\n', { plain = true }))
end

local function schedule_render()
  if not S or S.closing or S.render_pending then
    return
  end
  S.render_pending = true
  vim.schedule(function()
    if not S then
      return
    end
    S.render_pending = false
    if not S.closing then
      local ok, err = pcall(M._render)
      if not ok then
        notify('render failed: ' .. tostring(err), vim.log.levels.ERROR)
      end
    end
  end)
end

local function schedule_paint()
  if not S or S.closing or S.paint_pending then
    return
  end
  S.paint_pending = true
  vim.schedule(function()
    if not S then
      return
    end
    S.paint_pending = false
    pcall(M._paint_visible)
  end)
end

---Whether the preview buffer is currently on screen. In fullscreen mode the
---one window alternates between the Markdown and preview buffers, so callers
---that scroll or paint the preview must check this first.
---@return boolean
local function preview_visible()
  return S ~= nil
    and valid_win(S.win_prev)
    and valid_buf(S.buf_prev)
    and api.nvim_win_get_buf(S.win_prev) == S.buf_prev
end

local function paint_visible()
  if not (S and valid_buf(S.buf_prev) and valid_win(S.win_prev)) then
    return
  end
  if not preview_visible() then
    return
  end
  if S.paint_failed or S.protocol_bad or #(S.tiles or {}) == 0 or not (S.total_rows and S.total_rows > 0) then
    clear_placements()
    return
  end
  if not paint.supported() then
    return
  end

  local top = preview_top()
  local height = api.nvim_win_get_height(S.win_prev)
  local visible = tilesmod.visible(S.tiles, top, height, 1)
  local starts = tilesmod.starts(S.tiles)

  for index, handle in pairs(S.placements) do
    if not visible[index] then
      paint.remove(handle)
      S.placements[index] = nil
    end
  end

  for index in pairs(visible) do
    local tile = S.tiles[index]
    if tile and not S.placements[index] then
      local rows = math.max(0, math.floor(tile.rows or 0))
      if rows > 0 then
        local ok, handle = pcall(
          paint.place,
          S.buf_prev,
          S.win_prev,
          tile.file,
          starts[index] or 0,
          rows,
          S.job_cols or get_cols() or 1
        )
        if ok and handle then
          S.placements[index] = handle
        else
          S.paint_failed = true
          notify('could not place tile: ' .. tostring(handle), vim.log.levels.ERROR)
        end
      end
    end
  end

  -- Fallback renderers (terminals without Unicode placeholders) need a refresh
  -- after native scrolling; placeholder renderers no-op through their own state
  -- comparison.
  for index, handle in pairs(S.placements) do
    if visible[index] then
      paint.refresh(handle)
    end
  end
end

local function ensure_layout(tiles)
  if not (S and valid_buf(S.buf_prev)) then
    return
  end
  local signature = tilesmod.layout_sig(tiles) .. '@' .. tostring(S.job_cols or 0)
  local rows = tilesmod.total_rows(tiles)

  local files = {}
  for i, tile in ipairs(tiles) do
    local stat = uv.fs_stat(tile.file)
    local mtime = stat and stat.mtime and (tostring(stat.mtime.sec) .. '.' .. tostring(stat.mtime.nsec)) or ''
    files[i] = tile.file .. ':' .. mtime
  end
  local content_sig = table.concat(files, '|')

  local layout_changed = signature ~= S.layout_sig or rows ~= S.total_rows
  local content_changed = content_sig ~= S.tile_sig
  if not layout_changed and not content_changed then
    return
  end

  local old_total = S.total_rows or 0
  local old_top = preview_top()
  local ratio = S.restore_ratio
  if not ratio and old_total > 1 then
    ratio = old_top / (old_total - 1)
  end

  clear_placements()
  if layout_changed then
    local lines = tilesmod.placeholder_lines(tiles)

    local was = api.nvim_get_option_value('modifiable', { buf = S.buf_prev })
    api.nvim_set_option_value('modifiable', true, { buf = S.buf_prev })
    pcall(api.nvim_buf_set_lines, S.buf_prev, 0, -1, false, lines)
    api.nvim_set_option_value('modifiable', was, { buf = S.buf_prev })

    S.layout_sig = signature
    S.total_rows = rows
    S.last_preview_top = nil
    S.restore_ratio = nil
  end
  S.tile_sig = content_sig

  if ratio then
    set_preview_top(math.floor(ratio * math.max(0, rows - 1) + 0.5))
  end
end

---@private
function M._render()
  if not (S and valid_buf(S.buf_prev)) then
    return
  end
  if S.protocol_bad then
    show_message(S.err_protocol or 'mdd protocol mismatch')
    return
  end
  if #(S.tiles or {}) == 0 then
    local message = S.err_status
    if not message then
      message = 'Rendering ' .. path_name(S.job_path) .. '…'
    end
    show_message(message)
    return
  end

  ensure_layout(S.tiles)
  paint_visible()
  if S.err_status and M.config.notify_status and S.notified_status ~= S.err_status then
    S.notified_status = S.err_status
    notify(S.err_status, vim.log.levels.WARN)
  end
end

---@private
function M._paint_visible()
  paint_visible()
end

local function stop_job(wait_ms)
  if not S then
    return
  end
  S.job_gen = (S.job_gen or 0) + 1
  local job = S.job
  S.job = nil
  if job and job > 0 then
    pcall(vim.fn.jobstop, job)
    if wait_ms then
      pcall(vim.fn.jobwait, { job }, wait_ms)
    end
  end
  return job
end

local function handle_stdout(gen, data)
  if not (S and gen == S.job_gen) then
    return
  end
  local lines = S.linebuf:push_job(data)
  local changed = false
  for _, line in ipairs(lines) do
    local out = protocol.decode(line)
    if out then
      local accepted = protocol.accept(out)
      if accepted.kind == 'mismatch' then
        S.protocol_bad = true
        S.err_protocol = accepted.message
        S.tiles = {}
        changed = true
        break
      elseif accepted.kind == 'tiles' then
        S.tiles = accepted.tiles
        S.keep = accepted.keep
        S.err_protocol = nil
        S.err_status = nil
        S.notified_status = nil
        S.paint_failed = false
        changed = true
      else
        S.err_status = accepted.message
        changed = true
      end
    end
  end
  if changed then
    schedule_render()
    if S.protocol_bad then
      stop_job()
    end
  end
end

local function handle_stderr(gen, data)
  if not (S and gen == S.job_gen) then
    return
  end
  local lines = S.errbuf:push_job(data)
  local changed = false
  for _, line in ipairs(lines) do
    local text = vim.trim(line)
    if text ~= '' then
      S.err_status = text
      changed = true
    end
  end
  if changed then
    schedule_render()
  end
end

local function start_job(path, cols)
  if not S then
    return
  end
  stop_job(300)
  S.job_path = path
  S.job_cols = cols
  S.protocol_bad = false
  S.err_protocol = nil
  S.tiles = {}
  S.total_rows = 0
  S.keep = 0
  S.layout_sig = ''
  S.linebuf = protocol.line_buffer()
  S.errbuf = protocol.line_buffer()
  S.job_gen = (S.job_gen or 0) + 1
  local gen = S.job_gen

  if vim.fn.executable(M.config.mdd) ~= 1 then
    S.err_status = ('mdd executable not found: %s'):format(M.config.mdd)
    schedule_render()
    return
  end

  show_message('Rendering ' .. path_name(path) .. '…')

  local job = vim.fn.jobstart(protocol.argv(M.config.mdd, cols, path), {
    stdout_buffered = false,
    stderr_buffered = false,
    on_stdout = function(_, data)
      handle_stdout(gen, data)
    end,
    on_stderr = function(_, data)
      handle_stderr(gen, data)
    end,
    on_exit = function(_, code)
      if not (S and gen == S.job_gen) then
        return
      end
      S.job = nil
      if S.closing or S.protocol_bad then
        return
      end
      if S.errbuf and S.errbuf.rest ~= '' then
        local last = vim.trim(S.errbuf.rest)
        if last ~= '' then
          S.err_status = last
        end
      end
      S.err_status = S.err_status or ('mdd exited (code %d)'):format(code or 0)
      schedule_render()
    end,
  })

  if job <= 0 then
    S.err_status = ('could not start `%s --headless` (jobstart %d)'):format(M.config.mdd, job)
    S.job = nil
    schedule_render()
  else
    S.job = job
  end
end

local function write_temp(lines, path)
  local tmp = path .. '.tmp'
  local ok = pcall(vim.fn.writefile, lines, tmp)
  if not ok then
    return false, 'could not write ' .. tmp
  end
  local renamed = uv.fs_rename(tmp, path)
  if not renamed then
    pcall(uv.fs_unlink, tmp)
    return false, 'could not replace ' .. path
  end
  return true
end

---Write the buffer to a hidden dotfile beside the real file when dirty, or
---point mdd straight at the real file when the buffer is clean and named.
local function update_source(force)
  if not (S and not S.closing) then
    return
  end
  if S.write_timer then
    stop_timer(S.write_timer)
    S.write_timer = nil
  end
  if not valid_buf(S.buf) then
    return
  end

  local lines = api.nvim_buf_get_lines(S.buf, 0, -1, false)
  local name = api.nvim_buf_get_name(S.buf)
  local modified = api.nvim_get_option_value('modified', { buf = S.buf })
  local path

  S.writing = true
  if name ~= '' and not modified then
    local real = vim.fs.normalize(vim.fn.fnamemodify(name, ':p'))
    if vim.fn.filereadable(real) == 1 then
      path = real
    end
  end

  if not path then
    local tmp = tempfile.hidden_path(name, S.tag)
    if S.temp_path and S.temp_path ~= tmp then
      pcall(uv.fs_unlink, S.temp_path)
      pcall(uv.fs_unlink, S.temp_path .. '.tmp')
    end
    S.temp_path = tmp
    local ok, err = write_temp(lines, tmp)
    if not ok then
      S.writing = false
      S.err_status = err
      schedule_render()
      return
    end
    path = tmp
  elseif S.temp_path then
    pcall(uv.fs_unlink, S.temp_path)
    pcall(uv.fs_unlink, S.temp_path .. '.tmp')
    S.temp_path = nil
  end
  S.writing = false

  local cols = get_cols()
  if cols and (force or path ~= S.job_path or not S.job) then
    start_job(path, cols)
  end
end

local function schedule_update()
  if not (S and not S.closing) then
    return
  end
  if S.write_timer then
    stop_timer(S.write_timer)
  end
  S.write_timer = uv.new_timer()
  S.write_timer:start(
    math.max(0, math.floor(M.config.debounce)),
    0,
    vim.schedule_wrap(function()
      if not S then
        return
      end
      S.write_timer = nil
      update_source(false)
    end)
  )
end

local function schedule_resize()
  if not (S and not S.closing) then
    return
  end
  if S.resize_timer then
    stop_timer(S.resize_timer)
  end
  S.resize_timer = uv.new_timer()
  S.resize_timer:start(
    200,
    0,
    vim.schedule_wrap(function()
      if not S then
        return
      end
      S.resize_timer = nil
      local cols = get_cols()
      if cols and cols ~= S.job_cols then
        S.restore_ratio = S.total_rows > 0 and (preview_top() / S.total_rows) or nil
        update_source(true)
      end
    end)
  )
end

local function on_scrolled()
  if not (S and valid_win(S.win_prev)) then
    return
  end
  if not preview_visible() then
    return
  end
  local top = preview_top()
  local now = uv.now()
  if now >= (S.programmatic_until or 0)
    and S.last_preview_top ~= nil
    and top ~= S.last_preview_top
  then
    S.manual_scroll_at = now
  end
  S.last_preview_top = top
  schedule_paint()
end

local function sync_from_md()
  if not (S and not S.closing) then
    return
  end
  if not M.config.sync or not (valid_win(S.win_md) and valid_win(S.win_prev)) then
    return
  end
  if api.nvim_get_current_win() ~= S.win_md then
    return
  end
  if S.writing or (S.write_timer and S.write_timer:is_active()) then
    return
  end
  if not (S.total_rows and S.total_rows > 0) or #(S.tiles or {}) == 0 then
    return
  end
  -- Only steer a visible preview, and only from the Markdown buffer itself:
  -- in fullscreen Md-view (or if the Md window shows another buffer) there
  -- is nothing to follow and the cursor read would belong to the wrong buffer.
  if not preview_visible() then
    return
  end
  if not valid_buf(S.buf) or api.nvim_win_get_buf(S.win_md) ~= S.buf then
    return
  end
  local now = uv.now()
  if now < (S.suppress_until or 0) then
    return
  end

  -- WinScrolled is the primary manual-scroll signal, but it can be missed for
  -- a non-current window. Comparing the actual top catches that case so a
  -- manual preview scroll is never fought.
  local actual_top = preview_top()
  if S.last_preview_top ~= nil
    and actual_top ~= S.last_preview_top
    and now >= (S.programmatic_until or 0)
  then
    S.manual_scroll_at = now
    S.last_preview_top = actual_top
    return
  end
  S.last_preview_top = actual_top

  if now - (S.manual_scroll_at or -math.huge) < M.config.manual_scroll_grace then
    return
  end

  local lines = api.nvim_buf_get_lines(S.buf, 0, -1, false)
  if #lines == 0 then
    return
  end
  local cursor = api.nvim_win_get_cursor(S.win_md)[1]
  local start = scroll.snap_block(lines, cursor)
  local estimate = scroll.estimate_row(start, #lines, S.total_rows)
  local height = api.nvim_win_get_height(S.win_prev)
  local margin = math.max(1, math.floor(height * M.config.scroll_margin))
  local tall = scroll.is_tall_block(lines, start, #lines, S.total_rows, height)
  local decision = scroll.ensure_visible(estimate, preview_top(), height, margin, S.total_rows, { tall = tall })
  if decision.scroll then
    set_preview_top(decision.top)
  end
end

---@param row integer|nil 1-based preview row, normally from the mouse
function M.preview_goto(row)
  if not (S and valid_win(S.win_prev) and valid_win(S.win_md)) then
    return
  end
  if not (S.total_rows and S.total_rows > 0) then
    return
  end
  if not row or row < 1 then
    row = api.nvim_win_get_cursor(S.win_prev)[1]
  end
  local lines = api.nvim_buf_get_lines(S.buf, 0, -1, false)
  local line = scroll.source_line_for_preview(row - 1, S.total_rows, #lines)
  S.suppress_until = uv.now() + 500
  if S.fullscreen then
    M.show_md()
  end
  if valid_win(S.win_md) then
    api.nvim_set_current_win(S.win_md)
    pcall(api.nvim_win_set_cursor, S.win_md, { line, 0 })
  end
end

---Switch focus between the Markdown window and the preview window. In
---fullscreen mode the single window swaps buffers instead.
function M.toggle_focus()
  if not S then
    return
  end
  if S.fullscreen then
    M.toggle_view()
    return
  end
  local current = api.nvim_get_current_win()
  if current == S.win_prev then
    if valid_win(S.win_md) then
      api.nvim_set_current_win(S.win_md)
    end
  elseif valid_win(S.win_prev) then
    api.nvim_set_current_win(S.win_prev)
  end
end

---@return boolean
function M.is_open()
  return S ~= nil
    and not S.closing
    and valid_buf(S.buf)
    and valid_buf(S.buf_prev)
    and valid_win(S.win_md)
    and valid_win(S.win_prev)
end

local function attach_autocmds()
  local group = api.nvim_create_augroup('mddog', { clear = true })

  api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP', 'InsertLeave' }, {
    group = group,
    buffer = S.buf,
    callback = schedule_update,
  })

  api.nvim_create_autocmd('BufWritePost', {
    group = group,
    buffer = S.buf,
    callback = schedule_update,
  })

  api.nvim_create_autocmd('BufFilePost', {
    group = group,
    buffer = S.buf,
    callback = schedule_update,
  })

  api.nvim_create_autocmd('CursorMoved', {
    group = group,
    buffer = S.buf,
    callback = function()
      if S and not S.sync_pending and api.nvim_get_current_win() == S.win_md then
        S.sync_pending = true
        vim.schedule(function()
          if S then
            S.sync_pending = false
            sync_from_md()
          end
        end)
      end
    end,
  })

  api.nvim_create_autocmd({ 'BufDelete', 'BufWipeout' }, {
    group = group,
    callback = function(args)
      if S and (args.buf == S.buf or args.buf == S.buf_prev) then
        -- When our own preview buffer is being wiped/unloaded, its fate is
        -- already owned by that emission (or by bufhidden=wipe): deleting it
        -- again here recurses into its own wipeout and raises E937.
        local self_wipe = args.buf == S.buf_prev and (args.event == 'BufWipeout' or args.event == 'BufDelete')
        M.close({ silent = true, self_wipe = self_wipe })
      end
    end,
  })

  api.nvim_create_autocmd('WinClosed', {
    group = group,
    callback = function(args)
      local closed = tonumber(args.match)
      if S and (closed == S.win_prev or closed == S.win_md) then
        vim.schedule(function()
          if S and (not valid_win(S.win_prev) or not valid_win(S.win_md)) then
            M.close { silent = true }
          end
        end)
      end
    end,
  })

  api.nvim_create_autocmd({ 'WinResized', 'VimResized' }, {
    group = group,
    callback = function()
      schedule_resize()
      schedule_paint()
    end,
  })

  api.nvim_create_autocmd('WinScrolled', {
    group = group,
    callback = on_scrolled,
  })

  api.nvim_create_autocmd('VimLeavePre', {
    group = group,
    callback = function()
      M.close { silent = true, exit = true }
    end,
  })
end

local function attach_keymaps()
  local key = M.config.keymap
  if key and key ~= false then
    vim.keymap.set('n', key, function()
      M.toggle_focus()
    end, { buffer = S.buf, silent = true, desc = 'mddog: toggle preview window' })
    vim.keymap.set('n', key, function()
      M.toggle_focus()
    end, { buffer = S.buf_prev, silent = true, desc = 'mddog: toggle Markdown window' })
  end

  vim.keymap.set('n', '<CR>', function()
    M.preview_goto()
  end, { buffer = S.buf_prev, silent = true, desc = 'mddog: jump to source line' })

  -- Pager-style scrolling: every j/k moves the cursor AND the viewport, so
  -- the page follows each press instead of only at the window edge.
  -- Counts work (3j scrolls three rows); at the buffer end the leftover
  -- scroll still runs, so the last tile stays reachable. (Termcodes, not
  -- literal <C-e> text: :normal! does not parse <> notation on its own.)
  local down_key = vim.api.nvim_replace_termcodes('<C-e>', true, false, true)
  local up_key = vim.api.nvim_replace_termcodes('<C-y>', true, false, true)
  vim.keymap.set('n', 'j', function()
    local n = vim.v.count1
    vim.cmd('normal! ' .. n .. 'j' .. n .. down_key)
  end, { buffer = S.buf_prev, silent = true, desc = 'mddog: scroll down' })
  vim.keymap.set('n', 'k', function()
    local n = vim.v.count1
    vim.cmd('normal! ' .. n .. 'k' .. n .. up_key)
  end, { buffer = S.buf_prev, silent = true, desc = 'mddog: scroll up' })

  vim.keymap.set('n', '<LeftMouse>', function()
    local mouse = vim.fn.getmousepos()
    M.preview_goto(mouse and mouse.line or nil)
  end, { buffer = S.buf_prev, silent = true, desc = 'mddog: jump to source line' })
end

local function create_preview_window(pbuf, fullscreen)
  local md_win = api.nvim_get_current_win()
  if fullscreen then
    -- Same window doubles as the preview window; the buffers are swapped by
    -- toggle_view instead. Options are applied to the shared window.
    local wo = {
      wrap = false,
      number = false,
      relativenumber = false,
      signcolumn = 'no',
      foldcolumn = '0',
      list = false,
      spell = false,
      cursorline = false,
      winfixwidth = false,
      scrolloff = 0,
      sidescrolloff = 0,
    }
    for name, value in pairs(wo) do
      pcall(api.nvim_set_option_value, name, value, { win = md_win })
    end
    pcall(api.nvim_win_set_buf, md_win, pbuf)
    return md_win, md_win
  end
  local total = vim.o.columns
  local target = math.floor(total * M.config.width_ratio)
  target = clamp(target, M.config.min_width, math.max(M.config.min_width, total - 20))

  local ok = pcall(vim.cmd, 'botright vertical split')
  if not ok then
    return nil, md_win, 'could not create the preview split'
  end
  local pwin = api.nvim_get_current_win()
  local attached = pcall(api.nvim_win_set_buf, pwin, pbuf)
  if not attached or api.nvim_win_get_buf(pwin) ~= pbuf then
    pcall(api.nvim_win_close, pwin, true)
    return nil, md_win, 'could not attach the preview buffer to the split'
  end
  pcall(api.nvim_win_set_width, pwin, target)

  local wo = {
    wrap = false,
    number = false,
    relativenumber = false,
    signcolumn = 'no',
    foldcolumn = '0',
    list = false,
    spell = false,
    cursorline = false,
    winfixwidth = false,
    scrolloff = 0,
    sidescrolloff = 0,
  }
  for name, value in pairs(wo) do
    pcall(api.nvim_set_option_value, name, value, { win = pwin })
  end
  return pwin, md_win
end

---Open the preview for the current Markdown buffer.
---@param opts? { fullscreen?: boolean }
---@return boolean
function M.open(opts)
  opts = opts or {}
  local buf = api.nvim_get_current_buf()
  if not is_markdown_buffer(buf) then
    notify('not a Markdown buffer', vim.log.levels.WARN)
    return false
  end
  if S and not M.is_open() then
    M.close { silent = true }
  end
  if S then
    if S.buf == buf then
      -- Already open: `:Mddog open` means "as a split".
      if S.fullscreen then
        M.set_fullscreen(false)
      end
      return true
    end
    M.close { silent = true }
  end

  paint.setup { backend = M.config.backend, force = M.config.force }
  local supported, reason = paint.supported()
  if not supported then
    notify('cannot draw: ' .. tostring(reason), vim.log.levels.ERROR)
    return false
  end

  local pbuf = api.nvim_create_buf(false, true)
  if not pbuf or pbuf == 0 then
    notify('could not create the preview buffer', vim.log.levels.ERROR)
    return false
  end
  api.nvim_set_option_value('bufhidden', 'hide', { buf = pbuf })
  api.nvim_set_option_value('swapfile', false, { buf = pbuf })
  api.nvim_set_option_value('buflisted', false, { buf = pbuf })
  api.nvim_set_option_value('buftype', 'nofile', { buf = pbuf })
  api.nvim_set_option_value('modifiable', false, { buf = pbuf })
  api.nvim_set_option_value('filetype', 'mddog', { buf = pbuf })
  -- A real (but unwritable) name: without one the buffer looks like a normal
  -- "[No Name]" buffer and foreign BufWipeout autocmds try to manage it
  -- (E937 on close). pcall: the name only needs to be unique per session.
  pcall(api.nvim_buf_set_name, pbuf, ('mddog://%s/%s'):format(vim.fn.getpid(), buf_name(buf)))

  local pwin, md_win, err = create_preview_window(pbuf, opts.fullscreen == true)
  if not pwin then
    pcall(api.nvim_buf_delete, pbuf, { force = true })
    notify(err or 'could not create the preview window', vim.log.levels.ERROR)
    return false
  end

  S = {
    buf = buf,
    win_md = md_win,
    buf_prev = pbuf,
    win_prev = pwin,
    fullscreen = opts.fullscreen == true,
    tag = ('%d-%d'):format(vim.fn.getpid(), buf),
    placements = {},
    tiles = {},
    total_rows = 0,
    keep = 0,
    job_gen = 0,
    last_preview_top = 0,
    closing = false,
  }

  attach_autocmds()
  attach_keymaps()
  if not S.fullscreen then
    api.nvim_set_current_win(md_win)
  end
  update_source(true)
  return true
end

---Show the preview buffer (fullscreen view). No-op in split mode.
function M.show_preview()
  if S and S.fullscreen and valid_win(S.win_prev) and valid_buf(S.buf_prev) then
    pcall(api.nvim_win_set_buf, S.win_prev, S.buf_prev)
    schedule_paint()
  end
end

---Show the Markdown buffer (fullscreen view). No-op in split mode.
function M.show_md()
  if S and S.fullscreen and valid_win(S.win_md) and valid_buf(S.buf) then
    pcall(api.nvim_win_set_buf, S.win_md, S.buf)
  end
end

---Swap which buffer the fullscreen window shows. In split mode this is the
---same as toggling window focus.
function M.toggle_view()
  if not S then
    return
  end
  if S.fullscreen and valid_win(S.win_prev) then
    if api.nvim_win_get_buf(S.win_prev) == S.buf_prev then
      M.show_md()
    else
      M.show_preview()
    end
  else
    M.toggle_focus()
  end
end

---Convert between split and fullscreen in place: the mdd job, tiles and temp
---mirror are kept, only the window layout changes.
---@param fullscreen boolean
function M.set_fullscreen(fullscreen)
  if not S or S.closing or not M.is_open() then
    return
  end
  if (S.fullscreen and fullscreen) or (not S.fullscreen and not fullscreen) then
    return
  end
  if fullscreen then
    if valid_win(S.win_prev) then
      pcall(api.nvim_win_close, S.win_prev, true)
    end
    S.win_prev = S.win_md
    S.fullscreen = true
    if valid_win(S.win_md) and valid_buf(S.buf_prev) then
      pcall(api.nvim_win_set_buf, S.win_md, S.buf_prev)
    end
  else
    if valid_win(S.win_md) then
      pcall(api.nvim_set_current_win, S.win_md)
      local pwin = create_preview_window(S.buf_prev, false)
      if pwin then
        S.win_prev = pwin
        S.fullscreen = false
      end
      if valid_win(S.win_md) then
        pcall(api.nvim_set_current_win, S.win_md)
      end
    end
  end
  schedule_resize()
  schedule_paint()
end

---Open the fullscreen preview, or swap the fullscreen view when open.
function M.full()
  if S and M.is_open() then
    if S.fullscreen then
      M.toggle_view()
    else
      M.set_fullscreen(true)
    end
  else
    M.open({ fullscreen = true })
  end
end

---Close the preview, kill mdd, and remove the hidden temp mirror.
---@param opts? { silent?: boolean, exit?: boolean, self_wipe?: boolean }
function M.close(opts)
  opts = opts or {}
  if not S or S.closing then
    return
  end
  local st = S
  S.closing = true

  stop_timer(st.write_timer)
  stop_timer(st.resize_timer)
  stop_job(1000)
  clear_placements()

  if st.temp_path then
    pcall(uv.fs_unlink, st.temp_path)
    pcall(uv.fs_unlink, st.temp_path .. '.tmp')
  end

  local key = M.config.keymap
  if key and key ~= false and valid_buf(st.buf) then
    pcall(api.nvim_buf_del_keymap, st.buf, 'n', key)
  end
  pcall(api.nvim_del_augroup_by_name, 'mddog')

  if not opts.exit then
    if st.fullscreen then
      -- Fullscreen owns no window: give the window its Markdown buffer back.
      if valid_win(st.win_md) and valid_buf(st.buf) then
        pcall(api.nvim_win_set_buf, st.win_md, st.buf)
      end
    elseif valid_win(st.win_prev) then
      pcall(api.nvim_win_close, st.win_prev, true)
    end
    -- Never delete the preview buffer out from under its own wipeout/unload
    -- emission: that recursion is the E937. The emission already owns the
    -- buffer's fate. (The buffer uses bufhidden=hide, so ordinary closes and
    -- fullscreen view swaps never wipe it; this path is for explicit
    -- :bdelete/:bwipeout.)
    if not opts.self_wipe and valid_buf(st.buf_prev) then
      pcall(api.nvim_buf_delete, st.buf_prev, { force = true })
    end
  end

  S = nil
  if not opts.silent and not opts.exit then
    notify('preview closed')
  end
end

---Toggle the preview open or closed.
function M.toggle()
  if M.is_open() then
    M.close()
  else
    M.open()
  end
end

---Restart mdd (for example after changing the binary or a setting).
function M.refresh()
  if M.is_open() then
    update_source(true)
  end
end

---@return table
function M.status()
  if not S then
    return { open = false }
  end
  return {
    open = M.is_open(),
    buffer = S.buf,
    preview_buffer = S.buf_prev,
    preview_window = S.win_prev,
    markdown_window = S.win_md,
    columns = S.job_cols,
    tiles = #(S.tiles or {}),
    total_rows = S.total_rows,
    backend = paint.backend_name(),
    job = S.job,
    job_path = S.job_path,
    temp = S.temp_path,
    fullscreen = S.fullscreen == true,
    error = S.err_protocol or S.err_status,
  }
end

---A session file restores the preview window as a dead `mddog://` buffer:
---the mdd job behind it is gone. If such a corpse is found (and only then),
---wipe it and open a live preview on a Markdown window. Runs on
---SessionLoadPost, so no config hooks are needed; mini.sessions, plain
---:mksession/:source and `-S` all flow through here. Idempotent: a second
---firing finds a live session (or no corpse) and does nothing.
local function restore_session()
  if not M.config.restore_session or M.is_open() then
    return
  end
  local corpses = {}
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if valid_buf(buf) and tempfile.is_preview_uri(api.nvim_buf_get_name(buf)) then
      corpses[#corpses + 1] = buf
    end
  end
  if #corpses == 0 then
    return
  end
  -- Fullscreen sessions restore as nothing but corpse windows: there is no
  -- split to rebuild, so resurrect fullscreen on a listed Markdown buffer.
  -- This must be decided BEFORE the corpse windows below are closed.
  local wins = api.nvim_list_wins()
  local all_corpse = #wins > 0
  for _, win in ipairs(wins) do
    if valid_win(win) then
      local b = api.nvim_win_get_buf(win)
      if not (valid_buf(b) and tempfile.is_preview_uri(api.nvim_buf_get_name(b))) then
        all_corpse = false
        break
      end
    end
  end
  for _, win in ipairs(api.nvim_list_wins()) do
    if valid_win(win) and tempfile.is_preview_uri(api.nvim_buf_get_name(api.nvim_win_get_buf(win))) then
      pcall(api.nvim_win_close, win, true)
    end
  end
  for _, buf in ipairs(corpses) do
    if valid_buf(buf) then
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  end
  if all_corpse then
    local md = nil
    for _, buf in ipairs(api.nvim_list_bufs()) do
      if valid_buf(buf) and api.nvim_get_option_value('buflisted', { buf = buf }) then
        local name = api.nvim_buf_get_name(buf)
        if name ~= '' and is_markdown_buffer(buf) then
          md = buf
          break
        end
      end
    end
    local win = api.nvim_get_current_win()
    if md and valid_win(win) then
      pcall(api.nvim_win_set_buf, win, md)
      M.open({ fullscreen = true })
    end
    return
  end
  local target = nil
  local current = api.nvim_get_current_buf()
  if is_markdown_buffer(current) then
    target = api.nvim_get_current_win()
  else
    for _, win in ipairs(api.nvim_list_wins()) do
      if valid_win(win) and is_markdown_buffer(api.nvim_win_get_buf(win)) then
        target = win
        break
      end
    end
  end
  if target then
    pcall(api.nvim_set_current_win, target)
    M.open()
  end
end

---@param opts? table
function M.setup(opts)
  if opts then
    M.config = vim.tbl_deep_extend('force', M.config, opts)
  end
  M.config.max_cols = clamp(math.floor(M.config.max_cols or 255), 1, 255)
  M.config.width_ratio = clamp(tonumber(M.config.width_ratio) or 0.5, 0.15, 0.85)
  M.config.min_width = math.max(5, math.floor(M.config.min_width or 20))
  M.config.debounce = math.max(0, math.floor(M.config.debounce or 200))
  M.config.scroll_margin = clamp(tonumber(M.config.scroll_margin) or 1 / 3, 0, 0.49)
  M.config.manual_scroll_grace = math.max(0, math.floor(M.config.manual_scroll_grace or 1200))
  paint.setup { backend = M.config.backend, force = M.config.force }
  local group = api.nvim_create_augroup('mddog-session', { clear = true })
  api.nvim_create_autocmd('SessionLoadPost', { group = group, callback = restore_session })
  return M
end

return M
