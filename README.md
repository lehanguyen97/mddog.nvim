# mddog.nvim

A live [mdd](https://github.com/qu8n/mddog) Markdown preview inside one Neovim
tab. It mirrors the architecture of mddog's Claude Code plugin: run one
`mdd --headless` child, read its JSON tile list, and paint PNG tiles through the
Kitty graphics protocol.

The preview is a scratch buffer in a vertical split. One buffer-local key moves
the focus between the Markdown window and the preview window. There is no second
Neovim tab, no external terminal window, no `kitty @` remote control, and no
`wmctrl`/`xdotool`.

## Verified environment

Built and tested on:

| Item | Found |
| --- | --- |
| `mdd` | 1.10.0 (`--headless` is present though hidden from `--help`) |
| Neovim | 0.12.6 (LuaJIT 2.1) |
| Graphics terminal | `kitty` installed; the build shell itself was `TERM=xterm-256color`, so visual painting was checked by manual checklist, not from that shell |
| Image library | `image.nvim` absent; `snacks.nvim` 2.31.0 present (`snacks.image`, Kitty placeholders) |
| ImageMagick | `magick` 7.1.2 present (snacks uses it for conversion where needed) |

Because `snacks.image` is installed, that is the tested backend. The plugin
prefers `image.nvim` when it is available. If neither library is present, the
plugin refuses to open instead of inventing its own graphics backend; see
[Limits](#limits).

## Requirements

- `mdd` 1.10 or newer in `PATH`, with `--headless` support.
- Neovim 0.10 or newer (tested on 0.12.6).
- A terminal that implements the Kitty graphics protocol: Kitty, Ghostty, or
  WezTerm. The terminal must show images through protocol bytes; the plugin does
  not use terminal remote-control commands.
- One image library:
  - `image.nvim` (preferred), or
  - `snacks.nvim` with `image` enabled.
- `mdd`'s own dependencies for rendered content (fonts, ImageMagick for certain
  images, and so on), same as running `mdd` directly.

## Install

With `vim.pack` (Neovim 0.12+):

```lua
vim.pack.add { 'https://github.com/lehanguyen97/mddog.nvim' }
require('mddog').setup {}
```

With lazy.nvim:

```lua
{
  'lehanguyen97/mddog.nvim',
  opts = {},
}
```

Or as a plain runtime path:

```lua
vim.opt.rtp:prepend '/path/to/mddog.nvim'
require('mddog').setup {}
```

The plugin does **not** edit `~/.config/nvim/init.lua` or any terminal
configuration. Add the snippet above yourself.

## Setup

```lua
require('mddog').setup {
  mdd = 'mdd',                 -- executable name or absolute path
  debounce = 200,              -- ms after the last edit before the hidden mirror is written
  width_ratio = 0.5,           -- preview split fraction of the tab
  min_width = 20,
  max_cols = 255,              -- mdd's hard limit
  sync = true,                 -- follow the Markdown cursor
  scroll_margin = 1 / 3,       -- no-scroll band at the top and bottom
  manual_scroll_grace = 1200,  -- ms to leave a manually scrolled preview alone
  backend = 'auto',            -- 'auto' | 'image.nvim' | 'snacks' | 'none'
  force = false,               -- try the backend even if terminal detection says no
  keymap = '<C-p>',            -- buffer-local focus toggle; false disables
  notify_status = true,        -- notify when mdd writes a status error while tiles are visible
}
```

`setup()` is optional. Defaults are used if it is not called.

## Commands
`:Mddog` opens or closes the preview (same as `toggle`).

| Command | Action |
| --- | --- |
| `:Mddog` / `:Mddog toggle` | Toggle the preview |
| `:Mddog open` | Open for the current Markdown buffer |
| `:Mddog close` | Close the preview, kill mdd, remove the mirror |
| `:Mddog focus` | Move focus between the Markdown and preview windows (swaps the fullscreen view) |
| `:Mddog full` | Fullscreen preview in the current window (same-window swap, job kept alive); run again to swap back |
| `:Mddog refresh` | Restart mdd for the current buffer |
| `:Mddog status` | Print open state, backend, columns, tiles, job, error |

### Suggested global key

The plugin installs **no global maps**. If you want one for opening/closing:

```lua
vim.keymap.set('n', '<leader>mp', function()
  require('mddog').toggle()
end, { desc = 'mdd preview' })
```

### Buffer-local keys while open

These maps exist only on the Markdown buffer and the scratch preview buffer, and
are removed when the preview closes:

- `<C-p>` — switch focus between the Markdown window and the preview window.
  In fullscreen it swaps which buffer the single window shows instead.
  Configure with `keymap` or disable with `keymap = false`.
- `<CR>` in the preview — move the Markdown cursor to the proportional source
  line for the preview row.
- `<LeftMouse>` in the preview — same approximate jump on click.
- `j` / `k` in the preview — pager-style scroll: each press moves the cursor
  and the viewport one row together (counts work), so the page follows every
  press instead of only at the window edge.

Other scrolling stays native (mouse wheel, `<C-e>`, `<C-y>`, etc.).

## Sessions

No config hooks needed. A saved session restores the preview window as a dead
`mddog://` buffer (the mdd job is gone with the old instance). On
`SessionLoadPost` the plugin wipes that corpse and opens a live preview on
the restored Markdown window instead — `mini.sessions`, plain `:mksession` /
`:source`, and `-S` all flow through here. Disable with
`setup { restore_session = false }`. A session saved from fullscreen comes back
fullscreen (single corpse window); a split session comes back split.

## Fullscreen

`:Mddog full` opens the preview in the current window instead of a split:
the same window alternates between Markdown and preview (your `fg`-style swap),
the mdd job keeps running, so flipping is instant. `<C-p>`, `:Mddog focus`
and `:Mddog full` all swap the view; `<CR>`/click jumps back to Markdown
and moves its cursor. `:Mddog open` converts back to a split in place;
`:Mddog` (toggle) closes from either mode — tiles and job survive
conversion, only the layout changes.

## Unsaved buffers

`mdd` confines local images to the nearest git root, home folder, or the file's
own folder. Writing a mirror to `/tmp` would therefore break relative images, so
the plugin never does that.

- **Clean buffer with a filename:** mdd reads the real file directly.
- **Modified buffer, or a named buffer that cannot be read from disk:** the
  buffer is written after `debounce` ms to a hidden dotfile **beside the real
  file**, e.g. `docs/.README.md.mddog-1234-1.md`. The same folder keeps
  relative images working.
- **Unnamed buffer:** the mirror goes to the current working directory as
  `.mddog-<pid>-<buf>.md`.
- After a save, the plugin switches mdd back to the real file and removes the
  mirror.
- The mirror is removed on close, `BufDelete`/`BufWipeout`, and `VimLeavePre`.

## How it works

1. `open()` creates a scratch buffer (`buftype=nofile`, `bufhidden=wipe`) in a
   `botright vertical split` in the current tab. The Markdown window keeps
   focus.
2. The plugin spawns exactly one child:

   ```text
   mdd --headless <COLS> -- <FILE>
   ```

   `COLS` is the preview window width, capped at 255. A debounced respawn
   happens when that width changes.
3. stdout is read line by line. The **last JSON line wins**. Each line is:

   ```json
   {"protocol":1,"keep":37,"tiles":[{"file":"/tmp/.../1-0.png","rows":13}]}
   ```

   If `protocol` is not `1`, the preview shows an update hint and draws
   nothing, mirroring `mismatch()` in the Claude plugin.
4. The last complete stderr line is kept as the status error. It is shown when
   there are no tiles, or notified once if tiles are still visible.
5. Each `tiles[i].rows` becomes that many blank placeholder rows in the preview
   buffer. Only tiles near the viewport get an image placement; the rest stay as
   blank gap rows. Scrolling is native.
6. Images are placed through `image.nvim` or `snacks.image`, so the plugin only
   emits Kitty graphics protocol bytes via the library. No `KITTY_*`
   environment variable is required. Because mdd lays out tiles on 8x16 px
   cells, the snacks placement is forced to mdd's exact `cols x rows` cell grid
   instead of letting the library shrink the tile to its own pixel-cell fit.

### Scroll sync

There are no anchors in the headless protocol, so sync is deliberately
approximate:

- On `CursorMoved` in the **Markdown window only**, the source cursor snaps to
  the enclosing top-level block start. The scan treats blank lines as block
  boundaries, ignores blank lines inside fenced code blocks, and snaps a line
  inside a fence to the fence's opening line.
- `preview_row = block_start / total_lines * total_rows` (implemented with
  end-point clamping).
- The preview scrolls only when that estimate is outside the current viewport
  plus a margin of about one third of the window.
- A block at least one viewport tall pins its start at the top margin, so the
  reader does not land in the middle of it. Other blocks are centered when a
  scroll is needed.
- Sync is skipped while the debounced temp write is in flight.
- A manually scrolled preview is left alone for `manual_scroll_grace` ms. Sync
  also compares the actual preview top at each event, so a missed
  `WinScrolled` cannot cause a fight.
- Enter/click in the preview is a one-shot proportional jump back to the
  Markdown source. It does not start continuous follow from the preview.

## Limits

- **Proportional sync, not anchor-exact.** Code blocks, images, tables, and
  unusual layouts make the source/preview mapping approximate.
- **No click-exact mapping.** A click or `<CR>` maps the preview row by
  proportion, not to the exact Markdown element.
- **No preview keyboard control beyond paging.** mdd's own keys (search, links,
  wide-block horizontal scroll, diagrams, etc.) do not work. The preview is
  images plus native window scrolling, with `j`/`k` mapped to pager-style
  scroll-by-line and `<CR>`/click jumping back to the source.
