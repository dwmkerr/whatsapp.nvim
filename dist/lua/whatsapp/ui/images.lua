-- Pictures under image tags. Two modes, picked once per session:
--   tag    the [image photo.jpg ✓] line only, what every terminal gets
--   kitty  the real picture through the Kitty graphics protocol, needs a
--          terminal that speaks it plus magick or sips for JPEG to PNG
-- The tag line stays in every mode because <CR>, gx and ]m act on it; the
-- picture hangs under it as virtual lines, so buffer rows never move.
local S = require("whatsapp.state")
local client = require("whatsapp.client")

local M = {}
local ns = vim.api.nvim_create_namespace("whatsapp_images")

-- Kitty draws a virtual placement wherever this character appears with the
-- image id as foreground colour; the diacritics encode the cell's row and
-- column so the terminal can tile the picture across the grid.
local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)
local diacritics = vim.split(
  "0305,030D,030E,0310,0312,033D,033E,033F,0346,034A,034B,034C,0350,0351,0352,0357,035B,0363,0364,0365,0366,0367,0368,0369,036A,036B,036C,036D,036E,036F,0483,0484,0485,0486,0487,0592,0593,0594,0595,0597,0598,0599,059C,059D,059E,059F,05A0,05A1,05A8,05A9,05AB,05AC,05AF,05C4,0610,0611,0612,0613,0614,0615,0616,0617,0657,0658,0659,065A,065B,065D,065E,06D6,06D7,06D8,06D9,06DA,06DB,06DC,06DF,06E0,06E1,06E2,06E4,06E7,06E8,06EB,06EC,0730,0732,0733,0735,0736,073A,073D,073F,0740,0741,0743,0745,0747,0749,074A,07EB,07EC,07ED,07EE,07EF,07F0,07F1,07F3,0816,0817,0818,0819,081B,081C,081D,081E,081F,0820,0821,0822,0823,0825,0826,0827,0829,082A,082B,082C,082D,0951,0953,0954,0F82,0F83,0F86,0F87,135D,135E,135F,17DD,193A,1A17,1A75,1A76,1A77,1A78,1A79,1A7A,1A7B,1A7C,1B6B,1B6D,1B6E,1B6F,1B70,1B71,1B72,1B73,1CD0,1CD1,1CD2,1CDA,1CDB,1CE0,1DC0,1DC1,1DC3,1DC4,1DC5,1DC6,1DC7,1DC8,1DC9,1DCB,1DCC,1DD1,1DD2,1DD3,1DD4,1DD5,1DD6,1DD7,1DD8,1DD9,1DDA,1DDB,1DDC,1DDD,1DDE,1DDF,1DE0,1DE1,1DE2,1DE3,1DE4,1DE5,1DE6,1DFE,20D0,20D1,20D4,20D5,20D6,20D7,20DB,20DC,20E1,20E7,20E9,20F0,2CEF,2CF0,2CF1,2DE0,2DE1,2DE2,2DE3,2DE4,2DE5,2DE6,2DE7,2DE8,2DE9,2DEA,2DEB,2DEC,2DED,2DEE,2DEF,2DF0,2DF1,2DF2,2DF3,2DF4,2DF5,2DF6,2DF7,2DF8,2DF9,2DFA,2DFB,2DFC,2DFD,2DFE,2DFF,A66F,A67C,A67D,A6F0,A6F1,A8E0,A8E1,A8E2,A8E3,A8E4,A8E5,A8E6,A8E7,A8E8,A8E9,A8EA,A8EB,A8EC,A8ED,A8EE,A8EF,A8F0,A8F1,AAB0,AAB2,AAB3,AAB7,AAB8,AABE,AABF,AAC1,FE20,FE21,FE22,FE23,FE24,FE25,FE26,10A0F,10A38,1D185,1D186,1D187,1D188,1D189,1D1AA,1D1AB,1D1AC,1D1AD,1D242,1D243,1D244",
  ",")
local positions = {}
for i, hex in ipairs(diacritics) do
  positions[i] = vim.fn.nr2char(tonumber(hex, 16))
end

