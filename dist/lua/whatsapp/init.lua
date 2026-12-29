local client = require("whatsapp.client")
local S = require("whatsapp.state")
local list = require("whatsapp.ui.list")
local chat = require("whatsapp.ui.chat")
local compose = require("whatsapp.ui.compose")
local display = require("whatsapp.text")
local bidi = require("whatsapp.bidi")

local M = {}

local function plugin_root()
  local src = debug.getinfo(1, "S").source:sub(2)
  return vim.fn.fnamemodify(src, ":h:h:h")
end

local defaults = {
  bin = nil, -- defaults to <plugin>/bin/wa-bridge
  store = vim.fn.stdpath("data") .. "/whatsapp",
  fixture = nil, -- path to a synthetic account to replay instead of connecting, see docs/development.md
  list_width = 32,
  unread_count = true, -- show how many messages are unread, in place of the dot
  compose_height = 3,
  persist_drafts = true, -- keep unsent drafts across restarts, in <store>/drafts.json
  page_size = 100,
  notify = true,
  mark_read_on_view = true,
  default_reaction = "👍",
  layout = "bubbles", -- or "lines"
  -- A new tab is what the plugin has always opened; "window" builds the
  -- panes in the current window instead, like opening any other buffer.
  open = "tab", -- where :WhatsApp opens: a new "tab" or the current "window"
  bidi = true, -- put right-to-left text in display order; false for terminals that do it themselves
  images = {
    mode = "auto", -- "auto" | "tag" | "kitty", see docs/configuration.md
    max_width = 60, -- cells; pictures fill the bubble up to this
    max_height = 20, -- rows, also capped at half the pane
    crop = true, -- centre-crop pictures taller than max_height rather than shrink them
    auto_download = true, -- fetch pictures and stickers in the open chat as they show
  },
}

local function define_highlights()
  local hl = function(name, opts)
    opts.default = true
    vim.api.nvim_set_hl(0, name, opts)
  end
  hl("WhatsAppUnread", { bold = true })
  hl("WhatsAppFilter", { bold = true })
  hl("WhatsAppCurrent", { link = "Visual" })
  hl("WhatsAppTime", { link = "Comment" })
  hl("WhatsAppSender", { link = "Identifier" })
  hl("WhatsAppMe", { link = "String" })
  -- Underlined like a link: the tag responds to keys.
  local special = vim.api.nvim_get_hl(0, { name = "Special", link = false })
  hl("WhatsAppMedia", { fg = special.fg, underline = true })
  hl("WhatsAppLink", { link = "Underlined" })
  hl("WhatsAppSeparator", { link = "Comment" })
  hl("WhatsAppQuote", { link = "Comment" })
  hl("WhatsAppReaction", { link = "Special" })
  hl("WhatsAppBubble", { link = "Normal" })
  hl("WhatsAppBubbleMe", { link = "DiffAdd" })
  -- The phone marks drafts in green.
  hl("WhatsAppDraft", { link = "String" })
  hl("WhatsAppSearch", { link = "CursorLine" })
end

local function notify(msg, level)
  vim.notify("WhatsApp: " .. msg, level or vim.log.levels.INFO)
end

-- Incoming-message notifications are coalesced into one line: several
-- echoes in one redraw would stack into a hit-enter prompt.
local pending = { count = 0, names = {}, seen = {}, timer = nil }

local function flush_notifications()
  pending.timer = nil
  local line = "WhatsApp ● " .. pending.count .. " new · " .. table.concat(pending.names, ", ")
  local max = math.max(20, vim.o.columns - 12)
  if vim.fn.strdisplaywidth(line) > max then
    line = display.fit(line, max - 1) .. "…"
  end
  pending.count, pending.names, pending.seen = 0, {}, {}
  vim.notify(line, vim.log.levels.INFO, { title = "WhatsApp" })
end

local function queue_notification(chat_name)
  chat_name = display.name(chat_name)
  pending.count = pending.count + 1
  if not pending.seen[chat_name] then
    pending.seen[chat_name] = true
    -- Each name in display order on its own, so two Hebrew names keep
    -- their places in the list.
    table.insert(pending.names, bidi.visual(chat_name))
  end
  if not pending.timer then
    pending.timer = vim.defer_fn(flush_notifications, 300)
  end
end

-- Presence and typing -------------------------------------------------------

-- Online while a chat is open and the terminal is focused, like the phone
-- with a chat on screen. WhatsApp only sends typing notifications to
-- devices that are online.
local function set_presence(available)
  if S.available == available or not client.running() then
    return
  end
  S.available = available
  client.request("presence", { available = available }, function() end)
end

local typing_timer = nil

local function stop_typing()
  if typing_timer then
    typing_timer:stop()
    typing_timer:close()
    typing_timer = nil
  end
  S.typing = nil
  chat.render_typing(false)
end

local function start_typing(d)
  S.typing = { jid = d.chat, sender = d.sender, who = d.sender_name, media = d.media, since = vim.uv.now() }
  chat.render_typing(true)
  if not typing_timer then
    typing_timer = vim.uv.new_timer()
    typing_timer:start(0, 400, vim.schedule_wrap(function()
      -- WhatsApp sometimes never sends "paused"; drop a stale indicator.
      if not S.typing or vim.uv.now() - S.typing.since > 15000 then
        stop_typing()
        return
      end
      chat.render_typing(true)
    end))
  end
end

-- The bridge wipes its store on logout; the editor's copy has to go too,
-- or reopening shows the last chat of an account that is no longer linked.
local function forget_session()
  stop_typing()
  S.current = nil
  S.messages = {}
  S.set_chats({})
  for _, draft in pairs(S.drafts) do
    if draft.buf and vim.api.nvim_buf_is_valid(draft.buf) then
      vim.api.nvim_buf_delete(draft.buf, { force = true })
    end
  end
  compose.forget()
  S.wins.compose = nil
  require("whatsapp.ui.images").reset()
  chat.render()
  list.render()
