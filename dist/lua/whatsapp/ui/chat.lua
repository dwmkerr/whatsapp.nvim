local S = require("whatsapp.state")
local format = require("whatsapp.format")
local help = require("whatsapp.ui.help")
local images = require("whatsapp.ui.images")
local bidi = require("whatsapp.bidi")

local M = {}
local ns = vim.api.nvim_create_namespace("whatsapp_chat")
local ns_hint = vim.api.nvim_create_namespace("whatsapp_chat_hint")
local typing_frame = 0
local typing_start = nil -- 0-based line where the typing rows begin, nil when hidden

-- WCAG contrast between two 0xRRGGBB colours.
local function contrast(a, b)
  local function luminance(rgb)
    local function channel(c)
      c = c / 255
      return c <= 0.03928 and c / 12.92 or ((c + 0.055) / 1.055) ^ 2.4
    end
    return 0.2126 * channel(math.floor(rgb / 65536) % 256)
      + 0.7152 * channel(math.floor(rgb / 256) % 256)
      + 0.0722 * channel(rgb % 256)
  end
  local la, lb = luminance(a), luminance(b)
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05)
end

-- Own bubbles fill with DiffAdd, and a colourscheme may draw the name, time
-- or a link in that same colour: onedark's String is its DiffAdd
-- background. Text that would vanish takes the bubble's own foreground,
-- keeping its weight and underline. Cached per colourscheme.
local on_bubble_me = {}
vim.api.nvim_create_autocmd("ColorScheme", {
  callback = function()
    on_bubble_me = {}
  end,
})

local function readable_on_me(group)
  if on_bubble_me[group] then
    return on_bubble_me[group]
  end
  local get = function(name)
    return vim.api.nvim_get_hl(0, { name = name, link = false })
  end
  local bubble, hl = get("WhatsAppBubbleMe"), get(group)
  local result = group
  if bubble.bg and hl.fg and contrast(hl.fg, bubble.bg) < 3 then
    result = group .. "OnBubbleMe"
    vim.api.nvim_set_hl(0, result, {
      fg = bubble.fg or get("Normal").fg,
      bold = hl.bold,
      italic = hl.italic,
      underline = hl.underline,
    })
  end
  on_bubble_me[group] = result
  return result
end

-- Rows for the typing indicator in the open chat, nil when there is none.
local function typing_rows(width)
  local t = S.typing
  if not t or not S.current or t.jid ~= S.current or S.qr or S.help or S.view then
    return nil
  end
  if S.opts.layout == "bubbles" then
    return format.typing_bubble(t.who, typing_frame, width)
  end
  return { format.typing_line(t.who, typing_frame, t.media) }
end
local line_owner = {}
local media_rows = {} -- { { row = 1-based tag row, m = message }, ... } in chat order
local link_rows = {} -- 1-based row -> { { start, end, url }, ... }, byte columns
local rendered_jid = nil -- chat shown by the previous render, for scroll follow

