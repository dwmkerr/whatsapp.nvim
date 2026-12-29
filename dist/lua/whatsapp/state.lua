-- Shared mutable state for the open WhatsApp session. One tab, one chat.
local text = require("whatsapp.text")
local bidi = require("whatsapp.bidi")
local M = {
  opts = nil,
  chats = {},        -- array of chat rows from the bridge, newest first
  chat_by_jid = {},
  filter = "all",    -- chat list filter: all, unread, groups or archived
  current = nil,     -- jid of the open conversation
  messages = {},     -- jid -> array of messages, oldest first
  drafts = {},      -- jid -> compose buffer, unsent text and when it changed, reply, pending send
  tab = nil,         -- tab page that holds the panes
  prev_buf = nil,    -- buffer the view replaced, shown again when it closes
  pane = nil,        -- pane that had focus when the view was switched away
  wins = { list = nil, chat = nil, compose = nil },
  bufs = { list = nil, chat = nil, compose = nil },
  status = { paired = nil, connected = false }, -- paired unknown until "ready"
  fatal = nil, -- why the bridge refused to start, shown on the splash
  replaced = false, -- another client took the session; no reconnect is coming
  synced = false,    -- offline sync finished for this bridge run
  sync = nil,        -- last sync.progress payload while history loads
  just_paired = false,
  help = false,      -- g? cheatsheet shown in the chat pane
  help_return = nil, -- window to focus again when the cheatsheet closes
  view = nil,        -- image message shown alone in the chat pane (zoom)
  qr = nil,          -- pairing QR lines while a pair.start is waiting for a scan
  pairing = false,   -- pair.start sent, QR code not here yet
  typing = nil,      -- { jid, sender, who, media } while the other party types in the open chat
  available = false, -- bridge asked to show this device online
  focused = true,    -- terminal has focus; stays true in terminals that never report it
  unseen = nil,      -- open chat that got messages while off screen, read when it is back
  out_of_sync = {},  -- app state collections waiting on the phone's copy, name -> true
  stale = {},        -- panes ("chat", "list") and data ("chats") skipped while the tab was hidden
}

-- Percent done while the bridge replays missed messages or loads history,
-- nil when nothing is syncing or the bridge cannot say how far it is.
function M.sync_percent()
  local p = M.sync and M.sync.percent
  if p and p < 100 then
    return p
  end
  return nil
end

-- Columns available for text in a window, after number/sign columns the
-- user's config may force on.
-- Chats outside the archive. Counts leave archived chats out, as the phone's
-- do, so a muted-and-archived group never reads as dozens of unread.
function M.inbox()
  local out = {}
  for _, c in ipairs(M.chats) do
    if not c.archived then
      out[#out + 1] = c
    end
  end
  return out
end

function M.text_width(name, fallback)
  if not M.win_valid(name) then
    return fallback
  end
  local w = M.wins[name]
  local info = vim.fn.getwininfo(w)[1]
  return vim.api.nvim_win_get_width(w) - (info and info.textoff or 0)
end

-- What an out-of-sync app state collection stops syncing, in the user's
-- words. Only regular_low holds read marks; the rest hold pins, mutes,
-- contacts and the like.
function M.out_of_sync_label(name)
  if name == nil then
    if M.out_of_sync.regular_low then
      return "read marks"
    end
    return next(M.out_of_sync) and "chat settings" or nil
  end
  return name == "regular_low" and "read marks" or "chat settings"
end

function M.set_chats(chats)
  M.chats = chats
  M.chat_by_jid = {}
  for _, c in ipairs(chats) do
    M.chat_by_jid[c.jid] = c
  end
end

-- A chat started with o has no row from the bridge until its first
-- message; the draft carries the name picked for it until then.
function M.chat_name(jid)
  local c = M.chat_by_jid[jid]
  local d = M.drafts[jid]
  return text.name(c and c.name or (d and d.name) or jid)
end

-- Chat and sender names come from remote users. Anything placed in a
-- statusline-style option must have "%" doubled, else "%{...}" would evaluate.
function M.bar_text(value)
  return (text.single_line(value):gsub("%%", "%%%%"))
end

-- Name plus phone number for direct chats, so a stranger whose push name
-- matches a contact is still distinguishable.
function M.chat_title(jid)
  local c = M.chat_by_jid[jid]
  local name = M.chat_name(jid)
  local user = jid:match("^([^@]+)@s%.whatsapp%.net$")
  -- The name in display order on its own, so a number beside a Hebrew
  -- name does not join its run.
  local shown = bidi.visual(name)
  if not (c and c.is_group) and user and user ~= name then
    return shown .. "  +" .. user
  end
  return shown
end

-- The view stands or falls with the chat pane: its buffer is the one
-- people switch to and from.
function M.layout_valid()
  return M.win_valid("chat")
end

-- Whether the view is on screen. Renders and list refreshes wait for it:
-- nobody sees a hidden view, and bridge events keep coming while it is
-- closed, switched away from or in another tab.
function M.visible()
  return M.layout_valid() and vim.api.nvim_win_get_tabpage(M.wins.chat) == vim.api.nvim_get_current_tabpage()
end

-- A pane only counts while it shows its own buffer, so nothing meant for
-- WhatsApp lands in a file that was just opened in its window.
function M.win_valid(name)
  local w = M.wins[name]
  return w ~= nil and vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == M.bufs[name]
end

-- Window options for a pane, as :setlocal does, so they stay with the
-- pane's buffer and the window's own settings return with the next one.
function M.set_win_opt(name, opt, value)
  vim.api.nvim_set_option_value(opt, value, { win = M.wins[name], scope = "local" })
end

function M.reset_layout()
  M.tab = nil
  M.wins = { list = nil, chat = nil, compose = nil }
  -- Hidden buffers and per-chat drafts survive closing the tab.
end

return M