end

-- Bridge events ------------------------------------------------------------

local function wire_events()
  client.clear_listeners()
  client.on("ready", function(data)
    S.status = data
    S.fatal = nil
    S.replaced = false
    chat.render()
  end)
  client.on("unpaired", function()
    S.status.paired = false
    chat.render()
    notify("not paired yet, run :WhatsApp login", vim.log.levels.WARN)
  end)
  client.on("connected", function()
    S.status.connected = true
    S.replaced = false
    chat.render()
    M.refresh_chats()
    -- Contacts may have synced after history on a previous run.
    client.request("names.refresh", nil, function() end)
  end)
  client.on("disconnected", function(d)
    S.status.connected = false
    if d and d.reason == "replaced" then
      S.replaced = true
      notify("another client took over this session, run :WhatsApp stop then :WhatsApp", vim.log.levels.WARN)
    end
    chat.render()
  end)
  client.on("logged_out", function(d)
    S.status.paired = false
    S.status.connected = false
    S.synced = false
    forget_session()
    if d and d.reason == "user" then
      return
    end
    notify("logged out (" .. (d and d.reason or "?") .. "), run :WhatsApp login", vim.log.levels.ERROR)
  end)
  client.on("pair.qr", function(d)
    S.pairing = false
    S.qr = d.lines
    if not S.layout_valid() then
      M.open()
    end
    chat.render()
  end)
  local function end_pairing()
    S.pairing = false
    S.qr = nil
    chat.render()
  end
  client.on("pair.ok", function()
    end_pairing()
    S.status.paired = true
    S.just_paired = true
    notify("paired, syncing history")
  end)
  client.on("pair.timeout", function()
    end_pairing()
    notify("pairing timed out, run :WhatsApp login again", vim.log.levels.WARN)
  end)
  client.on("pair.error", function(d)
    end_pairing()
    notify("pairing failed: " .. d.error, vim.log.levels.ERROR)
  end)
  client.on("sync.progress", function(d)
    S.sync = d
    list.update_bar()
    if not S.current then
      chat.render()
    end
  end)
  client.on("sync.done", function()
    S.synced = true
    S.sync = nil
    M.refresh_chats()
    if S.just_paired then
      S.just_paired = false
      notify("history synced")
    end
    chat.render()
  end)
  -- A collection waiting on the phone stops syncing until the phone answers,
  -- and nothing here can cure it, so say so rather than fail quietly.
  client.on("appstate.waiting", function(d)
    if not S.out_of_sync[d.name] then
      S.out_of_sync[d.name] = true
      notify(S.out_of_sync_label(d.name) .. " are out of sync, open WhatsApp on your phone to repair them", vim.log.levels.WARN)
    end
    chat.render()
  end)
  client.on("appstate.synced", function(d)
    if S.out_of_sync[d.name] then
      S.out_of_sync[d.name] = nil
      notify(S.out_of_sync_label(d.name) .. " back in sync")
    end
    chat.render()
  end)
  client.on("chats.changed", function()
    M.refresh_chats_soon()
  end)
  client.on("typing", function(d)
    if d.chat ~= S.current then
      return
    end
    if d.state == "composing" then
      start_typing(d)
    else
      stop_typing()
    end
  end)
  client.on("message", function(d)
    local m = d.message
    if S.messages[m.chat_jid] then
      table.insert(S.messages[m.chat_jid], m)
    end
    if S.typing and S.typing.jid == m.chat_jid and S.typing.sender == m.sender then
      stop_typing()
    end
    local visible = S.current == m.chat_jid and S.visible()
    if visible then
      chat.render()
    end
    -- The phone only reads a message while WhatsApp is on screen, so one
    -- that lands while the terminal is in the background stays unread
    -- until focus comes back.
    if visible and S.focused then
      if S.opts.mark_read_on_view and not m.from_me then
        client.request("chat.read", { jid = m.chat_jid })
      end
    elseif S.current == m.chat_jid and not m.from_me then
      S.unseen = m.chat_jid
    end
    if not visible and S.opts.notify and S.synced and not m.from_me then
      -- Messages replayed at startup are already marked unread in the list.
      queue_notification(d.chat_name)
    end
    M.refresh_chats_soon()
  end)
  client.on("message.reacted", function(d)
    for _, m in ipairs(S.messages[d.chat_jid] or {}) do
      if m.id == d.id then
        m.reactions = d.reactions
      end
    end
    if S.current == d.chat_jid and S.layout_valid() then
      chat.render()
    end
  end)
  client.on("message.edited", function(d)
    for _, m in ipairs(S.messages[d.chat_jid] or {}) do
      if m.id == d.id then
        m.text = d.text
        m.edited = true
      end
    end
    if S.current == d.chat_jid and S.layout_valid() then
      chat.render()
    end
    M.refresh_chats_soon()
  end)
  client.on("fatal", function(d)
    S.fatal = d.error
    notify(d.error, vim.log.levels.ERROR)
  end)
  client.on("exit", function(d)
    -- A refused start already explained itself through "fatal".
    if d.code ~= 0 and not S.fatal then
      notify("bridge exited with code " .. d.code .. "\n" .. table.concat(d.stderr, "\n"), vim.log.levels.ERROR)
    end
    chat.render()
  end)
end

-- Data ---------------------------------------------------------------------

function M.refresh_names()
  client.request("names.refresh", nil, function(err, res)
    if err then
      notify(err, vim.log.levels.ERROR)
      return
    end
    notify("renamed " .. res.renamed .. " chats")
    M.refresh_chats()
    if S.current and S.layout_valid() then
      M.open_chat(S.current)
    end
  end)
end