function M.ensure_buf()
  if S.bufs.chat and vim.api.nvim_buf_is_valid(S.bufs.chat) then
    if vim.api.nvim_buf_is_loaded(S.bufs.chat) then
      return S.bufs.chat
    end
    -- :bdelete took its keymaps and options; start over.
    vim.api.nvim_buf_delete(S.bufs.chat, { force = true })
  end
  local buf = vim.api.nvim_create_buf(false, true)
  -- The name people see in :ls and type in :b WhatsApp.
  vim.api.nvim_buf_set_name(buf, "wa://WhatsApp")
  -- Not "nofile": buffer pickers (Snacks, among others) leave those out, and
  -- this is the buffer people switch to. The rendering is never unsaved work,
  -- so every write to the buffer clears 'modified', and :w has nothing to do.
  vim.bo[buf].buftype = "acwrite"
  vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = function() vim.bo[buf].modified = false end })
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "whatsapp"
  vim.bo[buf].modifiable = false
  S.bufs.chat = buf

  local wa = require("whatsapp")
  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
  end
  for _, k in ipairs({ "i", "a", "o", "A", "I" }) do
    map(k, wa.focus_compose, "Compose message")
  end
  map("g/", function() wa.find() end, "Find a chat or contact")
  map("R", function() wa.reply_to(M.message_under_cursor()) end, "Reply to message")
  map("r", function() wa.react_to(M.message_under_cursor()) end, "React to message")
  map("Y", function() wa.copy_message(M.message_under_cursor()) end, "Copy the message as written")
  map("<CR>", function()
    if S.view then
      wa.close_view()
    else
      wa.media_menu(M.media_target())
    end
  end, "Media menu, or close the picture")
  map("gx", function()
    local url = M.link_target()
    if url then
      vim.ui.open(url)
    else
      wa.open_media(M.media_target())
    end
  end, "Open the link under the cursor, else media")
  map("]m", function() wa.next_media(1) end, "Next media")
  map("[m", function() wa.next_media(-1) end, "Previous media")
  map("K", wa.load_older, "Load older messages")
  map("~", function() wa.toggle_unread(S.current) end, "Toggle unread")
  map("gU", function() wa.set_unread(S.current, true) end, "Mark chat unread and close it")
  map("gu", function() wa.set_unread(S.current, false) end, "Mark chat read")
  map("<Tab>", function() wa.focus_next(1) end, "Next pane")
  map("<S-Tab>", function() wa.focus_next(-1) end, "Previous pane")
  map("q", function()
    if S.help then
      wa.toggle_help()
    elseif S.view then
      wa.close_view()
    else
      wa.close()
    end
  end, "Close help or picture, or WhatsApp")
  map("<Esc>", function()
    if S.help then
      wa.toggle_help()
    elseif S.view then
      wa.close_view()
    end
  end, "Close help or picture")
  map("g?", wa.toggle_help, "All keys")
  map("L", M.toggle_layout, "Toggle bubble/line layout")
  vim.api.nvim_create_autocmd("CursorMoved", { buffer = buf, callback = M.update_hint })
  return buf
end

function M.media_count()
  return #media_rows
end

-- The attachment that <CR> and gx act on: the media message under the
-- cursor, else the newest one in the chat. Returns message and its tag row.
function M.media_target()
  if #media_rows == 0 then
    return nil
  end
  if S.win_valid("chat") then
    local row = vim.api.nvim_win_get_cursor(S.wins.chat)[1]
    local m = line_owner[row]
    if m and m.media_type and m.media_type ~= "" then
      for _, e in ipairs(media_rows) do
        if e.m == m then
          return m, e.row
        end
      end
    end
  end
  local last = media_rows[#media_rows]
  return last.m, last.row
end

-- The link gx opens: the one under the cursor, else the first on the
-- cursor's row, else the first in the message under the cursor when that
-- message has no attachment for gx to open instead.
function M.link_target()
  if not S.win_valid("chat") then
    return nil
  end
  local pos = vim.api.nvim_win_get_cursor(S.wins.chat)
  local row, col = pos[1], pos[2]
  local on_row = link_rows[row] or {}
  for _, l in ipairs(on_row) do
    if col >= l[1] and col < l[2] then
      return l[3]
    end
  end
  if on_row[1] then
    return on_row[1][3]
  end
  local m = line_owner[row]
  if m and (m.media_type or "") == "" then
    return format.urls(m.text)[1]
  end
  return nil
end

-- ]m / [m: move the cursor to the next or previous attachment, counting
-- from the cursor, or from before the first / after the last row when
-- from_edge is set. Returns false when there is none that way so the
-- caller can fall through.
function M.next_media(dir, from_edge)
  if not S.win_valid("chat") then
    return false
  end
  if #media_rows == 0 then
    vim.notify("WhatsApp: no media in this chat", vim.log.levels.INFO)
    return false
  end
  local row, cur
  if from_edge then
    row = dir > 0 and 0 or vim.api.nvim_buf_line_count(S.bufs.chat) + 1
  else
    row = vim.api.nvim_win_get_cursor(S.wins.chat)[1]
    cur = line_owner[row]
  end
  local target
  if dir > 0 then
    for _, e in ipairs(media_rows) do
      if e.row > row and e.m ~= cur then
        target = e
        break
      end
    end
  else
    for i = #media_rows, 1, -1 do
      local e = media_rows[i]
      if e.row < row and e.m ~= cur then
        target = e
        break
      end
    end
  end
  if not target then
    return false
  end
  vim.api.nvim_win_set_cursor(S.wins.chat, { target.row, 0 })
  M.update_hint()
  return true
end

-- Keys are not discoverable from the tag alone, so the target attachment
-- carries a hint on a virtual line under its message: keys in Special,
-- words in Comment, like the splash. Its own line, so it never wraps into
-- the message text.
function M.update_hint()
  local buf = S.bufs.chat
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, ns_hint, 0, -1)
  local m, row = M.media_target()
  if not m then
    return
  end
  local entry
  for _, e in ipairs(media_rows) do
    if e.m == m then
      entry = e
    end
  end
  local tag_line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
  local indent = tag_line:match("^%s*") .. "  "
  local anchor = entry and entry.last or row
  vim.api.nvim_buf_set_extmark(buf, ns_hint, anchor - 1, 0, {
    virt_lines = { {
      { indent, "Comment" },
      { "<CR>", "Special" }, { " menu · ", "Comment" },
      { "gx", "Special" }, { " open · ", "Comment" },
      { "[m ]m", "Special" }, { " prev / next", "Comment" },
    } },
  })
  -- Virtual lines under the last buffer line sit below the window edge when
  -- the view was scrolled before they existed; re-anchor the bottom so the
  -- hint is on screen whenever the cursor is at the end of the chat.
  if S.win_valid("chat") and anchor == vim.api.nvim_buf_line_count(buf) then
    vim.api.nvim_win_call(S.wins.chat, function()
      if vim.api.nvim_win_get_cursor(0)[1] == anchor then
        vim.cmd("normal! zb")
      end
    end)
  end
