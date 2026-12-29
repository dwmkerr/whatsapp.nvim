local S = require("whatsapp.state")
local format = require("whatsapp.format")

local M = {}
local ns = vim.api.nvim_create_namespace("whatsapp_list")
local line_jids = {}
-- The row of the Archived entry, and the first chat row below the header
-- lines. Both move as the Archived entry comes and goes.
local archived_row, first_row = nil, 2
-- The search g/ opens over the list: { query, contacts, sel, buf, win }.
local search = nil

-- Filters in the order f cycles them, matching the chips on the phone.
-- Archived is not one of them: the phone keeps archived chats behind a row
-- at the top of the list, and S.filter == "archived" is that opened view.
local filters = {
  { id = "all", label = "All", empty = "no chats yet" },
  { id = "unread", label = "Unread", empty = "no unread chats" },
  { id = "groups", label = "Groups", empty = "no groups" },
}

local function filter_index()
  for i, f in ipairs(filters) do
    if f.id == S.filter then
      return i
    end
  end
  return 1
end

local function keep_chat(c)
  -- Archived chats only show in their own view, as on the phone, so the
  -- chats the user put away never crowd the others.
  if S.filter == "archived" then
    return c.archived == true
  elseif c.archived then
    return false
  elseif S.filter == "unread" then
    -- Opening a chat reads it. Keep the open one listed, as the phone does,
    -- so the row just picked does not vanish from under the cursor.
    return c.unread > 0 or c.jid == S.current
  elseif S.filter == "groups" then
    return c.is_group == true
  end
  return true
end