-- Set the unread flag on a chat, mirrored to the phone like the app's
-- "Mark as unread". Marking the open chat unread also closes it, otherwise
-- the next incoming message would read it again.
function M.set_unread(jid, unread)
  local c = jid and S.chat_by_jid[jid]
  if not c then
    return
  end
  if not unread then
    c.unread = 0
    client.request("chat.read", { jid = jid })
  else
    c.unread = 1
    client.request("chat.unread", { jid = jid })
    if S.current == jid then
      S.current = nil
      stop_typing()
      set_presence(false)
      if S.win_valid("compose") then
        vim.api.nvim_win_close(S.wins.compose, true)
        S.wins.compose = nil
      end
      chat.render()
      compose.update_winbar()
      if S.win_valid("list") then
        vim.api.nvim_set_current_win(S.wins.list)
      end
    end
  end
  list.render()
end

function M.toggle_unread(jid)
  local c = jid and S.chat_by_jid[jid]
  if c then
    M.set_unread(jid, c.unread == 0)
  end
end

-- Cycle focus list, chat, compose (when open), like Tab in diffview or
-- lazygit. dir is 1 or -1.
function M.focus_next(dir)
  local order = {}
  for _, name in ipairs({ "list", "chat", "compose" }) do
    if S.win_valid(name) then
      order[#order + 1] = name
    end
  end
  if #order == 0 then
    return
  end
  local cur = vim.api.nvim_get_current_win()
  local idx = 0
  for i, name in ipairs(order) do
    if S.wins[name] == cur then
      idx = i
    end
  end
  local nxt = order[((idx - 1 + dir) % #order) + 1]
  vim.api.nvim_set_current_win(S.wins[nxt])
end

-- Coalesce bursts into one list redraw. At startup the bridge replays every
-- missed message and each one changes the list; redrawing per message
-- made the rows flicker. While a sync reports progress, redraw at most
-- once a second and let the winbar show how far it is.
local refresh_timer
function M.refresh_chats_soon()
  if refresh_timer then
    return
  end
  if not S.visible() then
    S.stale.chats = true
    return
  end
  refresh_timer = vim.defer_fn(function()
    refresh_timer = nil
    M.refresh_chats()
  end, S.sync_percent() and 1000 or 150)
end

function M.refresh_chats()
  if refresh_timer then
    refresh_timer:stop()
    refresh_timer:close()
    refresh_timer = nil
  end
  S.stale.chats = nil
  client.request("chats.list", nil, function(err, chats)
    if err then
      notify(err, vim.log.levels.ERROR)
      return
    end
    S.set_chats(chats)
    if S.layout_valid() then
      list.render()
      -- The splash quotes chat and unread counts, so it is stale until the
      -- first list arrives.
      if not S.current then
        chat.render()
      end
    end
  end)
end

-- Help is a flag the chat pane renders over everything else, so any action
-- that gives the pane new content has to drop it first. Focus stays put:
-- the caller decides where the user ends up.
local function dismiss_help()
  S.help = false
  S.help_return = nil
end

function M.open_chat(jid)
  if not jid then
    return
  end
  dismiss_help()
  S.view = nil
  if S.current ~= jid then
    stop_typing()
  end
  S.current = jid
  S.unseen = nil
  set_presence(true)
  M.ensure_compose()
  -- Drop the previous chat's view immediately, even if loading this one is slow.
  chat.render()
  list.render()
  client.request("messages.list", { jid = jid, limit = S.opts.page_size }, function(err, msgs)
    if err then
      notify(err, vim.log.levels.ERROR)
      return
    end
    -- A live message can land while this request is in flight; keep any
    -- the snapshot does not already contain.
    local seen = {}
    for _, m in ipairs(msgs) do
      seen[m.id] = true
    end
    for _, m in ipairs(S.messages[jid] or {}) do
      if not seen[m.id] and m.ts >= (msgs[#msgs] and msgs[#msgs].ts or 0) then
        table.insert(msgs, m)
      end
    end
    S.messages[jid] = msgs
    if S.current == jid then
      chat.render()
      list.render()
      compose.update_winbar()
    end
  end)
  local c = S.chat_by_jid[jid]
  if S.opts.mark_read_on_view and c and c.unread > 0 then
    c.unread = 0
    client.request("chat.read", { jid = jid })
  end
end

function M.load_older()
  local jid = S.current
  local msgs = jid and S.messages[jid]
  if not msgs or #msgs == 0 then
    return
  end
  client.request("messages.list", { jid = jid, limit = S.opts.page_size, before = msgs[1].ts }, function(err, older)
    if err or not older or #older == 0 then
      notify("no older messages")
      return
    end
    for i = #older, 1, -1 do
      table.insert(msgs, 1, older[i])
    end
    local before = vim.api.nvim_buf_line_count(S.bufs.chat)
    chat.render()
    if S.win_valid("chat") then
      local after = vim.api.nvim_buf_line_count(S.bufs.chat)
      vim.api.nvim_win_set_cursor(S.wins.chat, { math.max(1, after - before), 0 })
    end
  end)
end

-- Actions ------------------------------------------------------------------

function M.send_compose(jid)
  jid = jid or S.current
  if not jid then
    notify("no chat open", vim.log.levels.WARN)
    return
  end
  local draft = compose.draft(jid)
  if draft.sending then
    notify("this draft is already sending", vim.log.levels.WARN)
    return
  end
  local text = compose.text(jid)
  local buf = draft.buf
  if text == "" then
    vim.bo[buf].modified = false
    return
  end
  local body, mentions = compose.mentions(jid, text)
  local params = { jid = jid, text = body }
  if #mentions > 0 then
    params.mentions = mentions
  end
  local reply = draft.reply_to
  if reply then
    params.reply_to = reply.id
  end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  draft.sending = true
  client.request("message.send", params, function(err, sent)
    draft.sending = false
    if err then
      notify("send failed: " .. err, vim.log.levels.ERROR)
      return
    end
    -- Clear only the draft that was sent, and only if it has not been edited
    -- while awaiting the response. Other chats have independent buffers.
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_changedtick(buf) == tick then
      compose.clear(jid)
      if draft.reply_to == reply then draft.reply_to = nil end
    end
    if S.current == jid then compose.update_winbar() end
    if S.messages[sent.chat_jid] then
      table.insert(S.messages[sent.chat_jid], sent)
    end
    -- Replying moves the cursor up to the quoted message, so following only
    -- from the bottom would leave the sent message out of view.
    chat.render({ bottom = S.current == jid })
    M.refresh_chats()
  end)
end

function M.reply_to(m)
  if not m or not S.current or m.chat_jid ~= S.current then
    return
  end
  compose.draft().reply_to = m
  compose.update_winbar()
  M.focus_compose()
end

function M.cancel_reply()
  local draft = compose.draft()
  if draft then draft.reply_to = nil end
  compose.update_winbar()
end

-- Who reacted with what, "👍 Ada, You · ❤️ Bram", for the prompt.
local function reaction_summary(m)
  local parts = {}
  for _, r in ipairs(m.reactions or {}) do
    local who = {}
    for _, name in ipairs(r.who or {}) do
      who[#who + 1] = name == "me" and "You" or display.name(name)
    end
    parts[#parts + 1] = display.fit(display.single_line(r.emoji), 4) .. " " .. table.concat(who, ", ")
  end
  return table.concat(parts, " · ")
end

-- r: react to a message. The prompt says who has reacted already. With a
-- reaction of our own, an empty answer takes it back, as tapping it does on
-- the phone; without one, it sends the default.
function M.react_to(m)
  if not m then
    return
  end
  local mine
  for _, r in ipairs(m.reactions or {}) do
    if r.mine then
      mine = r.emoji
    end
  end
  local summary = reaction_summary(m)
  local ask = mine and ("Reaction (empty removes " .. mine .. "): ")
    or ("Reaction (empty = " .. S.opts.default_reaction .. "): ")
  vim.ui.input({ prompt = (summary ~= "" and (summary .. " │ ") or "") .. ask }, function(emoji)
    if emoji == nil then
      return
    end
    emoji = vim.trim(emoji)
    if emoji == "" and not mine then
      emoji = S.opts.default_reaction
    end
    client.request("message.react", { jid = m.chat_jid, id = m.id, emoji = emoji }, function(err, reactions)
      if err then
        notify("reaction failed: " .. err, vim.log.levels.ERROR)
        return
      end
      m.reactions = reactions
      if S.current == m.chat_jid then
        chat.render()
      end
    end)
  end)
end

local function fetch_media(m, then_do)
  if not m or not m.media_type or m.media_type == "" then
    return
  end
  notify((m.cached and "fetching " or "downloading ") .. m.media_type .. "…")
  client.request("media.download", { jid = m.chat_jid, id = m.id }, function(err, res)
    if err then
      notify("download failed: " .. err, vim.log.levels.ERROR)
      return
    end
    notify("saved to " .. res.path)
    m.path = res.path
    if not m.cached then
      m.cached = true
      if S.current == m.chat_jid then
        chat.render()
      end
    end
    if then_do then
      then_do(res.path)
    end
  end)
end

local function confirm_open(path)
  local choice = vim.fn.confirm("Open attachment in its default application?\n" .. path, "&Open\n&Cancel", 2)
  if choice == 1 then
    vim.ui.open(path)
  end
end

-- The text as it was written, in logical order: the pane holds
-- right-to-left text in display order, so a plain yank of it is reversed.
function M.copy_message(m)
  if not m then
    return notify("no message under the cursor")
  end
  if (m.text or "") == "" then
    return notify("this message has no text to copy")
  end
  vim.fn.setreg("+", m.text)
  vim.fn.setreg('"', m.text)
  notify("copied the message")
end

local function copy_path(path)
  vim.fn.setreg("+", path)
  vim.fn.setreg('"', path)
  notify("copied " .. path)
end

function M.download_media(m)
  fetch_media(m)
end

function M.open_media(m)
  if not m then
    return
  end
  if m.path then
    confirm_open(m.path)
  else
    fetch_media(m, confirm_open)
  end
end

-- Zoom: the picture takes over the chat pane, like help does, so nothing
-- is drawn twice. q, <Esc> or <CR> bring the conversation back.
function M.view_image(m)
  if not (m and m.path) or not S.win_valid("chat") then
    return
  end
  S.help = false
  S.view = m
  vim.api.nvim_set_current_win(S.wins.chat)
  chat.render()
end

function M.close_view()
  local m = S.view
  S.view = nil
  chat.render()
  local images = require("whatsapp.ui.images")
  images.release_full(m)
  images.repaint()
end

-- g? from any pane: the cheatsheet takes over the chat pane and focus
-- moves there so q closes it; closing returns focus to where you were.
function M.toggle_help()
  if S.help then
    S.help = false
    chat.render()
    if S.help_return and vim.api.nvim_win_is_valid(S.help_return) then
      vim.api.nvim_set_current_win(S.help_return)
    end
    S.help_return = nil
    require("whatsapp.ui.images").repaint()
    return
  end
  if not S.win_valid("chat") then
    return
  end
  S.help_return = vim.api.nvim_get_current_win()
  S.help = true
  S.view = nil
  vim.api.nvim_set_current_win(S.wins.chat)
  chat.render()
end

-- ]m / [m from any pane: focus the chat and move to the attachment. The
-- compose pane counts as the slot after the last one, so ]m past the end
-- returns you to writing and [m from compose lands on the newest media.
function M.next_media(dir)
  if not S.win_valid("chat") then
    return
  end
  local from_compose = S.win_valid("compose") and vim.api.nvim_get_current_win() == S.wins.compose
  vim.api.nvim_set_current_win(S.wins.chat)
  if chat.next_media(dir, from_compose) then
    return
  end
  if dir > 0 and S.win_valid("compose") then
    vim.api.nvim_set_current_win(S.wins.compose)
    if not from_compose then
      return
    end
  end
  notify("no more media")
end

-- <CR> on media: one menu, so the only thing to learn is that <CR> acts on
-- the attachment. The target is the media under the cursor, else the
-- newest in the chat.
function M.media_menu(m)
  if not m then
    return
  end
  local items = {}
  local images = require("whatsapp.ui.images")
  -- Zoom first, so <CR><CR> on a picture is the quick look.
  if images.drawable(m) and images.mode() == "kitty" then
    items[#items + 1] = { "View", function()
      if m.path then
        M.view_image(m)
      else
        fetch_media(m, function() M.view_image(m) end)
      end
    end }
  end
  if not m.cached then
    items[#items + 1] = { "Download", function() fetch_media(m) end }
  end
  items[#items + 1] = { "Open  gx", function() M.open_media(m) end }
  items[#items + 1] = { "Copy path", function()
    if m.path then
      copy_path(m.path)
    else
      fetch_media(m, copy_path)
    end
  end }
  -- Navigation lives in the menu too, so the first <CR> teaches ]m [m.
  if chat.media_count() > 1 then
    items[#items + 1] = { "Next media  ]m", function() M.next_media(1) end }
    items[#items + 1] = { "Previous media  [m", function() M.next_media(-1) end }
  end
  vim.ui.select(items, {
    prompt = (m.media_type or "media") .. (m.filename and m.filename ~= "" and (" " .. m.filename) or ""),
    format_item = function(item) return item[1] end,
  }, function(item)
    if item then
      item[2]()
    end
  end)
end

function M.focus_compose()
  M.ensure_compose()
  if not S.win_valid("compose") then
    return
  end
  vim.api.nvim_set_current_win(S.wins.compose)
  vim.cmd("startinsert")
end

-- Layout -------------------------------------------------------------------

-- Window-local options for each pane. Applied when the pane is created and
-- again after the events user configs commonly hook to toggle number
-- options (window switch, insert mode, terminal focus). Plugin autocmds are
-- defined after the user's, so they run last and win.
local common = { number = false, relativenumber = false, signcolumn = "no", foldcolumn = "0" }
local WIN_OPTS = {
  list = vim.tbl_extend("force", common, { cursorline = true, wrap = false, winfixwidth = true }),
  chat = vim.tbl_extend("force", common, { wrap = true, linebreak = true, cursorline = false }),
  compose = vim.tbl_extend("force", common, { winfixheight = true }),
}

local function apply_win_opts(name)
  if not S.win_valid(name) then
    return
  end
  for k, v in pairs(WIN_OPTS[name]) do
    S.set_win_opt(name, k, v)
  end
  -- A wrapped QR code cannot be scanned; let it run off the edge instead.
  if name == "chat" and S.qr then
    S.set_win_opt("chat", "wrap", false)
  end
end

-- <C-^> in a pane leaves for the buffer the view replaced, not for another
-- chat's draft or a neighbouring pane.
local function set_alternate(name)
  local prev = S.prev_buf
  if prev and vim.api.nvim_buf_is_valid(prev) and S.win_valid(name) then
    vim.api.nvim_win_call(S.wins[name], function()
      pcall(vim.fn.setreg, "#", prev)
    end)
  end
end

-- The compose pane only exists once a chat is open; nothing to write to
-- before that.
function M.ensure_compose()
  if not S.current or not S.win_valid("chat") then
    return
  end
  local buf = compose.ensure_buf()
  local reuse = S.win_valid("compose")
  S.bufs.compose = buf
  if reuse then
    vim.api.nvim_win_set_buf(S.wins.compose, buf)
  else
    S.wins.compose = vim.api.nvim_open_win(buf, false, {
      split = "below",
      win = S.wins.chat,
      height = S.opts.compose_height,
    })
  end
  apply_win_opts("compose")
  set_alternate("compose")
  compose.update_direction()
  compose.update_winbar()
end

local LAYOUT_GROUP = "WhatsAppLayout"
local resize_timer

local function drop_layout_autocmds()
  pcall(vim.api.nvim_del_augroup_by_name, LAYOUT_GROUP)
  if resize_timer then
    resize_timer:stop()
    resize_timer:close()
    resize_timer = nil
  end
end

-- Bring the tab up to date when it is back on screen: renders and list
-- refreshes were skipped while it was hidden, and the terminal may be a
-- new one that holds none of the pictures.
local function catch_up(focus)
  local images = require("whatsapp.ui.images")
  if images.client_changed() then
    images.forget_sent()
    S.stale.chat = true
  end
  if focus and S.current then
    set_presence(true)
  end
  if S.unseen and S.unseen == S.current and S.focused then
    S.unseen = nil
    local c = S.chat_by_jid[S.current]
    if S.opts.mark_read_on_view then
      -- The list may not have caught up with the unread count yet, so
      -- unseen decides, not c.unread.
      if c then
        c.unread = 0
      end
      client.request("chat.read", { jid = S.current }, function()
        M.refresh_chats_soon()
      end)
    end
  end
  if S.stale.chats then
    M.refresh_chats()
  end
  if (focus and S.current) or S.stale.chat then
    chat.render()
  end
  if S.stale.list then
    list.render()
  end
end

-- Set while the plugin itself rearranges windows, so the buffer watcher
-- does not take its own changes for the user's.
local arranging = false

-- Run fn with the watcher quiet and without 'equalalways', which would
-- resize the user's other splits each time a pane opens or closes.
local function arrange(fn)
  local was, ea = arranging, vim.o.equalalways
  arranging = true
  vim.o.equalalways = false
  local ok, err = pcall(fn)
  if ea and not vim.o.equalalways then
    -- Turning it back on makes every split equal at once; undo that.
    local sizes = vim.fn.winrestcmd()
    vim.o.equalalways = true
    vim.cmd(sizes)
  end
  arranging = was
  if not ok then
    error(err, 0)
  end
end

local function is_own_buf(buf)
  return buf == S.bufs.chat or buf == S.bufs.list or vim.bo[buf].filetype == "whatsapp-compose"
end

local function ensure_list()
  if S.win_valid("list") then
    return
  end
  local buf = list.ensure_buf()
  S.wins.list = vim.api.nvim_open_win(buf, false, {
    split = "left",
    win = S.wins.chat,
    -- In a narrow split the conversation keeps most of the room.
    width = math.min(S.opts.list_width, math.floor(vim.api.nvim_win_get_width(S.wins.chat) * 0.4)),
  })
  apply_win_opts("list")
  set_alternate("list")
end

-- Build the panes around win, which becomes the chat pane.
local function build_layout(win)
  local prev = vim.api.nvim_win_get_buf(win)
  S.wins.chat = win
  S.tab = vim.api.nvim_win_get_tabpage(win)
  if prev ~= chat.ensure_buf() then
    vim.api.nvim_win_set_buf(win, S.bufs.chat)
  else
    -- The user switched to the buffer themselves.
    prev = vim.api.nvim_win_call(win, function() return vim.fn.bufnr("#") end)
  end
  if prev > 0 and vim.api.nvim_buf_is_valid(prev) and not is_own_buf(prev) then
    S.prev_buf = prev
  end
  vim.bo[S.bufs.chat].buflisted = true
  apply_win_opts("chat")
  set_alternate("chat")
  ensure_list()

  require("whatsapp.ui.images").client_changed()
  -- One group, cleared on every build: the layout is rebuilt on each open,
  -- and without it every open added another copy of each handler.
  local group = vim.api.nvim_create_augroup(LAYOUT_GROUP, { clear = true })
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = group,
    callback = function()
      -- The pattern only matches the first window that scrolled, so check
      -- the event's window list instead.
      if S.win_valid("chat") and vim.v.event[tostring(S.wins.chat)] then
        require("whatsapp.ui.images").send_visible()
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "WinEnter", "InsertEnter", "InsertLeave", "FocusGained", "FocusLost" }, {
    group = group,
    callback = function(ev)
      if ev.event == "FocusLost" then
        S.focused = false
        set_presence(false)
      elseif ev.event == "FocusGained" then
        S.focused = true
      end
      -- In tmux, focus fires on every pane switch; the work below only
      -- matters when the WhatsApp tab is on screen, and TabEnter catches up.
      if not S.visible() then
        return
      end
      local w = vim.api.nvim_get_current_win()
      for name, win in pairs(S.wins) do
        if win == w then
          apply_win_opts(name)
        end
      end
      if ev.event == "FocusGained" then
        catch_up(true)
      end
    end,
  })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = group,
    callback = function()
      if S.visible() then
        catch_up(false)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
    group = group,
    callback = function()
      if not S.visible() then
        S.stale.chat, S.stale.list = true, true
        return
      end
      -- Dragging a split or resizing the terminal fires a burst of these;
      -- one render at the end is enough.
      resize_timer = resize_timer or vim.uv.new_timer()
      resize_timer:start(50, 0, vim.schedule_wrap(function()
        if S.visible() then
          chat.render()
          list.render()
          compose.update_winbar()
        end
      end))
    end,
  })
  M.ensure_compose()
  local view = S.chat_view
  S.chat_view = nil
  if view and view.jid == S.current then
    vim.api.nvim_win_call(win, function() vim.fn.winrestview(view) end)
  else
    view = nil
  end
  list.render()
  chat.render()
  -- Back where the user had scrolled to, unless that was the bottom, which
  -- the render follows.
  if view and not view.bottom then
    vim.api.nvim_win_call(win, function() vim.fn.winrestview(view) end)
  end
  local focus = S.pane and S.win_valid(S.pane) and S.pane or "list"
  S.pane = nil
  if S.visible() then
    vim.api.nvim_set_current_win(S.wins[focus])
    catch_up(true)
  end
end

-- Remember how far the conversation was scrolled before its window goes.
local function save_view()
  if not S.win_valid("chat") or S.help or S.view or S.qr then
    return
  end
  local view = vim.api.nvim_win_call(S.wins.chat, vim.fn.winsaveview)
  view.jid = S.current
  view.bottom = view.lnum >= vim.api.nvim_buf_line_count(S.bufs.chat) - 1
  S.chat_view = view
end

-- The view is off screen from here on: the contact sees you offline and
-- nothing that arrives counts as read.
local function leave_screen()
  dismiss_help()
  S.view = nil
  stop_typing()
  set_presence(false)
  S.reset_layout()
  S.stale.chat, S.stale.list = true, true
  drop_layout_autocmds()
end

-- Close every pane but keep, which takes over their space. With no keep,
-- close them all; the last window Neovim has cannot close, so that one goes
-- back to the buffer the view replaced.
local function close_panes(keep)
  local width, height = 0, 0
  for name, win in pairs(S.wins) do
    if vim.api.nvim_win_is_valid(win) then
      if name ~= "compose" then
        width = width + vim.api.nvim_win_get_width(win) + (width > 0 and 1 or 0)
      end
      if name ~= "list" then
        height = height + vim.api.nvim_win_get_height(win) + (height > 0 and 1 or 0)
      end
    end
  end
  for _, win in pairs(S.wins) do
    if win ~= keep and vim.api.nvim_win_is_valid(win) and not pcall(vim.api.nvim_win_close, win, true) then
      keep = win
      M.show_previous(win)
    end
  end
  if keep and vim.api.nvim_win_is_valid(keep) then
    for _, opt in ipairs({ "winfixwidth", "winfixheight" }) do
      vim.api.nvim_set_option_value(opt, false, { win = keep, scope = "local" })
    end
    vim.api.nvim_win_set_width(keep, width)
    vim.api.nvim_win_set_height(keep, height)
  end
end

-- Put the buffer the view replaced back in win, or an empty one when it is
-- gone.
function M.show_previous(win)
  local prev = S.prev_buf
  if not (prev and vim.api.nvim_buf_is_valid(prev)) then
    prev = nil
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.bo[b].buflisted and not is_own_buf(b) then
        prev = b
        break
      end
    end
  end
  vim.api.nvim_win_set_buf(win, prev or vim.api.nvim_create_buf(true, false))
end

-- A window the panes can be built around: the current one unless it is a
-- float or tied to its buffer, such as a file tree or the quickfix list.
local function usable_win()
  local function usable(win)
    return vim.api.nvim_win_get_config(win).relative == ""
      and not vim.wo[win].winfixbuf
      and not vim.tbl_contains({ "quickfix", "prompt", "nofile", "help" }, vim.bo[vim.api.nvim_win_get_buf(win)].buftype)
  end
  local cur = vim.api.nvim_get_current_win()
  if usable(cur) then
    return cur
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if usable(win) then
      return win
    end
  end
  -- A start screen is the only window and is there to be replaced.
  if #vim.api.nvim_tabpage_list_wins(0) == 1 and not vim.wo[cur].winfixbuf then
    return cur
  end
  vim.cmd("tabnew")
  vim.t.whatsapp = true
  return vim.api.nvim_get_current_win()
end

-- Make the windows agree with the buffers the user put in them. A foreign
-- buffer in a pane means they switched away: it takes the whole view's
-- space. The WhatsApp buffer in another window means they switched back.
local function reconcile()
  if arranging or not S.opts then
    return
  end
  for name, win in pairs(S.wins) do
    if vim.api.nvim_win_is_valid(win) then
      local buf = vim.api.nvim_win_get_buf(win)
      if buf ~= S.bufs[name] and is_own_buf(buf) then
        -- One pane's buffer in another pane, as :bprevious can do.
        arrange(function()
          if name == "chat" or vim.api.nvim_buf_is_valid(S.bufs[name] or -1) then
            vim.api.nvim_win_set_buf(win, S.bufs[name])
            set_alternate(name)
          end
        end)
      elseif buf ~= S.bufs[name] then
        arrange(function()
          save_view()
          S.pane = name
          close_panes(win)
          if vim.api.nvim_buf_is_valid(S.bufs.chat) and vim.bo[S.bufs.chat].buflisted then
            vim.api.nvim_win_call(win, function() pcall(vim.fn.setreg, "#", S.bufs.chat) end)
          end
          leave_screen()
        end)
        return
      end
    end
  end
  if S.wins.chat and not vim.api.nvim_win_is_valid(S.wins.chat) then
    -- The chat window was closed, with :q, :bdelete or its tab.
    arrange(function()
      close_panes()
      leave_screen()
    end)
    return
  end

  local win = vim.api.nvim_get_current_win()
  local here = vim.api.nvim_win_get_buf(win) == S.bufs.chat
  if not here then
    vim.w[win].whatsapp_split = nil
  elseif win ~= S.wins.chat and not vim.w[win].whatsapp_split
    and vim.api.nvim_win_get_config(win).relative == "" and M.start_bridge() then
    arrange(function()
      if S.layout_valid() then
        save_view()
        close_panes()
        S.reset_layout()
      end
      build_layout(win)
    end)
    M.refresh_chats()
  end
end

local function watch_buffers()
  local group = vim.api.nvim_create_augroup("WhatsAppBuffers", { clear = true })
  local pending_check = false
  vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter", "WinClosed", "TabClosed" }, {
    group = group,
    callback = function()
      if arranging or pending_check then
        return
      end
      -- Windows cannot be closed from inside these events.
      pending_check = true
      vim.schedule(function()
        pending_check = false
        reconcile()
      end)
    end,
  })
  vim.api.nvim_create_autocmd("BufLeave", {
    group = group,
    callback = function(ev)
      if not arranging and ev.buf == S.bufs.chat and vim.api.nvim_get_current_win() == S.wins.chat then
        save_view()
      end
    end,
  })
  -- :split in the chat pane makes a second look at the same conversation,
  -- not a request to move the view there.
  vim.api.nvim_create_autocmd("WinNew", {
    group = group,
    callback = function()
      if not arranging and S.layout_valid() and vim.api.nvim_get_current_buf() == S.bufs.chat then
        vim.w.whatsapp_split = true
      end
    end,
  })
end

-- Start the bridge unless it runs. False when it cannot.
function M.start_bridge()
  if not client.running() then
    wire_events()
    -- Fresh bridge, fresh status: a stale "connected" would skip the
    -- connecting splash.
    S.status = { paired = nil, connected = false }
    S.out_of_sync = {}
    S.synced = false
    S.sync = nil
    if not client.start(S.opts.bin, S.opts.store, S.opts.fixture) then
      return false
    end
  end
  return true
end

local function in_pane()
  local cur = vim.api.nvim_get_current_win()
  for name, win in pairs(S.wins) do
    if win == cur and S.win_valid(name) then
      return true
    end
  end
  return false
end

function M.open()
  if not M.start_bridge() then
    return
  end
  compose.load()
  -- A switch made just now may not have been noticed yet.
  reconcile()
  arrange(function()
    if S.layout_valid() then
      vim.api.nvim_set_current_tabpage(S.tab)
      ensure_list()
      if not in_pane() then
        vim.api.nvim_set_current_win(S.wins.list)
      end
      list.render()
      return
    end
    if S.opts.open == "tab" then
      -- A split of the current window rather than :tabnew, which would
      -- leave an empty buffer behind.
      vim.cmd("tab split")
      vim.t.whatsapp = true
      build_layout(vim.api.nvim_get_current_win())
    else
      build_layout(usable_win())
    end
  end)
  M.refresh_chats()
end

function M.toggle()
  if S.visible() then
    M.close()
  else
    M.open()
  end
end

-- Close the view. Its window goes back to the buffer that was there; a tab
-- the plugin opened closes, unless the user has put other windows in it.
function M.close()
  reconcile()
  arrange(function()
    save_view()
    if S.layout_valid() then
      local tab, panes, others = S.tab, vim.tbl_values(S.wins), false
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if not vim.tbl_contains(panes, win) and vim.api.nvim_win_get_config(win).relative == "" then
          others = true
        end
      end
      local own = vim.F.npcall(vim.api.nvim_tabpage_get_var, tab, "whatsapp")
      if own and (others or #vim.api.nvim_list_tabpages() > 1) then
        close_panes()
      else
        local win = S.wins.chat
        local focused = in_pane()
        M.show_previous(win)
        close_panes(win)
        if focused then
          vim.api.nvim_set_current_win(win)
        end
      end
    end
    leave_screen()
    S.pane = nil
  end)
  require("whatsapp.ui.images").reset()
  -- Closed, not switched away from: :bnext should not bring it back.
  if S.bufs.chat and vim.api.nvim_buf_is_valid(S.bufs.chat) then
    vim.bo[S.bufs.chat].buflisted = false
  end
end

function M.stop()
  M.close()
  S.available = false
  client.stop()
  notify("bridge stopped")
end

-- The QR code renders in the chat pane, so pairing opens the view first.
function M.pair()
  M.open()
  if not client.running() then
    return
  end
  dismiss_help()
  S.pairing = true
  chat.render()
  client.request("pair.start", nil, function(err)
    if err then
      S.pairing = false
      chat.render()
      notify(err, vim.log.levels.WARN)
    end
  end)
end

-- Unlink this device from the phone and forget the local session. Stops the
-- bridge so the next :WhatsApp login starts with a clean device store.
function M.logout()
  if not client.running() then
    notify("bridge not running")
    return
  end
  client.request("logout", nil, function(err)
    M.close()
    client.stop()
    if err then
      notify(err, vim.log.levels.WARN)
    end
    notify("logged out, run :WhatsApp login to link again")
  end)
end

-- What g/ offers, as the phone's search bar does: every chat first, in
-- list order (drafts, then the newest), archived ones too, then contacts
-- with no chat yet, by name. query, when given, keeps only names and
-- numbers containing it. Contacts the phone only knows by a linked-device
-- id (lid) are left out: a message to a lid starts a chat the phone files
-- apart.
function M.find_items(contacts, chats, query)
  local needle = query and query ~= "" and query:lower() or nil
  local function wanted(name, jid)
    return not needle or name:lower():find(needle, 1, true) ~= nil or jid:find(needle, 1, true) ~= nil
  end
  local items, seen = {}, {}
  for _, c in ipairs(chats or {}) do
    seen[c.jid] = true
    local name = S.chat_name(c.jid)
    if wanted(name, c.jid) then
      items[#items + 1] = {
        jid = c.jid,
        name = name,
        phone = not c.is_group and c.jid:match("^(%d+)@s%.whatsapp%.net$") or nil,
        group = c.is_group,
        archived = c.archived,
        draft = c.draft,
      }
    end
  end
  local fresh = {}
  for _, c in ipairs(contacts or {}) do
    if type(c.jid) == "string" and c.jid:match("@s%.whatsapp%.net$") and not seen[c.jid] then
      seen[c.jid] = true
      local name = display.name(c.name or "")
      name = name ~= "" and name or ("+" .. (c.phone or ""))
      if wanted(name, c.jid) then
        fresh[#fresh + 1] = { jid = c.jid, name = name, phone = c.phone, new = true }
      end
    end
  end
  table.sort(fresh, function(a, b)
    local na, nb = a.name:lower(), b.name:lower()
    if na ~= nb then
      return na < nb
    end
    return a.jid < b.jid
  end)
  return vim.list_extend(items, fresh)
end

-- Open what the search found. A contact with no chat has nothing to read
-- yet, so writing starts straight away; it only joins the list once there
-- is a draft or a message, so backing out leaves nothing behind. An
-- existing chat opens for reading, as <CR> does.
function M.open_found(item)
  if item.new then
    compose.draft(item.jid).name = item.name
    M.open_chat(item.jid)
    M.focus_compose()
    return
  end
  M.open_chat(item.jid)
  if S.win_valid("chat") then
    vim.api.nvim_set_current_win(S.wins.chat)
  end
end

-- g/ (no query) or :WhatsApp <name>: search chats and contacts in the chat
-- list, as the phone's search bar does. A name that matches one chat or
-- contact opens it straight away; otherwise the search opens prefilled.
function M.find(query)
  if not client.running() then
    notify("not running, run :WhatsApp", vim.log.levels.WARN)
    return
  end
  if not query or query == "" then
    return list.search("")
  end
  -- Fresh chats as well as contacts: right after :WhatsApp the list may
  -- not have arrived yet.
  client.request("chats.list", nil, function(cerr, chats)
    if not cerr and chats then
      S.set_chats(chats)
    end
    client.request("contacts.search", { query = "" }, function(err, contacts)
      local items = M.find_items(not err and contacts or {}, list.ordered_chats(), query)
      if #items == 1 then
        return M.open_found(items[1])
      end
      list.search(query, not err and contacts or nil)
    end)
  end)
end

function M.status()
  if not client.running() then
    notify("bridge not running")
    return
  end
  client.request("status", nil, function(err, st)
    if err then
      notify(err, vim.log.levels.ERROR)
      return
    end
    notify(vim.inspect(st))
  end)
end

function M.open_by_name(name)
  M.open()
  M.find(name)
end

function M.setup(opts)
  S.opts = vim.tbl_deep_extend("force", defaults, opts or {})
  S.opts.bin = S.opts.bin or (plugin_root() .. "/bin/wa-bridge")
  bidi.enabled = S.opts.bidi ~= false
  require("whatsapp.ui.search").setup()
  watch_buffers()
  define_highlights()
  vim.api.nvim_create_autocmd("ColorScheme", { callback = define_highlights })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    callback = function()
      compose.save()
      client.stop()
    end,
  })
end

return M
