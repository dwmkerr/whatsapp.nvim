local S = require("whatsapp.state")
local format = require("whatsapp.format")
local text = require("whatsapp.text")
local bidi = require("whatsapp.bidi")

local M = {}

function M.draft(jid)
  jid = jid or S.current
  if not jid then
    return nil
  end
  S.drafts[jid] = S.drafts[jid] or {}
  return S.drafts[jid]
end

local function is_group(jid)
  return jid:match("@g%.us$") ~= nil
end

-- Group members to mention, asked for once per draft. A failed request is
-- asked again the next time "@" is typed.
function M.load_members(jid)
  local draft = M.draft(jid)
  if not draft or draft.members or draft.loading_members or not is_group(jid) then
    return
  end
  draft.loading_members = true
  require("whatsapp.client").request("group.members", { jid = jid }, function(err, members)
    draft.loading_members = false
    if not err then
      draft.members = members
    end
  end)
end

-- omnifunc for the compose buffer: "@" and the start of a name complete to
-- a group member. Choosing one records who "@Name" means, for sending.
function M.omnifunc(findstart, base)
  local jid = vim.b.whatsapp_jid
  if findstart == 1 then
    local before = vim.api.nvim_get_current_line():sub(1, vim.fn.col(".") - 1)
    local at = before:match("()@[^@%s]*$")
    if not jid or not at or (at > 1 and not before:sub(at - 1, at - 1):match("[%s%(]")) then
      return -3
    end
    return at - 1
  end
  local draft = M.draft(jid)
  local query = base:sub(2):lower()
  local items = {}
  for _, m in ipairs(draft and draft.members or {}) do
    if query == "" or m.name:lower():find(query, 1, true) then
      items[#items + 1] = { word = "@" .. m.name, abbr = m.name, icase = 1, user_data = { whatsapp_mention = m.jid } }
    end
  end
  return items
end

-- The text to send, with each chosen "@Name" still in it swapped for the
-- "@<user>" WhatsApp expects, and the JIDs it mentions.
function M.mentions(jid, body)
  local draft = M.draft(jid)
  local chosen = draft and draft.mentions or {}
  local words = vim.tbl_keys(chosen)
  -- Longest first, so "@Ana Rita" is not taken for "@Ana" and " Rita".
  table.sort(words, function(a, b) return #a > #b end)
  local jids = {}
  for _, word in ipairs(words) do
    local user = chosen[word]:match("^([^@]+)@")
    local n
    body, n = body:gsub(vim.pesc(word) .. "%f[^%w]", (("@" .. user):gsub("%%", "%%%%")))
    if n > 0 then
      jids[#jids + 1] = chosen[word]
    end
  end
  return body, jids
end

-- Drafts on disk --------------------------------------------------------------

-- Beside the bridge's store, so a second account in another store keeps its
-- own drafts and logout (which wipes the store) takes them too. A synthetic
-- account never saves, so recordings start the same every time.
local function drafts_path()
  if not S.opts or S.opts.persist_drafts == false or S.opts.fixture then
    return nil
  end
  return S.opts.store .. "/drafts.json"
end

local loaded = false
local save_due = false

-- The unsent text of the draft for jid, from its buffer when there is one.
function M.draft_text(jid)
  local d = S.drafts[jid]
  if not d then
    return ""
  end
  if d.buf and vim.api.nvim_buf_is_valid(d.buf) then
    local lines = vim.api.nvim_buf_get_lines(d.buf, 0, -1, false)
    return vim.trim(table.concat(lines, "\n"))
  end
  return d.text or ""
end

function M.save()
  local path = drafts_path()
  if not path or not loaded then
    return
  end
  local out = {}
  for jid, d in pairs(S.drafts) do
    local t = M.draft_text(jid)
    if t ~= "" then
      -- Mentions too: without them a restored "@Name" would go out as plain
      -- text and the person would not be notified.
      out[jid] = { text = t, ts = d.ts, name = d.name, reply_to = d.reply_to, mentions = d.mentions }
    end
  end
  if next(out) == nil then
    os.remove(path)
    return
  end
  local ok, data = pcall(vim.json.encode, out)
  if not ok then
    return
  end
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p", 448)
  -- Written aside and renamed, so a crash mid-write never loses the last
  -- good copy. 0600: drafts are messages nobody has been sent yet.
  local tmp = path .. ".tmp"
  local fd = vim.uv.fs_open(tmp, "w", 384)
  if not fd then
    return
  end
  vim.uv.fs_write(fd, data)
  vim.uv.fs_close(fd)
  vim.uv.fs_rename(tmp, path)
end

-- Typing saves at most twice a second.
function M.save_soon()
  if save_due then
    return
  end
  save_due = true
  vim.defer_fn(function()
    save_due = false
    M.save()
  end, 500)
end

-- Drafts from the last session. Called once, before the list first renders,
-- so chats with a draft are at the top from the start.
function M.load()
  if loaded then
    return
  end
  loaded = true
  local path = drafts_path()
  local f = path and io.open(path, "r")
  if not f then
    return
  end
  local ok, saved = pcall(vim.json.decode, f:read("*a"), { luanil = { object = true, array = true } })
  f:close()
  if not ok or type(saved) ~= "table" then
    return
  end
  for jid, d in pairs(saved) do
    if type(jid) == "string" and type(d) == "table" and type(d.text) == "string" and d.text ~= "" then
      local draft = M.draft(jid)
      if not (draft.buf and vim.api.nvim_buf_is_valid(draft.buf)) then
        draft.text = d.text
        draft.ts = tonumber(d.ts) or os.time()
        draft.name = type(d.name) == "string" and d.name or nil
        draft.reply_to = type(d.reply_to) == "table" and d.reply_to or nil
        if type(d.mentions) == "table" then
          for word, who in pairs(d.mentions) do
            if type(word) == "string" and type(who) == "string" then
              draft.mentions = draft.mentions or {}
              draft.mentions[word] = who
            end
          end
        end
      end
    end
  end
end

-- Tests stand in for a restart by loading again.
function M._reload()
  loaded = false
  M.load()
end

-- Forget every draft, on disk too: the account they belong to is gone.
function M.forget()
  S.drafts = {}
  local path = drafts_path()
  if path then
    os.remove(path)
  end
end

local list_due = false

-- The chat list shows which chats hold a draft and puts them first, as
-- the phone does. Re-render once typing pauses rather than on every key.
local function changed(jid)
  if M.draft_text(jid) ~= "" then
    M.draft(jid).ts = os.time()
  end
  M.save_soon()
  if list_due then
    return
  end
  list_due = true
  vim.defer_fn(function()
    list_due = false
    require("whatsapp.ui.list").render()
  end, 300)
end

function M.ensure_buf(jid)
  jid = jid or S.current
  local draft = M.draft(jid)
  if not draft then return nil end
  if draft.buf and vim.api.nvim_buf_is_valid(draft.buf) then
    return draft.buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "wa://compose/" .. buf)
  -- acwrite makes :w fire BufWriteCmd instead of touching disk, so saving
  -- the buffer is the send action.
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "whatsapp-compose"
  draft.buf = buf
  vim.b[buf].whatsapp_jid = jid
  if draft.text and draft.text ~= "" then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(draft.text, "\n"))
    vim.bo[buf].modified = false
  end
  draft.text = nil
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    buffer = buf,
    callback = function() changed(jid) end,
  })

  local wa = require("whatsapp")
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      wa.send_compose(jid)
    end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP", "BufWinEnter" }, {
    buffer = buf,
    callback = M.update_direction,
  })
  if is_group(jid) then
    vim.bo[buf].omnifunc = "v:lua.require'whatsapp.ui.compose'.omnifunc"
    -- As on the phone, "@" lists everyone and typing narrows the list; with
    -- Neovim's default completeopt the first member would be inserted at
    -- once, and "@Ha" would become "@Ada FenwickHa".
    vim.bo[buf].completeopt = "menu,menuone,noselect"
    M.load_members(jid)
    -- omnifunc decides whether this "@" starts a mention, not the mapping:
    -- with typeahead, as in a paste, the text before it is not in the buffer
    -- yet. Inside a word, as in an email address, it completes nothing.
    vim.keymap.set("i", "@", function()
      M.load_members(jid)
      return "@<C-x><C-o>"
    end, { buffer = buf, expr = true, desc = "Mention someone" })
    vim.api.nvim_create_autocmd("CompleteDone", {
      buffer = buf,
      callback = function()
        local item = vim.v.completed_item
        local data = type(item) == "table" and item.user_data
        if type(data) == "table" and data.whatsapp_mention then
          draft.mentions = draft.mentions or {}
          draft.mentions[item.word] = data.whatsapp_mention
        end
      end,
    })
  end
  vim.keymap.set("n", "q", wa.cancel_reply, { buffer = buf, silent = true, desc = "Cancel reply" })
  vim.keymap.set("n", "g?", wa.toggle_help, { buffer = buf, silent = true, desc = "All keys" })
  vim.keymap.set("n", "<Tab>", function() wa.focus_next(1) end, { buffer = buf, silent = true, desc = "Next pane" })
  vim.keymap.set("n", "<S-Tab>", function() wa.focus_next(-1) end, { buffer = buf, silent = true, desc = "Previous pane" })
  -- Media keys work from here too; in normal mode <CR> and gx have no other
  -- job in a compose buffer, and the chat pane is the obvious target.
  local chat = require("whatsapp.ui.chat")
  vim.keymap.set("n", "<CR>", function() wa.media_menu(chat.media_target()) end, { buffer = buf, silent = true, desc = "Media menu" })
  vim.keymap.set("n", "gx", function() wa.open_media(chat.media_target()) end, { buffer = buf, silent = true, desc = "Open media" })
  vim.keymap.set("n", "]m", function() wa.next_media(1) end, { buffer = buf, silent = true, desc = "Next media" })
  vim.keymap.set("n", "[m", function() wa.next_media(-1) end, { buffer = buf, silent = true, desc = "Previous media" })
  -- g/ has no meaning of its own in Vim, so it finds a chat from here too.
  vim.keymap.set("n", "g/", function() wa.find() end, { buffer = buf, silent = true, desc = "Find a chat or contact" })
  return buf