-- Chats keep(c) lets through, in list order. Chats with an unsent draft
-- come first, the latest edited on top, as on the phone. A chat started
-- from g/ has no row from the bridge until its first message, so its draft
-- stands in for one.
function M.ordered_chats(keep)
  keep = keep or function() return true end
  local compose = require("whatsapp.ui.compose")
  local drafted, rest = {}, {}
  local function add(c)
    if compose.draft_text(c.jid) ~= "" then
      drafted[#drafted + 1] = vim.tbl_extend("force", c, { draft = true })
    else
      rest[#rest + 1] = c
    end
  end
  for _, c in ipairs(S.chats) do
    if keep(c) then
      add(c)
    end
  end
  for jid in pairs(S.drafts) do
    if not S.chat_by_jid[jid] and compose.draft_text(jid) ~= "" then
      local c = { jid = jid, name = S.chat_name(jid), last_ts = 0, unread = 0, is_group = jid:match("@g%.us$") ~= nil }
      if keep(c) then
        add(c)
      end
    end
  end
  table.sort(drafted, function(a, b)
    local ta, tb = S.drafts[a.jid].ts or 0, S.drafts[b.jid].ts or 0
    if ta ~= tb then
      return ta > tb
    end
    return a.jid < b.jid
  end)
  return vim.list_extend(drafted, rest)
end

-- Chats the current filter lets through, in list order.
function M.visible_chats()
  return M.ordered_chats(keep_chat)
end

local function set_filter(id)
  S.filter = id
  M.render()
  -- The old cursor row rarely means anything under a new filter; start at
  -- the first chat so <CR> does something useful straight away.
  if S.win_valid("list") then
    vim.api.nvim_win_set_cursor(S.wins.list, { math.min(first_row, vim.api.nvim_buf_line_count(S.bufs.list)), 0 })
  end
end

function M.cycle_filter()
  if S.filter == "archived" then
    set_filter("all")
  else
    set_filter(filters[filter_index() % #filters + 1].id)
  end
end

function M.open_archived()
  set_filter("archived")
end

-- Returns false outside the archived view, so q can fall back to closing.
function M.close_archived()
  if S.filter ~= "archived" then
    return false
  end
  set_filter("all")
  return true
end

local function cursor_row()
  return vim.api.nvim_win_get_cursor(S.wins.list)[1]
end

-- <CR> and l act on whatever the row is: a chat, the Archived entry, or
-- the header line.
local function activate(wa)
  local row = cursor_row()
  if row == archived_row then
    M.open_archived()
  elseif row == 1 and not M.close_archived() then
    M.cycle_filter()
  elseif row > 1 then
    wa.open_chat(M.jid_under_cursor())
  end
end

function M.ensure_buf()
  if S.bufs.list and vim.api.nvim_buf_is_valid(S.bufs.list) then
    if vim.api.nvim_buf_is_loaded(S.bufs.list) then
      return S.bufs.list
    end
    -- :bdelete took its keymaps and options; start over.
    vim.api.nvim_buf_delete(S.bufs.list, { force = true })
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "wa://chats")
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "whatsapp-chats"
  vim.bo[buf].modifiable = false
  S.bufs.list = buf

  local wa = require("whatsapp")
  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
  end
  map("<CR>", function() activate(wa) end, "Open chat or archived chats, or cycle the filter")
  map("f", M.cycle_filter, "Filter: all / unread / groups")
  map("l", function()
    if cursor_row() == archived_row then
      M.open_archived()
    else
      wa.open_chat(M.jid_under_cursor())
    end
  end, "Open chat")
  map("<BS>", M.close_archived, "Leave archived chats")
  map("i", function()
    wa.open_chat(M.jid_under_cursor())
    wa.focus_compose()
  end, "Open chat and compose")
  map("g/", function() wa.find() end, "Find a chat or contact")
  map("u", M.next_unread, "Next unread chat")
  map("~", function() wa.toggle_unread(M.jid_under_cursor()) end, "Toggle unread")
  map("gU", function() wa.set_unread(M.jid_under_cursor(), true) end, "Mark unread")
  map("gu", function() wa.set_unread(M.jid_under_cursor(), false) end, "Mark read")
  map("<Tab>", function() wa.focus_next(1) end, "Next pane")
  map("<S-Tab>", function() wa.focus_next(-1) end, "Previous pane")
  -- Chat-pane keys that do not clash with list keys work from here too,
  -- so focus never decides whether a shortcut exists.
  map("gx", function() wa.open_media(require("whatsapp.ui.chat").media_target()) end, "Open media in the open chat")
  map("]m", function() wa.next_media(1) end, "Next media in the open chat")
  map("[m", function() wa.next_media(-1) end, "Previous media in the open chat")
  map("K", wa.load_older, "Load older messages in the open chat")
  map("L", function() require("whatsapp.ui.chat").toggle_layout() end, "Toggle bubbles / lines")
  map("q", function()
    if not M.close_archived() then
      wa.close()
    end
  end, "Leave archived chats, or close WhatsApp")
  map("g?", wa.toggle_help, "All keys")
  return buf
end

function M.jid_under_cursor()
  if not S.win_valid("list") then
    return nil
  end
  local row = vim.api.nvim_win_get_cursor(S.wins.list)[1]
  return line_jids[row] or nil
end

-- The winbar alone, so sync progress can tick without redrawing the rows.
function M.update_bar()
  if not S.win_valid("list") then
    return
  end
  local bar = " WhatsApp"
  local p = S.sync_percent()
  if p then
    -- Replaces the title so the bar fits the default 32-column list; with
    -- the title as well it overflowed and Neovim cut it from the left.
    -- The winbar is a statusline format, where a bare % starts an item.
    bar = " Syncing " .. p .. "%%"
  else
    local n = 0
    for _, c in ipairs(S.inbox()) do
      if c.unread > 0 then
        n = n + 1
      end
    end
    if n > 0 then
      bar = bar .. " · " .. n .. " unread"
    end
  end
  S.set_win_opt("list", "winbar", bar .. " · g? help")
end

function M.render()
  if not S.visible() then
    S.stale.list = true
    return
  end
  S.stale.list = nil
  local buf = M.ensure_buf()
  local width = S.text_width("list", S.opts.list_width)
  local chats = search and M.search_rows() or M.visible_chats()
  local lines, jids, unread, counts, gutter, drafts = format.chat_list(chats, width, S.opts.unread_count)

  -- Row 1 is the filter line, or the way back out of the archived view.
  -- The key leads in Special like every other hint; the active chip is bold
  -- rather than coloured so it never reads as a key.
  local header, spans, col, empty
  if S.filter == "archived" then
    header = "q ← Archived"
    spans = { { 0, 1, "Special" }, { 2, #header, "WhatsAppFilter" } }
    empty = "no archived chats"
  else
    header, spans, col = "f ", { { 0, 1, "Special" } }, 2
    for i, f in ipairs(filters) do
      if i > 1 then
        header = header .. "  "
        col = col + 2
      end
      spans[#spans + 1] = { col, col + #f.label, f.id == S.filter and "WhatsAppFilter" or "Comment" }
      header = header .. f.label
      col = col + #f.label
    end
    empty = filters[filter_index()].empty
  end
  if search then
    -- The prompt floats over this row; the line is what shows if it closes
    -- before the next render.
    header, spans = "/ " .. search.query, { { 0, 1, "Special" } }
    empty = "no chats or contacts match"
  end
  table.insert(lines, 1, header)
  table.insert(jids, 1, false)
  table.insert(unread, 1, false)

  -- Under All the archived chats sit behind one row at the top, as on the
  -- phone. It never looks unread: archived chats stay quiet until opened.
  local was_archived_row = archived_row
  archived_row = nil
  local archived = 0
  for _, c in ipairs(S.chats) do
    if c.archived then
      archived = archived + 1
    end
  end
  if S.filter == "all" and archived > 0 and not search then
    local count = tostring(archived)
    local indent = string.rep(" ", gutter + 1)
    table.insert(lines, 2, indent .. string.format("%-" .. math.max(4, width - #indent - 1 - #count) .. "s", "Archived") .. " " .. count)
    table.insert(jids, 2, false)
    table.insert(unread, 2, false)
    archived_row = 2
  end
  first_row = (archived_row or 1) + 1
  if #chats == 0 then
    lines[first_row] = string.rep(" ", gutter + 1) .. empty
  end

  M.update_bar()
  -- Read the cursor's chat before line_jids changes; afterwards the same row
  -- names whichever chat moved into it.
  -- Someone who moved onto the Archived row keeps it; jumping back to the
  -- open chat on every redraw would make it hard to reach.
  local on_archived = S.win_valid("list") and was_archived_row ~= nil and cursor_row() == was_archived_row
  local keep = M.jid_under_cursor() or (not on_archived and S.current)
  line_jids = jids

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, sp in ipairs(spans) do
    vim.api.nvim_buf_set_extmark(buf, ns, 0, sp[1], { end_col = sp[2], hl_group = sp[3] })
  end
  if archived_row then
    vim.api.nvim_buf_set_extmark(buf, ns, archived_row - 1, 0, { line_hl_group = "Comment" })
  end
  if #chats == 0 then
    vim.api.nvim_buf_set_extmark(buf, ns, first_row - 1, 0, { line_hl_group = "Comment" })
  end
  for i, span in pairs(drafts) do
    vim.api.nvim_buf_set_extmark(buf, ns, first_row + i - 2, span[1], { end_col = span[2], hl_group = span[3], priority = 4200 })
  end
  for i, jid in ipairs(jids) do
    if unread[i] then
      vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 0, { line_hl_group = "WhatsAppUnread" })
      -- counts is indexed by chat, and chats start at first_row. Special
      -- sets the number apart from the name, as the phone's badge does; the
      -- priority puts it above the row's own highlight.
      local span = counts[i - first_row + 1]
      if span then
        vim.api.nvim_buf_set_extmark(buf, ns, i - 1, span[1], { end_col = span[2], hl_group = "Special", priority = 4200 })
      end
    elseif jid == S.current then
      vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 0, { line_hl_group = "WhatsAppCurrent" })
    end
  end

  if search and S.win_valid("list") then
    -- The highlighted result is the list's cursor line, so it shows while
    -- typing in the prompt.
    search.sel = math.max(1, math.min(search.sel, #chats))
    vim.api.nvim_win_set_cursor(S.wins.list, { math.min(first_row + search.sel - 1, #lines), 0 })
  elseif keep and S.win_valid("list") then
    for i, jid in ipairs(jids) do
      if jid == keep then
        vim.api.nvim_win_set_cursor(S.wins.list, { i, 0 })
        break
      end
    end
  elseif S.win_valid("list") and #chats > 0 and cursor_row() == 1 then
    -- A fresh window opens on row 1, which would hide the f under the
    -- cursor and make <CR> cycle the filter instead of opening a chat.
    vim.api.nvim_win_set_cursor(S.wins.list, { first_row, 0 })
  end
end

-- Search ------------------------------------------------------------------

-- Rows for the current search: matching chats in list order, then contacts
-- with no chat, marked new.
function M.search_rows()
  local items = require("whatsapp").find_items(search.contacts, M.ordered_chats(), search.query)
  local rows = {}
  for _, it in ipairs(items) do
    local c = S.chat_by_jid[it.jid]
    rows[#rows + 1] = {
      jid = it.jid,
      name = it.name,
      last_ts = c and c.last_ts or 0,
      unread = c and c.unread or 0,
      draft = it.draft,
      new = it.new,
      item = it,
    }
  end
  search.rows = rows
  return rows
end

function M.searching()
  return search ~= nil
end

local function prompt_text()
  if not (search and search.buf and vim.api.nvim_buf_is_valid(search.buf)) then
    return ""
  end
  local line = vim.api.nvim_buf_get_lines(search.buf, 0, 1, false)[1] or ""
  return line:sub(#vim.fn.prompt_getprompt(search.buf) + 1)
end

-- Close the search and give back the full list. focus_list puts the cursor
-- back in the list, for <Esc>; opening a result moves focus itself.
function M.close_search(focus_list)
  if not search then
    return
  end
  local s = search
  search = nil
  if s.win and vim.api.nvim_win_is_valid(s.win) then
    vim.api.nvim_win_close(s.win, true)
  end
  if s.buf and vim.api.nvim_buf_is_valid(s.buf) then
    vim.api.nvim_buf_delete(s.buf, { force = true })
  end
  vim.cmd("stopinsert")
  M.render()
  if focus_list and S.win_valid("list") then
    vim.api.nvim_set_current_win(S.wins.list)
  end
end

-- Move the highlighted result by step, wrapping like a picker.
function M.search_move(step)
  if not search or not search.rows or #search.rows == 0 then
    return
  end
  search.sel = (search.sel - 1 + step) % #search.rows + 1
  if S.win_valid("list") then
    vim.api.nvim_win_set_cursor(S.wins.list, { first_row + search.sel - 1, 0 })
  end
end

-- Open the highlighted result.
function M.search_accept()
  local row = search and search.rows and search.rows[search.sel]
  M.close_search(row == nil)
  if row then
    -- After the prompt has gone and insert mode with it, so the result
    -- opens in normal mode.
    vim.schedule(function() require("whatsapp").open_found(row.item) end)
  end
end

-- g/: a prompt over the top row of the list, filtering it as you type, as
-- neo-tree's / does and as the phone's search bar does. contacts, when
-- the caller already has them, saves a round trip.
function M.search(query, contacts)
  if not S.win_valid("list") then
    return
  end
  if search then
    M.close_search()
  end
  search = { query = query or "", contacts = contacts or {}, sel = 1 }
  local s = search
  if not contacts then
    require("whatsapp.client").request("contacts.search", { query = "" }, function(err, found)
      if search == s and not err and found then
        s.contacts = found
        M.render()
      end
    end)
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "prompt"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "whatsapp-search"
  vim.fn.prompt_setprompt(buf, "Search: ")
  vim.fn.prompt_setcallback(buf, function() M.search_accept() end)
  s.buf = buf
  local list_win = S.wins.list
  s.win = vim.api.nvim_open_win(buf, true, {
    relative = "win",
    win = list_win,
    row = 0,
    col = 0,
    width = vim.api.nvim_win_get_width(list_win),
    height = 1,
    style = "minimal",
    zindex = 60,
  })
  -- User configs turn numbers on as insert mode starts; a prompt has none,
  -- as the panes have none.
  local function plain()
    if vim.api.nvim_win_is_valid(s.win) then
      for k, v in pairs({ number = false, relativenumber = false, signcolumn = "no", foldcolumn = "0", cursorline = false }) do
        vim.wo[s.win][k] = v
      end
      vim.wo[s.win].winhighlight = "Normal:WhatsAppSearch"
    end
  end
  plain()
  vim.api.nvim_create_autocmd({ "InsertEnter", "WinEnter", "BufWinEnter" }, {
    buffer = buf,
    callback = function() vim.schedule(plain) end,
  })
  if s.query ~= "" then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "Search: " .. s.query })
  end
  local function map(lhs, fn)
    vim.keymap.set({ "i", "n" }, lhs, fn, { buffer = buf, nowait = true, silent = true })
  end
  map("<Esc>", function() M.close_search(true) end)
  map("<C-c>", function() M.close_search(true) end)
  for _, k in ipairs({ "<C-n>", "<Down>", "<Tab>" }) do
    map(k, function() M.search_move(1) end)
  end
  for _, k in ipairs({ "<C-p>", "<Up>", "<S-Tab>" }) do
    map(k, function() M.search_move(-1) end)
  end
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    buffer = buf,
    callback = function()
      if search ~= s then
        return
      end
      s.query = prompt_text()
      s.sel = 1
      M.render()
    end,
  })
  -- Clicking or jumping away ends the search, as leaving neo-tree's does.
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    callback = function()
      vim.schedule(function()
        if search == s then
          M.close_search()
        end
      end)
    end,
  })
  M.render()
  vim.cmd("startinsert!")
end

function M.next_unread()
  if not S.win_valid("list") then
    return
  end
  -- Walk the visible rows after the cursor, wrapping past the filter line.
  local row = vim.api.nvim_win_get_cursor(S.wins.list)[1]
  local n = #line_jids
  for step = 1, n do
    local i = ((row - 1 + step) % n) + 1
    local c = line_jids[i] and S.chat_by_jid[line_jids[i]]
    if c and c.unread > 0 then
      vim.api.nvim_win_set_cursor(S.wins.list, { i, 0 })
      require("whatsapp").open_chat(c.jid)
      return
    end
  end
  vim.notify("WhatsApp: no unread chats", vim.log.levels.INFO)
end

return M
