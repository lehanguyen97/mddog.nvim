-- Run from the repository root:
--   nvim --headless -u NONE -l tests/run.lua
local script = debug.getinfo(1, 'S').source:sub(2)
local root = vim.fn.fnamemodify(script, ':h:h')
vim.opt.rtp:prepend(root)

local protocol = require 'mddog.protocol'
local tiles = require 'mddog.tiles'
local scroll = require 'mddog.scroll'
local tempfile = require 'mddog.tempfile'

local fails, checks = 0, 0

local function ok(name, condition, extra)
  checks = checks + 1
  if not condition then
    fails = fails + 1
    print(('FAIL %s%s'):format(name, extra and (' ' .. vim.inspect(extra)) or ''))
  else
    print('ok   ' .. name)
  end
end

local function eq(name, got, want)
  ok(name, vim.deep_equal(got, want), { got = got, want = want })
end

local function contains(name, text, needle)
  ok(name, type(text) == 'string' and text:find(needle, 1, true) ~= nil, { got = text, want = needle })
end

-- protocol ------------------------------------------------------------------
eq('cap_cols clamps low', protocol.cap_cols(0), 1)
eq('cap_cols clamps high', protocol.cap_cols(999), 255)
eq('cap_cols floors', protocol.cap_cols(80.9), 80)
eq('argv uses -- separator', protocol.argv('mdd', 80, '/tmp/a b.md'), { 'mdd', '--headless', '80', '--', '/tmp/a b.md' })

local buf = protocol.line_buffer()
eq(
  'line buffer joins a JSON line split across chunks',
  buf:push({ '{"protocol":1,"tiles"', ':[{"file":"a","rows":2}]}\n' }),
  { '{"protocol":1,"tiles":[{"file":"a","rows":2}]}' }
)
eq('line buffer keeps a trailing partial', buf.rest, '')
local job = protocol.line_buffer()
eq('jobstart trailing empty item completes a line', job:push_job({ '{"x":1}', '' }), { '{"x":1}' })
eq('jobstart trailing empty item clears the partial', job.rest, '')
eq('jobstart multiple complete lines', job:push_job({ 'a', 'b', '' }), { 'a', 'b' })
eq('jobstart partial line is buffered', job:push_job({ '{"y"' }), {})
eq('jobstart partial line joins the next chunk', job:push_job({ ':2}', '' }), { '{"y":2}' })
eq('line buffer strips CR', protocol.line_buffer():push({ '{"x":1}\r\n' }), { '{"x":1}' })

ok('decode rejects noise', protocol.decode('not json') == nil)
ok('decode rejects bad JSON', protocol.decode('{oops}') == nil)
eq('decode accepts object', protocol.decode('{"protocol":1}'), { protocol = 1 })