end

-- A draft that starts in Hebrew or Arabic is written right to left, as the
-- phone does, with Vim's own 'rightleft'. Vim mirrors the whole line, so
-- English words and numbers inside such a draft show reversed while
-- typing; the message is stored and sent in logical order either way.
function M.update_direction()
  if not S.win_valid("compose") then
    return
  end
  local win = S.wins.compose
  local buf = vim.api.nvim_win_get_buf(win)
  local rtl = false
  if bidi.enabled then
    rtl = bidi.direction(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")) == "R"
  end
  if vim.wo[win].rightleft ~= rtl then
    S.set_win_opt("compose", "rightleft", rtl)
  end
end

function M.text(jid)
  local buf = M.ensure_buf(jid)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  while #lines > 0 and lines[#lines]:match("^%s*$") do
    table.remove(lines)
  end
  return table.concat(lines, "\n")
end

function M.clear(jid)
  local buf = M.ensure_buf(jid)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
  vim.bo[buf].modified = false
  M.update_direction()
  M.draft(jid).mentions = nil
  M.draft(jid).ts = nil
  M.save()
  -- The chat drops back to its place now, not when the chat list next
  -- arrives from the bridge.
  require("whatsapp.ui.list").render()
end

-- Cut s to at most width display cells, marking the cut with an ellipsis.
local function clip(s, width)
  if vim.fn.strdisplaywidth(s) <= width then
    return s
  end
  return text.fit(s, math.max(0, width - 1)) .. "…"
end

-- The recipient by name; the number only when there is no name, since the
-- chat pane's winbar already shows it.
local function recipient(jid)
  local name = S.chat_name(jid)
  local user = jid:match("^([^@]+)@s%.whatsapp%.net$")
  if user and name == user then
    return "+" .. user
  end
  return name
end

-- One line: what this message is (to whom, or what it replies to) on the
-- left, keys pinned right. Replying replaces the recipient, which the chat
-- pane already names, so the quote gets the room. The left side is cut to
-- fit; Neovim would otherwise cut the whole bar from the left.
function M.update_winbar()
  if not S.win_valid("compose") then
    return
  end
  local draft = M.draft()
  local reply = draft and draft.reply_to
  local keys = { { ":w", "send" }, { "g?", "help" } }
  if reply then
    table.insert(keys, 1, { "q", "cancel" })
  end
  local right, plain = {}, {}
  for _, k in ipairs(keys) do
    right[#right + 1] = "%#Special#" .. k[1] .. "%#Comment# " .. k[2]
    plain[#plain + 1] = k[1] .. " " .. k[2]
  end
  local room = vim.api.nvim_win_get_width(S.wins.compose) - vim.fn.strdisplaywidth(table.concat(plain, "  ")) - 4
  -- The last part is cut to fit in logical order, so the end of the text
  -- is what goes, then each part is put in display order on its own.
  local head, tail
  if reply then
    local who, snippet = format.quote_parts(reply.from_me and "me" or reply.sender_name,
      reply.text, reply.media_type, reply.filename)
    head = "↳ " .. (who and (bidi.visual(text.single_line(who)) .. (snippet and ": " or "")) or "")
    tail = snippet or ""
  else
    head, tail = "→ ", S.current and recipient(S.current) or "nobody"
  end
  local left = head .. bidi.visual(clip(text.single_line(tail), room - vim.fn.strdisplaywidth(head)))
  S.set_win_opt("compose", "winbar", " " .. S.bar_text(left) .. "%=" .. table.concat(right, "  ") .. "%* ")
end

return M