local resolved -- mode in use, nil until the first image asks
local converter -- { name, png = fn(src, dst) }
local cache = {} -- source path -> { state, max_cols, max_rows, cols, rows, crop, png, id }
local sent = {} -- kitty id -> true once the terminal holds the image
local passthrough_set = false
local paths = {} -- message id -> path; message objects are rebuilt on every reopen
local asked = {} -- message id -> true while a path request is in flight
local tried = {} -- message id -> true once an automatic download was queued
local queue = {} -- messages waiting for an automatic download
local fetching = false
local render_due = false
local shown = "" -- signature of the placements drawn by the last render
-- Ids are per terminal, not per Neovim, so start from the pid to keep two
-- editors in one window apart. Kept under 2^24 to fit a 24-bit colour.
local next_id = (vim.fn.getpid() % 4096) * 4096

-- Pure helpers, exposed for tests ------------------------------------------

-- Longest side, in pixels, that a w x h picture needs to fill box_w x
-- box_h (box_h nil: width only, the crop takes the rest), or nil when it
-- is already no bigger. Over SSH every byte crosses the network, and a
-- phone photo is several times the pixels a chat bubble can show.
function M.shrink_to(w, h, box_w, box_h)
  local s = box_w / w
  if box_h then
    s = math.min(s, box_h / h)
  end
  if s >= 1 then
    return nil
  end
  return math.max(1, math.ceil(math.max(w, h) * s))
end

-- Whether a picture anchored at buffer line `anchor` can be on screen
-- when the window shows lines top..bot. The rows hang just above or below
-- the anchor, so a few lines of slack cover both and the scroll ahead.
function M.near_view(anchor, top, bot)
  return anchor >= top - 3 and anchor <= bot + 3
end

-- Cells for a w x h pixel image inside max_cols x max_rows, keeping the
-- aspect. cell_w / cell_h are pixels per cell. grow lets a small picture
-- fill the box instead of keeping its own size.
function M.fit(w, h, max_cols, max_rows, cell_w, cell_h, grow)
  if w <= 0 or h <= 0 then
    return 0, 0
  end
  local cols = grow and max_cols or math.min(max_cols, math.max(1, math.ceil(w / cell_w)))
  local rows = math.max(1, math.ceil(cols * cell_w * h / w / cell_h))
  if rows > max_rows then
    rows = max_rows
    cols = math.max(1, math.ceil(rows * cell_h * w / h / cell_w))
  end
  return cols, rows
end

-- WhatsApp's rule: fill the width, let the height follow the aspect up to
-- a cap, then centre-crop the rest. Returns cols, rows and a source
-- rectangle {x, y, w, h} in pixels when a crop is needed. Small pictures
-- are not blown up past their own size unless grow is set.
function M.fit_fill(w, h, cols, max_rows, cell_w, cell_h, grow)
  if w <= 0 or h <= 0 then
    return 0, 0
  end
  if not grow then
    cols = math.max(1, math.min(cols, math.ceil(w / cell_w)))
  end
  local rows = math.max(1, math.ceil(cols * cell_w * h / w / cell_h))
  if rows <= max_rows then
    return cols, rows
  end
  rows = max_rows
  local crop_h = math.min(h, math.floor(rows * cell_h * w / (cols * cell_w)))
  return cols, rows, { x = 0, y = math.floor((h - crop_h) / 2), w = w, h = crop_h }
end