end

function M.toggle_layout()
  S.opts.layout = S.opts.layout == "bubbles" and "lines" or "bubbles"
  M.render()
end

function M.message_under_cursor()
  if not S.win_valid("chat") then
    return nil
  end
  local row = vim.api.nvim_win_get_cursor(S.wins.chat)[1]
  return line_owner[row]
end

-- Text for the chat window when nothing is open: a short centred block
-- that reflects what the bridge is doing.
local function splash(width, height)
  local client = require("whatsapp.client")
  -- Each row: { text = ..., hl = line highlight } or { key = ..., text = ... }.
  local rows = { { text = "WhatsApp", hl = "Title" }, {} }
  local function note(text)
    rows[#rows + 1] = { text = text, hl = "Comment" }
  end
  local function key(k, text)
    rows[#rows + 1] = { key = k, text = text }
  end
  if not client.running() then
    note(S.fatal or "bridge not running")
    key(":WhatsApp", S.fatal and "tries again" or "restarts it")
  elseif S.qr then
    note("scan with WhatsApp > Linked Devices > Link a Device")
    if height < #S.qr + 4 or width < vim.fn.strdisplaywidth(S.qr[1]) then
      note("code is " .. #S.qr .. " rows · zoom out or enlarge the window to see it all")
    end
    rows[#rows + 1] = {}
    for _, l in ipairs(S.qr) do
      rows[#rows + 1] = { text = l, hl = "Normal" }
    end
    rows[#rows + 1] = {}
    note("waiting for scan · q closes")
  elseif S.pairing then
    note("connecting… waiting for a QR code")
  elseif S.status.paired == false then
    note("not paired")
    rows[#rows + 1] = {}
    key(":WhatsApp login", "links this device")
    rows[#rows + 1] = {}
    note("then scan the code with WhatsApp > Linked Devices")
  elseif S.replaced then
    note("another client took over this session")
    key(":WhatsApp stop", "then :WhatsApp reconnects")
  elseif not S.status.connected then
    note("connecting…")
  elseif S.sync and not S.synced then
    local p = S.sync_percent()
    note("syncing history" .. (p and (" · " .. p .. "%") or ""))
  else
    local chats, unread = S.inbox(), 0
    for _, c in ipairs(chats) do
      if c.unread > 0 then
        unread = unread + 1
      end
    end
    key("<CR>", "open chat")
    key("i", "open and compose")
    key("g/", "find a chat or contact")
    key("u", "next unread")
    key("gU gu ~", "mark unread / read / toggle")
    key("<Tab>", "next pane")
    key("g?", "all keys")
    key("q", "close")
    rows[#rows + 1] = {}
    note("connected · " .. #chats .. " chats · " .. unread .. " unread")
    local stale = S.out_of_sync_label()
    if stale then
      rows[#rows + 1] = { text = stale .. " out of sync · open WhatsApp on your phone", hl = "WarningMsg" }
    end
  end

  local keyw = 0
  for _, r in ipairs(rows) do
    if r.key then
      keyw = math.max(keyw, #r.key + 2)
    end
  end
  local block = 0
  for _, r in ipairs(rows) do
    r.line = r.key and (r.key .. string.rep(" ", keyw - #r.key) .. r.text) or (r.text or "")
    block = math.max(block, vim.fn.strdisplaywidth(r.line))
  end
  local pad = string.rep(" ", math.max(0, math.floor((width - block) / 2)))
  local lines, spans = {}, {}
  for _ = 1, math.max(0, math.floor((height - #rows) / 2)) do
    lines[#lines + 1] = ""
  end
  for _, r in ipairs(rows) do
    local line = #lines
    lines[#lines + 1] = r.line ~= "" and (pad .. r.line) or ""
    if r.hl then
      spans[#spans + 1] = { line, 0, -1, r.hl }
    elseif r.key then
      spans[#spans + 1] = { line, #pad, #pad + #r.key, "Special" }
    end
  end
  return lines, spans
end

-- Re-render the current conversation. Keeps the view pinned to the bottom
-- unless the user has scrolled up to read history. opts.bottom forces the
-- jump, for a message the user has just sent.
function M.render(opts)
  if not S.visible() then
    S.stale.chat = true
    return
  end
  S.stale.chat = nil
  local buf = M.ensure_buf()
  local msgs = S.current and S.messages[S.current] or {}
  local chat = S.current and S.chat_by_jid[S.current]
  local width = S.text_width("chat", 80)
  local height = S.win_valid("chat") and vim.api.nvim_win_get_height(S.wins.chat) or 20
  -- Same box rule as format.bubbles, so a picture is fitted to the widest
  -- bubble the pane allows.
  local bubble_inner_max = math.max(24, math.floor(width * 0.7)) - 4
  -- A picture never takes more than half the pane, whatever the option.
  local image_rows = math.max(1, math.floor(height / 2))
  local lines, owners, spans
  -- A pending QR code takes the pane over even with a chat open: you can
  -- only be pairing because there is no session to read from anyway.
  if S.help then
    lines, spans = help.layout(width, height)
    owners = {}
  elseif S.view then
    images.clear(buf)
    lines, spans = images.full_layout(S.view, width, height)
    owners = {}
  elseif not S.current or S.qr then
    lines, spans = splash(width, height)
    owners = {}
    -- A wrapped QR code cannot be scanned; let it run off the edge instead.
    if S.win_valid("chat") then
      S.set_win_opt("chat", "wrap", S.qr == nil)
    end
  elseif S.opts.layout == "bubbles" then
    lines, owners, spans = format.bubbles(msgs, chat and chat.is_group, width, function(m)
      return images.size(m, bubble_inner_max, image_rows)
    end)
  else
    lines, owners, spans = format.conversation(msgs, chat and chat.is_group, width)
  end
  if #lines == 0 then
    local text = "no messages yet · i to write"
    lines = { string.rep(" ", math.max(0, math.floor((width - #text) / 2))) .. text }
    spans = { { 0, 0, -1, "Comment" } }
    owners = {}
  end
  line_owner = owners
  -- Tag row per media message: the first of its lines that holds the tag.
  media_rows = {}
  local seen = {}
  for i, m in pairs(owners) do
    if m.media_type and m.media_type ~= "" then
      if not seen[m] and lines[i]:find("[" .. m.media_type, 1, true) then
        seen[m] = { row = i, m = m, last = i }
        media_rows[#media_rows + 1] = seen[m]
      end
      if seen[m] and i > seen[m].last then
        seen[m].last = i
      end
    end
  end
  table.sort(media_rows, function(a, b) return a.row < b.row end)

  -- The indicator is real buffer text below the last message so following
  -- the bottom keeps it on screen; the timer rewrites just those rows.
  typing_start = nil
  local trows = typing_rows(width)
  if trows then
    if S.opts.layout == "bubbles" then
      lines[#lines + 1] = ""
    end
    typing_start = #lines
    for _, r in ipairs(trows) do
      lines[#lines + 1] = r
      spans[#spans + 1] = { #lines - 1, 0, -1, "WhatsAppBubble" }
    end
  end

  -- Follow the bottom unless the user scrolled up in this same chat; a
  -- newly opened chat always starts at its latest message.
  local follow, view = true, nil
  local old_count = vim.api.nvim_buf_line_count(buf)
  if S.win_valid("chat") and S.current == rendered_jid and not (opts and opts.bottom) then
    local row = vim.api.nvim_win_get_cursor(S.wins.chat)[1]
    follow = row >= old_count - 1
    view = vim.api.nvim_win_call(S.wins.chat, vim.fn.winsaveview)
  end
  -- Help and the QR code park the cursor at the top; forget the chat so the
  -- next conversation render follows the bottom again.
  if S.help or S.qr or S.view then
    rendered_jid = nil
  else
    rendered_jid = S.current
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  -- Pictures: inside the bubble above its footer, or under the message at
  -- the tag's indent in the lines layout. Either way above the hint.
  images.clear(buf)
  for _, e in ipairs(media_rows) do
    images.auto_download(e.m)
    if images.shown(e.m) then
      if S.opts.layout == "bubbles" then
        local footer = lines[e.last] or ""
        local indent = footer:match("^%s*")
        local inner = vim.fn.strdisplaywidth(footer) - #indent - 4
        images.place(buf, e.last, indent, e.m, bubble_inner_max, image_rows,
          { inner = inner, hl = e.m.from_me and "WhatsAppBubbleMe" or "WhatsAppBubble" })
      else
        local indent = (lines[e.row] or ""):match("^%s*") .. "  "
        images.place(buf, e.last, indent, e.m, width - #indent - 1, image_rows)
      end
    end
  end
  local own = {}
  for _, s in ipairs(spans) do
    if s[4] == "WhatsAppBubbleMe" then
      own[s[1]] = true
    end
  end
  for _, s in ipairs(spans) do
    local line, cs, ce, group = s[1], s[2], s[3], s[4]
    if own[line] and group ~= "WhatsAppBubbleMe" then
      group = readable_on_me(group)
    end
    if ce == -1 then
      vim.api.nvim_buf_set_extmark(buf, ns, line, 0, { line_hl_group = group })
    else
      vim.api.nvim_buf_set_extmark(buf, ns, line, cs, { end_col = math.min(ce, #lines[line + 1]), hl_group = group })
    end
  end
  -- Links become terminal hyperlinks (OSC 8). The terminal cannot rebuild a
  -- URL that wrapping cut across rows, so every piece carries the whole one.
  link_rows = {}
  for _, l in ipairs(format.link_spans(lines, owners)) do
    local group = own[l[1]] and readable_on_me("WhatsAppLink") or "WhatsAppLink"
    vim.api.nvim_buf_set_extmark(buf, ns, l[1], l[2], { end_col = l[3], url = l[4], hl_group = group })
    local row = link_rows[l[1] + 1] or {}
    row[#row + 1] = { l[2], l[3], l[4] }
    link_rows[l[1] + 1] = row
  end

  if S.win_valid("chat") then
    local name = S.help and "WhatsApp keys"
      or (S.view and ((S.view.filename ~= "" and bidi.visual(S.view.filename) or "image") .. " · q closes"))
      or (S.current and S.chat_title(S.current) or "WhatsApp")
    S.set_win_opt("chat", "winbar", " " .. S.bar_text(name))
    -- The chat window is often not the current one (the list or compose
    -- pane has focus), and Neovim leaves a non-current window's topline
    -- alone when its buffer changes. Scroll explicitly inside the window so
    -- the view matches the cursor.
    vim.api.nvim_win_call(S.wins.chat, function()
      if S.help or S.view or not S.current or S.qr then
        -- Help, picture, splash and QR code read from the top.
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        vim.cmd("normal! zt")
      elseif follow then
        vim.api.nvim_win_set_cursor(0, { #lines, 0 })
        vim.cmd("normal! zb")
      elseif view then
        -- Replacing the lines can scroll the window by a row or two.
        vim.fn.winrestview(view)
      end
    end)
  end
  M.update_hint()
  images.commit()
end

-- Update the typing indicator. Appearing or disappearing re-renders the
-- chat; a frame change rewrites the indicator rows in place.
function M.render_typing(advance)
  if advance then
    typing_frame = typing_frame + 1
  end
  local buf = S.bufs.chat
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local trows = typing_rows(S.text_width("chat", 80))
  if trows == nil and typing_start == nil then
    return
  end
  if trows == nil or typing_start == nil then
    M.render()
    return
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, typing_start, -1, false, trows)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  vim.api.nvim_buf_clear_namespace(buf, ns, typing_start, -1)
  for i = typing_start, typing_start + #trows - 1 do
    vim.api.nvim_buf_set_extmark(buf, ns, i, 0, { line_hl_group = "WhatsAppBubble" })
  end
end

return M