- **No multi-preview.** One live session at a time; opening on another buffer
  closes/recreates the session.
- **No continuous follow from the preview.** Jumping from the preview moves the
  cursor once; subsequent sync still belongs to Markdown-window cursor moves.
- **Only tiles near the viewport are painted.** Distant tiles are blank
  placeholder rows until you scroll near them.
- **Backend required.** `image.nvim` is preferred, `snacks.image` is the tested
  fallback. If neither is installed, `:Mddog open` reports the reason and
  does not open. This build intentionally did not add a hand-written raw
  Kitty-protocol backend because `snacks.image` is present; see "Deferred".
- **image.nvim adapter is best-effort.** It was not installed on the build
  machine, so only the `snacks.image` path was exercised.
- **Very tall tiles.** `snacks.image` encodes placeholder rows with a limited
  diacritic table (about 297 rows per image). mdd normally keeps tiles within
  that range, but extremely long pages at very narrow widths may hit the limit.
- **No exact alignment of every pixel.** mdd's cell metrics are 8x16 px; a
  terminal whose cells have a different aspect ratio can show a slight
  distortion while the tile fills the expected `cols x rows` grid.

## Manual Kitty checklist

Run this inside Kitty (not the build shell):

1. `kitty +kitten icat --version` works, and `nvim --version` shows 0.12.x.
2. Start Neovim with this repo and `snacks.nvim` on `runtimepath`; call
   `require('mddog').setup { backend = 'snacks' }`.