-- Width and height from a PNG's IHDR chunk, which always follows the
-- 8-byte signature and 8 bytes of chunk length and type.
function M.png_size(bytes)
  if #bytes < 24 or bytes:sub(1, 8) ~= "\137PNG\r\n\26\n" then
    return nil
  end
  local function u32(at)
    local a, b, c, d = bytes:byte(at, at + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return u32(17), u32(21)
end

-- Placeholder grid as virt_lines rows, each prefixed with the indent.
function M.placeholder_lines(id, cols, rows, indent)
  local hl = "WhatsAppImage" .. id
  vim.api.nvim_set_hl(0, hl, { fg = id, nocombine = true })
  cols = math.min(cols, #positions)
  rows = math.min(rows, #positions)
  local out = {}
  for r = 1, rows do
    local cells = {}
    for c = 1, cols do
      cells[#cells + 1] = PLACEHOLDER .. positions[r] .. positions[c]
    end
    out[r] = { { indent, "Comment" }, { table.concat(cells), hl } }
  end
  return out
end

-- One graphics command: APC G, key=value pairs, optional payload.
function M.kitty_cmd(opts, payload)
  local parts = {}
  for k, v in pairs(opts) do
    parts[#parts + 1] = k .. "=" .. tostring(v)
  end
  table.sort(parts)
  return "\27_G" .. table.concat(parts, ",") .. (payload and (";" .. payload) or "") .. "\27\\"
end

-- The protocol caps one escape's payload at 4096 base64 bytes. Only the
-- first chunk carries the keys; later ones say whether more follow.
function M.kitty_chunks(opts, data)
  local b64 = vim.base64.encode(data)
  local size, out = 4096, {}
  for i = 1, math.max(#b64, 1), size do
    local more = i + size <= #b64 and 1 or 0
    local o = #out == 0 and vim.tbl_extend("force", opts, { m = more }) or { m = more, q = opts.q }
    out[#out + 1] = M.kitty_cmd(o, b64:sub(i, i + size - 1))
  end
  return out
end

-- tmux only forwards escapes it is told to ignore; the wrapper doubles the
-- inner escapes so tmux's own parser skips them.
function M.wrap_tmux(data)
  return "\27Ptmux;" .. data:gsub("\27", "\27\27") .. "\27\\"
end

-- Environment ---------------------------------------------------------------

-- Inside tmux the environment describes tmux, not the terminal it sits
-- in. tmux has already asked that terminal its name (XTVERSION), which
-- survives shells that force TERM=xterm-256color; fall back to TERM.
local function outer_term(env)
  if not env.TMUX then
    return env.TERM or ""
  end
  local ok, out = pcall(vim.fn.system, { "tmux", "display", "-p", "#{client_termtype} #{client_termname}" })
  return ok and vim.trim(out) or (env.TERM or "")
end

function M.terminal_supports_kitty(env, term)
  env = env or vim.fn.environ()
  term = (term or outer_term(env)):lower()
  return env.TERM_PROGRAM == "ghostty"
    or env.GHOSTTY_RESOURCES_DIR ~= nil
    or env.KITTY_WINDOW_ID ~= nil
    or env.WEZTERM_EXECUTABLE ~= nil
    or term:find("ghostty", 1, true) ~= nil
    or term:find("kitty", 1, true) ~= nil
    or term:find("wezterm", 1, true) ~= nil
end

local function find_converter()
  if vim.fn.executable("magick") == 1 or vim.fn.executable("convert") == 1 then
    local bin = vim.fn.executable("magick") == 1 and "magick" or "convert"
    return {
      name = bin,
      -- [0] takes the first frame; an animated sticker would otherwise
      -- become one numbered PNG per frame and none at dst.
      png = function(src, dst) return { bin, src .. "[0]", "png:" .. dst } end,
      shrink = function(src, dst, px) return { bin, src, "-resize", px .. "x" .. px, "png:" .. dst } end,
    }
  end
  if vim.fn.executable("sips") == 1 then
    return {
      name = "sips",
      png = function(src, dst) return { "sips", "-s", "format", "png", src, "--out", dst } end,
      shrink = function(src, dst, px) return { "sips", "-Z", tostring(px), src, "--out", dst } end,
    }
  end
  return nil
end

-- Pixels per cell from the terminal, falling back to a common size when
-- it does not say (tmux usually reports zero).
local function cell_size()
  local ok, ffi = pcall(require, "ffi")
  if ok then
    pcall(ffi.cdef, [[
      typedef struct { unsigned short row, col, xpixel, ypixel; } wa_winsize;
      int ioctl(int, unsigned long, ...);
    ]])
    local ws = ffi.new("wa_winsize")
    local req = vim.fn.has("linux") == 1 and 0x5413 or 0x40087468
    if ffi.C.ioctl(1, req, ws) == 0 and ws.xpixel > 0 and ws.col > 0 and ws.ypixel > 0 and ws.row > 0 then
      return ws.xpixel / ws.col, ws.ypixel / ws.row
    end
  end
  return 9, 18
end

-- The mode in use. "auto" takes the best the environment offers.
function M.mode()
  if resolved then
    return resolved
  end
  local want = (S.opts.images or {}).mode or "auto"
  converter = find_converter()
  local kitty = M.terminal_supports_kitty() and #vim.api.nvim_list_uis() > 0
  if want == "tag" then
    resolved = "tag"
  elseif want == "kitty" then
    -- Pinned means the user knows the terminal; only the converter is a
    -- hard requirement.
    if converter then
      resolved = "kitty"
    else
      vim.notify("WhatsApp: images.mode kitty needs magick or sips to convert images; showing tags", vim.log.levels.WARN)
      resolved = "tag"
    end
  elseif want == "auto" then
    resolved = (kitty and converter) and "kitty" or "tag"
  else
    vim.notify("WhatsApp: unknown images.mode " .. tostring(want) .. "; showing tags", vim.log.levels.WARN)
    resolved = "tag"
  end
  return resolved
end

-- Terminal output -----------------------------------------------------------

-- "on" only forwards while the pane is on screen, so a picture sent while
-- the user is in another tmux window never reaches the terminal, and sent
-- marks it done. "all" forwards it anyway; the placement is virtual, so
-- nothing is drawn until the pane shows again. tmux before 3.4 only knows
-- "on". run(cmd) returns whether the command succeeded.
function M.enable_passthrough(run)
  for _, value in ipairs({ "all", "on" }) do
    if run({ "tmux", "set", "-p", "allow-passthrough", value }) then
      return value
    end
  end
  return nil
end

local function tmux_ok(cmd)
  local ok = pcall(vim.fn.system, cmd)
  return ok and vim.v.shell_error == 0
end

local function write(data)
  if vim.env.TMUX then
    if not passthrough_set then
      passthrough_set = true
      M.enable_passthrough(tmux_ok)
    end
    data = M.wrap_tmux(data)
  end
  -- Headless Neovim has no UI to send to; the placeholders still render.
  if vim.api.nvim_ui_send then
    pcall(vim.api.nvim_ui_send, data)
  else
    io.stdout:write(data)
  end
end

local function transmit(entry)
  if sent[entry.id] then
    return
  end
  local f = io.open(entry.png, "rb")
  if not f then
    return
  end
  local data = f:read("*a")
  f:close()
  sent[entry.id] = true
  -- Send the bytes, not a path: over SSH the terminal runs on another
  -- machine and cannot open this cache.
  local opts = { a = "T", f = 100, t = "d", U = 1, q = 2, i = entry.id, c = entry.cols, r = entry.rows }
  if entry.crop then
    opts.x, opts.y, opts.w, opts.h = entry.crop.x, entry.crop.y, entry.crop.w, entry.crop.h
  end
  -- Each chunk is its own escape, so tmux gets one passthrough per chunk.
  for _, cmd in ipairs(M.kitty_chunks(opts, data)) do
    write(cmd)
  end
end

-- Conversion -----------------------------------------------------------------

local function cache_dir()
  local dir = vim.fn.stdpath("cache") .. "/whatsapp/images"
  vim.fn.mkdir(dir, "p")
  return dir
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

local function run(cmd, done)
  vim.system(cmd, { text = false }, function(res)
    vim.schedule(function() done(res.code == 0) end)
  end)
end

local function png_dims(path)
  local data = read_file(path)
  if data then
    return M.png_size(data)
  end
  return nil
end

-- PNG for src, converting once into the cache dir and scaled down to the
-- pixels box_w x box_h can show (see shrink_to). cb(png, w, h), or cb(nil)
-- when the file cannot be read or converted. Always calls back later:
-- callers call this from a render and re-render on completion, which must
-- not nest inside the first one.
local function to_png(src, box_w, box_h, cb)
  local key = vim.fn.sha256(src):sub(1, 16)
  local base = src:lower():match("%.png$") and src or (cache_dir() .. "/" .. key .. ".png")
  local function sized()
    local w, h = png_dims(base)
    if not w then
      return cb(nil)
    end
    local px = M.shrink_to(w, h, box_w, box_h)
    if not px then
      return cb(base, w, h)
    end
    local small = cache_dir() .. "/" .. key .. "-" .. px .. ".png"
    local function done()
      local sw, sh = png_dims(small)
      if sw then
        cb(small, sw, sh)
      else
        cb(base, w, h)
      end
    end
    if png_dims(small) then
      return done()
    end
    run(converter.shrink(base, small, px), done)
  end
  if png_dims(base) then
    vim.schedule(sized)
    return
  end
  run(converter.png(src, base), function(ok)
    if ok then
      sized()
    else
      cb(nil)
    end
  end)
end

-- Start preparing an image for the chat; re-render when it is ready.
local function prepare(src, jid, max_cols, max_rows, no_crop, grow)
  local entry = { state = "pending", max_cols = max_cols, max_rows = max_rows }
  cache[src] = entry
  local cw, ch = cell_size()
  local fit = no_crop or S.opts.images.crop == false
  to_png(src, max_cols * cw, fit and max_rows * ch or nil, function(png, w, h)
    if not png then
      entry.state = "failed"
      return
    end
    if fit then
      entry.cols, entry.rows = M.fit(w, h, max_cols, max_rows, cw, ch, grow)
    else
      entry.cols, entry.rows, entry.crop = M.fit_fill(w, h, max_cols, max_rows, cw, ch, grow)
    end
    entry.png = png
    next_id = next_id + 1
    entry.id = next_id
    entry.state = "ready"
    if S.current == jid then
      require("whatsapp.ui.chat").render()
    end
  end)
end

-- Rendering ------------------------------------------------------------------

local placed = {}
local hung = {} -- { entry, anchor } for each picture hung by the last render
function M.clear(buf)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  placed = {}
  hung = {}
end

-- Send the pictures the chat window can show. The rest wait for a scroll:
-- a long chat holds dozens of photos, and over SSH sending them all at
-- once stalls the editor for seconds.
function M.send_visible()
  if not S.win_valid("chat") then
    return
  end
  local win = S.wins.chat
  local top, bot = vim.fn.line("w0", win), vim.fn.line("w$", win)
  for _, h in ipairs(hung) do
    if M.near_view(h.anchor, top, bot) then
      transmit(h.entry)
    end
  end
end

-- After a render: when the set of pictures on screen changed, cells that
-- held placeholders need a repaint the terminal will not do by itself.
function M.commit()
  M.send_visible()
  table.sort(placed)
  local sig = table.concat(placed, ";")
  if sig ~= shown then
    local had = shown ~= ""
    shown = sig
    if had then
      vim.schedule(M.repaint)
    end
  end
end

local STICKER_COLS, STICKER_ROWS = 16, 8

-- Media the plugin can draw as a picture.
function M.drawable(m)
  return m.media_type == "image" or m.media_type == "sticker"
end

-- A video with the thumbnail the phone embeds in it. The thumbnail stands
-- in for the video in the bubble, as on the phone, but the video itself is
-- never fetched for it and is no picture to zoom into.
function M.poster(m)
  return m.media_type == "video" and type(m.thumb) == "string" and m.thumb ~= ""
end

-- Media that gets a picture in the chat.
function M.shown(m)
  return M.drawable(m) or M.poster(m)
end

-- Automatic downloads ------------------------------------------------------

-- Many pictures finishing close together would otherwise re-render the
-- chat once each.
local function render_soon()
  if render_due then
    return
  end
  render_due = true
  vim.defer_fn(function()
    render_due = false
    require("whatsapp.ui.chat").render()
  end, 100)
end

-- One download at a time: the bridge runs two at most and refuses a third,
-- so this leaves a slot for a download the user asks for.
local function pump()
  if fetching then
    return
  end
  -- Only the open chat; the rest are forgotten so they queue again when
  -- that chat is next opened.
  local keep = {}
  for _, m in ipairs(queue) do
    if m.chat_jid == S.current then
      keep[#keep + 1] = m
    else
      tried[m.id] = nil
    end
  end
  queue = keep
  if #queue == 0 then
    return
  end
  -- Newest first: the chat opens at the bottom, so those are on screen.
  table.sort(queue, function(a, b) return (a.ts or 0) < (b.ts or 0) end)
  local m = table.remove(queue)
  fetching = true
  client.request("media.download", { jid = m.chat_jid, id = m.id }, function(err, res)
    fetching = false
    if err and tostring(err):find("in progress", 1, true) then
      -- A manual download holds the other slot; try again shortly.
      table.insert(queue, m)
      vim.defer_fn(pump, 1000)
      return
    end
    if not err and res and res.path then
      paths[m.id] = res.path
      m.path = res.path
      m.cached = true
      if S.current == m.chat_jid then
        render_soon()
      end
    end
    pump()
  end)
end

-- Queue m for download when the options ask for pictures to arrive on
-- their own. Each message is tried once per session, so a failure never
-- loops.
function M.auto_download(m)
  if not S.opts.images.auto_download or m.cached or m.path or tried[m.id] or not M.drawable(m) then
    return
  end
  tried[m.id] = true
  queue[#queue + 1] = m
  -- After the render that queued it, so the whole screen is queued and
  -- the newest goes first.
  vim.schedule(pump)
end

-- The converted entry for m fitted to max_cols, starting conversion (or a
-- refit after a resize) when there is none. nil until it is ready.
local function entry_for(m, max_cols, max_rows)
  if M.mode() == "tag" or not M.shown(m) then
    return nil
  end
  local poster = M.poster(m)
  if poster then
    -- The bridge writes the thumbnail before listing the message, so
    -- there is nothing to ask for.
  elseif m.path then
    paths[m.id] = m.path
  elseif paths[m.id] then
    m.path = paths[m.id]
  else
    -- History arrives with the cached flag but no path; the bridge answers
    -- for cached files without touching the network.
    if m.cached and not asked[m.id] then
      asked[m.id] = true
      client.request("media.download", { jid = m.chat_jid, id = m.id }, function(err, res)
        asked[m.id] = nil
        if err or not res or not res.path then
          return
        end
        paths[m.id] = res.path
        m.path = res.path
        if S.current == m.chat_jid then
          require("whatsapp.ui.chat").render()
        end
      end)
    end
    return nil
  end
  max_cols = math.max(1, math.min(S.opts.images.max_width, max_cols))
  max_rows = math.max(1, math.min(S.opts.images.max_height, max_rows))
  local sticker = m.media_type == "sticker"
  if sticker then
    -- The phone draws stickers small; a 512px square sticker at this cap
    -- is about the size of a short message, never a photo.
    max_cols, max_rows = math.min(max_cols, STICKER_COLS), math.min(max_rows, STICKER_ROWS)
  end
  local src = poster and m.thumb or m.path
  local entry = cache[src]
  if not entry or (entry.state ~= "pending" and (entry.max_cols ~= max_cols or entry.max_rows ~= max_rows)) then
    -- A sticker is a cut-out shape; cropping would cut it. A thumbnail is
    -- a hundred or so pixels wide; the phone stretches it to the bubble,
    -- and so does this, rather than show a postage stamp.
    prepare(src, m.chat_jid, max_cols, max_rows, sticker, poster)
    return nil
  end
  return entry.state == "ready" and entry or nil
end

-- Cells the picture for m takes when fitted to the box, nil until known.
function M.size(m, max_cols, max_rows)
  local entry = entry_for(m, max_cols, max_rows)
  if entry then
    return entry.cols, entry.rows
  end
  return nil
end

-- The line under a video's thumbnail: the play mark and duration the
-- phone lays over the frame. A GIF loops, so it has no duration to show.
function M.poster_caption(m)
  if not M.poster(m) or m.gif then
    return nil
  end
  local caption = "▶"
  if m.seconds and m.seconds > 0 then
    caption = caption .. " " .. require("whatsapp.format").duration(m.seconds)
  end
  return caption
end

-- Hang the picture for message m as virtual lines. `box` frames it inside
-- a bubble: rows get the bubble's side borders and padding and sit above
-- the footer row (anchor); without it rows hang below anchor at indent.
function M.place(buf, anchor, indent, m, max_cols, max_rows, box)
  local entry = entry_for(m, max_cols, max_rows)
  if not entry then
    return
  end
  hung[#hung + 1] = { entry = entry, anchor = anchor }
  local rows = M.placeholder_lines(entry.id, entry.cols, entry.rows, indent)
  local caption = M.poster_caption(m)
  if box then
    local pad = string.rep(" ", math.max(0, box.inner - entry.cols))
    -- The margin stays unfilled so the picture rows match the bubble's
    -- text rows, whose fill also stops at the box.
    for i, r in ipairs(rows) do
      rows[i] = { { indent }, { "│ ", box.hl }, r[2], { pad .. " │", box.hl } }
    end
    if caption then
      local fill = string.rep(" ", math.max(0, box.inner - vim.fn.strdisplaywidth(caption)))
      -- Both groups, so an own bubble's fill runs under the time as it does
      -- under the footer's.
      rows[#rows + 1] = { { indent }, { "│ ", box.hl }, { caption, { box.hl, "WhatsAppTime" } }, { fill .. " │", box.hl } }
    end
  elseif caption then
    rows[#rows + 1] = { { indent }, { caption, "WhatsAppTime" } }
  end
  vim.api.nvim_buf_set_extmark(buf, ns, anchor - 1, 0, { virt_lines = rows, virt_lines_above = box ~= nil })
  placed[#placed + 1] = entry.id .. "@" .. anchor
end

-- Zoom: the whole picture, uncropped, fitted to cols x rows for the chat
-- pane takeover. Returns the ready entry, or nil while converting (the
-- chat re-renders when it is done).
local full = {} -- source path -> entry fitted for the pane
function M.full(m, cols, rows)
  if M.mode() ~= "kitty" or not m or not m.path then
    return nil
  end
  local entry = full[m.path]
  if entry and entry.state == "ready" and entry.max_cols == cols and entry.max_rows == rows then
    return entry
  end
  if entry and entry.state == "pending" then
    return nil
  end
  entry = { state = "pending", max_cols = cols, max_rows = rows }
  full[m.path] = entry
  local cw, ch = cell_size()
  to_png(m.path, cols * cw, rows * ch, function(png, w, h)
    if not png then
      entry.state = "failed"
      vim.notify("WhatsApp: could not read " .. m.path, vim.log.levels.WARN)
      return
    end
    entry.cols, entry.rows = M.fit(w, h, cols, rows, cw, ch)
    entry.png = png
    next_id = next_id + 1
    entry.id = next_id
    entry.state = "ready"
    if S.view == m then
      require("whatsapp.ui.chat").render()
    end
  end)
  return nil
end

-- Lines and spans for the takeover: the picture centred in width x height.
-- Placeholder cells confuse tmux's change tracking: after a picture leaves
-- the screen the outer terminal can keep stale cells. Ask for a full
-- repaint of the client, then of Neovim's own screen.
function M.repaint()
  if vim.env.TMUX then
    pcall(vim.fn.system, { "tmux", "refresh-client" })
  end
  vim.cmd("redraw!")
end

-- Drop the zoomed picture from the terminal once it is off screen.
function M.release_full(m)
  local entry = m and m.path and full[m.path]
  if entry and entry.state == "ready" then
    write(M.kitty_cmd({ a = "d", d = "i", i = entry.id, q = 2 }))
    sent[entry.id] = nil
    full[m.path] = nil
  end
end

function M.full_layout(m, width, height)
  local entry = M.full(m, width - 2, height - 1)
  local lines, spans = {}, {}
  if not entry then
    local text = "loading picture…"
    for _ = 1, math.floor(height / 2) do lines[#lines + 1] = "" end
    lines[#lines + 1] = string.rep(" ", math.max(0, math.floor((width - #text) / 2))) .. text
    spans[1] = { #lines - 1, 0, -1, "Comment" }
    return lines, spans
  end
  transmit(entry)
  placed[#placed + 1] = "full:" .. entry.id
  local pad = string.rep(" ", math.max(0, math.floor((width - entry.cols) / 2)))
  for _ = 1, math.max(0, math.floor((height - entry.rows) / 2)) do lines[#lines + 1] = "" end
  for _, r in ipairs(M.placeholder_lines(entry.id, entry.cols, entry.rows, pad)) do
    lines[#lines + 1] = r[1][1] .. r[2][1]
    spans[#spans + 1] = { #lines - 1, #pad, #lines[#lines], r[2][2] }
  end
  return lines, spans
end

-- A new terminal window, or tmux reattaching from another terminal, holds
-- none of the images sent so far; forgetting them makes the next render
-- send them again.
function M.forget_sent()
  sent = {}
end

-- Whether the terminal behind Neovim is a different one from the last
-- call. Only tmux can swap it: a client attaching from another window, or
-- the same tty reattaching, which tmux marks with a new creation time.
-- Focus fires on every pane switch, and resending on each one floods SSH.
local last_client
function M.client_changed(id)
  if id == nil then
    if not vim.env.TMUX then
      return false
    end
    local ok, out = pcall(vim.fn.system, { "tmux", "display", "-p", "#{client_tty} #{client_created}" })
    id = ok and vim.trim(out) or ""
  end
  local changed = last_client ~= nil and id ~= last_client
  last_client = id
  return changed
end

-- Forget transmitted images so a new session starts clean; the terminal
-- drops them too.
function M.reset()
  for id in pairs(sent) do
    write(M.kitty_cmd({ a = "d", d = "i", i = id, q = 2 }))
  end
  sent = {}
  cache = {}
  full = {}
  asked = {}
  paths = {}
  hung = {}
  shown = ""
end

-- Tests run headless and need a known mode.
function M._set_mode(mode)
  resolved = mode
end

return M