local good = protocol.accept {
  protocol = 1,
  keep = 4,
  tiles = {
    { file = '/tmp/1.png', rows = 3 },
    { file = '/tmp/2.png', rows = 0, width = 80, height = 19 },
  },
}
eq('accept keeps valid tiles', good.kind, 'tiles')
eq('accept keeps tile count', #good.tiles, 2)
eq('accept keeps keep', good.keep, 4)

local newer = protocol.accept { protocol = 2, tiles = {} }
eq('protocol newer is a mismatch', newer.kind, 'mismatch')
contains('protocol newer explains plugin side', newer.message, 'mddog is older than mdd')

local older = protocol.accept { protocol = 0, tiles = {} }
eq('protocol older is a mismatch', older.kind, 'mismatch')
contains('protocol older points at mdd update', older.message, 'Update mdd with')

local missing = protocol.accept { tiles = {} }
eq('missing protocol is a mismatch', missing.kind, 'mismatch')

eq('accept rejects a missing tiles array', protocol.accept { protocol = 1 }.kind, 'invalid')
eq(
  'accept rejects fractional rows',
  protocol.accept { protocol = 1, tiles = { { file = 'x', rows = 1.5 } } }.kind,
  'invalid'
)

eq('stderr takes the last line', protocol.stderr_line(nil, { 'warn\n', 'fatal\n' }), 'fatal')
eq('stderr ignores empty lines', protocol.stderr_line('old', { '  \n' }), 'old')
eq('stderr accepts a single string', protocol.stderr_line(nil, 'boom'), 'boom')

-- the "last JSON line wins" rule at the state level
local last
for _, line in ipairs { '{"protocol":1,"tiles":[]}', '{"protocol":1,"tiles":[{"file":"b","rows":9}]}' } do
  local out = protocol.decode(line)
  if out then
    last = protocol.accept(out)
  end
end
eq('last JSON line wins', #last.tiles, 1)
eq('last JSON line content', last.tiles[1].file, 'b')

-- tile windowing ------------------------------------------------------------
local tl = {
  { file = 'a', rows = 10 },
  { file = 'b', rows = 20 },
  { file = 'c', rows = 5 },
}
eq('tile total rows', tiles.total_rows(tl), 35)
eq('tile starts are zero-based', tiles.starts(tl), { 0, 10, 30 })
eq('tile layout signature', tiles.layout_sig(tl), '10,20,5')
local placeholders = tiles.placeholder_lines(tl)
eq('placeholder rows follow tile rows', #placeholders, 35)
ok('placeholder rows are blank', placeholders[1] == '' and placeholders[35] == '')
eq('empty page still has one placeholder line', tiles.placeholder_lines {}, { '' })
eq('tile_at first', tiles.tile_at(tl, 0), 1)
eq('tile_at boundary', tiles.tile_at(tl, 10), 2)
eq('tile_at last', tiles.tile_at(tl, 30), 3)
eq('tile_at past end', tiles.tile_at(tl, 35), nil)

eq('visible includes intersection plus one tile of padding', tiles.visible(tl, 10, 5, 1), { [1] = true, [2] = true, [3] = true })
eq('visible without padding', tiles.visible(tl, 10, 5, 0), { [2] = true })
eq('visible near the end', tiles.visible(tl, 31, 4, 0), { [3] = true })
eq('visible on an empty tile list', tiles.visible({}, 0, 10, 1), {})

eq('scroll top pins the row at the margin', tiles.scroll_top_for(50, 0, 20, 100, 5), 45)
eq('scroll top clamps at the end', tiles.scroll_top_for(99, 0, 20, 100, 5), 80)
eq('nearest row picks a tile edge', tiles.nearest_row(tl, 34), 34)

-- block snapping and sync ---------------------------------------------------
local lines = {
  '# Title', -- 1
  '', -- 2
  'Para one', -- 3
  'continues', -- 4
  '', -- 5
  '```lua', -- 6
  'blank inside', -- 7
  '', -- 8
  'code', -- 9
  '```', -- 10
  '', -- 11
  '- item', -- 12
  '  cont', -- 13
  '', -- 14
  'Tail', -- 15
}

eq('snap heading', scroll.snap_block(lines, 1), 1)
eq('snap paragraph first line', scroll.snap_block(lines, 3), 3)
eq('snap paragraph continuation', scroll.snap_block(lines, 4), 3)
eq('snap blank line keeps previous block', scroll.snap_block(lines, 2), 1)
eq('snap inside fence ignores blank lines', scroll.snap_block(lines, 7), 6)
eq('snap at fence close', scroll.snap_block(lines, 10), 6)
eq('snap list item', scroll.snap_block(lines, 12), 12)
eq('snap list continuation', scroll.snap_block(lines, 13), 12)
eq('snap last block', scroll.snap_block(lines, 15), 15)

eq('block end paragraph', scroll.block_end(lines, 3), 4)
eq('block end fence', scroll.block_end(lines, 6), 10)
eq('block end list', scroll.block_end(lines, 12), 13)
eq('block end last', scroll.block_end(lines, 15), 15)

local tight = { '```', 'code', '```', 'after' }
eq('snap after a closing fence starts a new block', scroll.snap_block(tight, 4), 4)
eq('block end stops at the closing fence', scroll.block_end(tight, 1), 3)

eq('estimate at start', scroll.estimate_row(1, 15, 150), 0)
eq('estimate at fence', scroll.estimate_row(6, 15, 150), 50)
eq('estimate at list', scroll.estimate_row(12, 15, 150), 110)
eq('estimate at end', scroll.estimate_row(15, 15, 150), 140)
eq('estimate with no rows', scroll.estimate_row(3, 15, 0), 0)

ok('tall fence block', scroll.is_tall_block(lines, 6, 15, 150, 50))
ok('short paragraph is not tall', not scroll.is_tall_block(lines, 3, 15, 150, 50))

local inside = scroll.ensure_visible(30, 20, 20, 5, 100)
eq('inside the margin band does not scroll', inside.scroll, false)
eq('inside keeps the current top', inside.top, 20)

local outside = scroll.ensure_visible(10, 20, 20, 5, 100)
eq('outside the margin band scrolls', outside.scroll, true)
eq('outside centers a normal block', outside.top, 0)

local tall = scroll.ensure_visible(10, 20, 20, 5, 100, { tall = true })
eq('tall block start pins at the top margin', tall.top, 5)

local short_doc = scroll.ensure_visible(5, 0, 30, 5, 20)
eq('a document shorter than the viewport does not scroll', short_doc.scroll, false)

eq('preview row to source line at start', scroll.source_line_for_preview(0, 100, 10), 1)
eq('preview row to source line in the middle', scroll.source_line_for_preview(50, 100, 10), 6)
eq('preview row to source line at the end', scroll.source_line_for_preview(99, 100, 10), 10)

-- temp file naming ----------------------------------------------------------
eq(
  'hidden temp sits beside the real file',
  tempfile.hidden_path('/home/me/docs/README.md', '42'),
  '/home/me/docs/.README.md.mddog-42.md'
)
eq(
  'unnamed buffer falls back to the working directory',
  tempfile.hidden_path('', '42'),
  vim.fs.joinpath(vim.fn.getcwd(), '.mddog-42.md')
)
contains('temp name is hidden', tempfile.hidden_path('/a/b.md', '42'), '/.b.md.mddog-42.md')
contains('temp tag is sanitized', tempfile.hidden_path('/a/b.md', '1/2'), '/.b.md.mddog-12.md')

-- command wiring ------------------------------------------------------------
vim.cmd 'runtime plugin/mddog.lua'
eq('user command is defined', vim.fn.exists ':Mddog', 2)
local mdd = require 'mddog'
eq('setup clamps max_cols', mdd.setup { max_cols = 999 }.config.max_cols, 255)
eq('setup clamps scroll_margin', mdd.setup { scroll_margin = 2 }.config.scroll_margin, 0.49)

-- session restore -----------------------------------------------------------
ok('preview URI is detected', tempfile.is_preview_uri('mddog://1234/note.md'))
ok('real paths are not preview URIs', not tempfile.is_preview_uri('/home/me/docs/note.md'))
ok('temp mirrors are not preview URIs', not tempfile.is_preview_uri('/home/me/docs/.note.md.mddog-42.md'))
ok('empty names are not preview URIs', not tempfile.is_preview_uri(''))
local session_acs = vim.api.nvim_get_autocmds({ group = 'mddog-session', event = 'SessionLoadPost' })
eq('setup registers one SessionLoadPost handler', #session_acs, 1)

print(('\n%d checks, %d failed'):format(checks, fails))
if fails > 0 then
  vim.cmd 'cq'
end