3. Open a Markdown file with headings, a fenced code block, a table, and a
   relative image; run `:Mddog open`.
4. A vertical split appears. The right side shows mdd's rendered page; the left
   side keeps the Markdown source and focus.
5. `<C-p>` moves focus to the preview and back. On the preview, `<CR>` and a
   left click move the Markdown cursor to an approximate source line.
6. Type in the Markdown buffer. After the debounce, the preview updates without
   jumping to the top.
7. Put the cursor deep in the document. The preview scrolls when the estimate
   leaves the viewport margin, and does not scroll for small moves inside the
   band.
8. Manually scroll the preview with the wheel, then move the Markdown cursor.
   The preview stays where you scrolled it for the grace period.
9. Delete or insert several lines so the page grows/shrinks. The preview keeps
   its approximate place and tile gaps stay blank.
10. Edit without saving. Confirm a hidden `.name.md.mddog-*.md` appears
    beside the real file and relative images still render. Save; confirm mdd
    switches back to the real file and the dotfile disappears.
11. Resize the preview window horizontally. After a short debounce, tiles are
    re-rendered at the new column count.
12. `:Mddog close` (or close the preview window). No `mdd --headless`
    process remains and no mirror file is left.
13. Run `:Mddog status` while open: backend, columns, tile count, job id,
    and job path should be sensible.

## Tests

Pure headless tests (no terminal or image backend needed):

```sh
cd /path/to/mddog.nvim
nvim --headless -u NONE -l tests/run.lua
```

Current result:

```text
90 checks, 0 failed
```

They cover:

- stdout line buffering, including `jobstart`'s partial-last-line and trailing
  empty-item shape;
- JSON acceptance, the last-JSON-line rule, protocol 1 mismatch messages, and
  malformed tile rejection;
- last stderr line selection;
- `COLS` clamping and the `--headless COLS -- FILE` argv;
- tile offsets, layout signatures, placeholder-line construction, hit testing,
  and viewport windowing with gaps;
- blank-line/fence-aware block snapping, block ends, proportional estimates,
  tall-block detection, ensure-visible decisions, and preview→source mapping;
- hidden temp naming beside the real file and the unnamed-buffer fallback;
- command registration and config clamping.

Additional manual/headless integration checks performed during development
(not part of `tests/run.lua`, because they need a real `mdd` and a live image
library):

- real `mdd --headless` produced tiles and a 17-line preview buffer;
- a modified buffer created `.<name>.md.mddog-<pid>-<buf>.md` beside the
  source, and a save switched mdd back to the real path and removed it;
- a 120-line document scrolled the preview on a source jump, a manual preview
  scroll was respected during the grace period, and sync resumed afterwards;
- resizing the preview window respawned mdd at the new column count;
- a fake `protocol:2` mdd showed the update hint, stopped the job, and drew no
  tiles;
- partial stderr chunks were joined into the final status line;
- a snacks placement was confirmed at the requested `cols x rows` grid
  (40x9), not a pixel-fit smaller size;
- closing removed the job and did not leave `mdd --headless` processes or temp
  mirrors behind.

## Deferred

- Hand-written raw Kitty-protocol placement for systems with no image library.
  It was not needed here because `snacks.image` is installed; the plugin
  reports a clear error instead of pretending to draw.
- Exercising the `image.nvim` adapter against a real `image.nvim` install.
- Exact source anchors or click-exact mapping (the headless protocol has no
  anchors).
- Preview-side search, link following, wide-block horizontal scrolling, or mdd
  key bindings.
- More than one concurrent preview session.

## License

MIT — see [LICENSE](LICENSE).
