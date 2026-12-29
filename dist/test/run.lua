-- Headless smoke test: drives the plugin against test/fake-bridge.sh and
-- asserts on buffer contents. Exits non-zero on the first failure.
local root = vim.g.whatsapp_test_root
local failures = 0

local function check(cond, msg)
  if not cond then
    failures = failures + 1
    io.stderr:write("FAIL: " .. msg .. "\n")
  else
    io.stderr:write("ok: " .. msg .. "\n")
  end
end

local function wait_for(pred, ms)
  return vim.wait(ms or 2000, pred, 20)
end

return function()
  -- format.lua is pure, test it directly.
  local format = require("whatsapp.format")
  local lines, jids, unread = format.chat_list({
    { jid = "a", name = "Alice", last_ts = 0, unread = 3 },
    { jid = "b", name = "Bob", last_ts = 0, unread = 0 },
  }, 20)
  check(vim.startswith(lines[1], "●") and unread[1] and jids[2] == "b", "chat_list marks unread and maps jids")
  check(lines[1]:match(" 3 ") == nil, "chat_list hides counts without show_counts")
  local counted = format.chat_list({
    { jid = "a", name = "Alice", last_ts = 0, unread = 3 },
    { jid = "b", name = "Bob", last_ts = 0, unread = 0 },
  }, 20, true)
  check(vim.startswith(counted[1], "3 Alice") and vim.fn.strdisplaywidth(counted[1]) == 20, "chat_list shows the count in place of the dot: " .. counted[1])
  check(counted[2] == lines[2], "chat_list keeps single-digit counts in the dot's column")
  local many, _, _, spans, gutter = format.chat_list({
    { jid = "a", name = "Alice", last_ts = 0, unread = 150 },
    { jid = "b", name = "Bob", last_ts = 0, unread = 7 },
    { jid = "c", name = "Cara", last_ts = 0, unread = 0 },
  }, 20, true)
  check(vim.startswith(many[1], "99+ Alice") and vim.fn.strdisplaywidth(many[1]) == 20 and gutter == 3, "chat_list caps counts at 99+: " .. many[1])
  check(vim.startswith(many[2], "  7 Bob") and vim.startswith(many[3], "    Cara"), "chat_list right-aligns counts in one column: " .. vim.inspect(many))
  local dl, _, _, _, _, dspans = format.chat_list({
    { jid = "a", name = "Alice", last_ts = 1760400000, unread = 0, draft = true },
    { jid = "b", name = "Bob", last_ts = 0, unread = 0 },
  }, 20, true)
  check(dl[1]:match(" draft$") ~= nil and dl[1]:sub(dspans[1][1] + 1, dspans[1][2]) == "draft" and dspans[2] == nil
    and vim.fn.strdisplaywidth(dl[1]) == 20, "chat_list says draft where the time goes: " .. dl[1])
  check(many[1]:sub(spans[1][1] + 1, spans[1][2]) == "99+" and many[2]:sub(spans[2][1] + 1, spans[2][2]) == "7"
    and spans[3] == nil, "chat_list returns the span of each count")

  local urls = format.urls("see https://example.com/a. and (https://en.wikipedia.org/wiki/Foo_(bar)), or http://x.io/p?q=1!")
  check(#urls == 3 and urls[1] == "https://example.com/a" and urls[2] == "https://en.wikipedia.org/wiki/Foo_(bar)"
    and urls[3] == "http://x.io/p?q=1", "urls drop sentence punctuation and unopened brackets: " .. vim.inspect(urls))
  check(#format.urls("no links, just https:// on its own") == 0, "a bare scheme is not a link")
  local long = "https://example.com/" .. string.rep("abcdefghij", 8) .. "/end"
  local lmsg = { id = "L1", text = "read this " .. long .. " later", ts = 1760390000, from_me = false, sender_name = "Alice", sender = "x" }
  local blines, bowners = format.bubbles({ lmsg }, false, 40)
  local pieces = format.link_spans(blines, bowners)
  local joined = {}
  for _, p in ipairs(pieces) do
    joined[#joined + 1] = blines[p[1] + 1]:sub(p[2] + 1, p[3])
  end
  check(#pieces > 1 and table.concat(joined) == long, "a wrapped link is found piece by piece: " .. vim.inspect(joined))
  check(vim.iter(pieces):all(function(p) return p[4] == long end), "every piece of a wrapped link carries the whole URL")

  local clines, owners, spans = format.conversation({
    { id = "1", text = "hi\nthere", ts = 1760390000, from_me = false, sender_name = "Alice", sender = "x" },
    { id = "2", text = "", ts = 1760390060, from_me = true, sender_name = "me", media_type = "image", filename = "image.jpg" },
  }, false)
  check(clines[1]:match("^── ") ~= nil, "conversation starts with a day separator")
  check(clines[2]:match("Alice: hi$") ~= nil and clines[3]:match("there$") ~= nil, "multi-line text continues indented")
  check(owners[3] and owners[3].id == "1", "continuation line maps to its message")
  check(clines[4]:find("[image ⇣]", 1, true) ~= nil, "media renders as a tag, generic image.jpg name dropped: " .. clines[4])
  local nlines = format.conversation({
    { id = "5", text = "", ts = 1760390060, from_me = true, sender_name = "me", media_type = "image", filename = "holiday.jpg" },
  }, false)
  check(nlines[2]:find("[image holiday.jpg ⇣]", 1, true) ~= nil, "a real filename stays in the tag")
  local wide = format.bubbles({
    { id = "6", text = "", ts = 1760390060, from_me = false, sender_name = "Alice", sender = "x", media_type = "image", filename = "image.jpg" },
  }, false, 80, function() return 30 end)
  local head_line
  for _, l in ipairs(wide) do
    if l:find("╭", 1, true) then head_line = l end
  end
  check(head_line and vim.fn.strdisplaywidth(head_line) == 34, "bubble widens to frame a picture: " .. tostring(head_line))
  check(#spans > 0, "spans emitted")

  check(format.waveform({ 0, 100, 50, 0 }, 4) == "▁█▄▁", "waveform maps levels to blocks")
  check(format.waveform({ 10, 10 }, 2) == "██", "waveform scales to the loudest sample")
  check(format.waveform({}, 8) == "", "empty waveform renders nothing")
  local vlines = format.conversation({
    { id = "3", text = "", ts = 1760390000, from_me = false, sender_name = "Edward", sender = "x",
      media_type = "voice", filename = "audio.ogg", seconds = 62, waveform = { 0, 100, 50, 0 }, cached = true },
    { id = "4", text = "", ts = 1760390060, from_me = false, sender_name = "Edward", sender = "x",
      media_type = "video", filename = "clip.mp4", seconds = 5 },
  }, false)
  check(vlines[2]:find("[voice 1:02 ▁█▄▁ ✓]", 1, true) ~= nil, "voice note shows duration, waveform and cached tick: " .. vlines[2])
  check(vlines[3]:find("[video clip.mp4 0:05 ⇣]", 1, true) ~= nil, "video keeps its filename and shows duration")

  local blines, bowners, bspans = format.bubbles({
    { id = "1", text = "a fairly long message that needs wrapping across lines", ts = 1760390000, from_me = false, sender_name = "Alice", sender = "x" },
    { id = "2", text = "ok", ts = 1760390060, from_me = true, sender_name = "me" },
  }, false, 40)
  local joined_b = table.concat(blines, "\n")
  check(joined_b:find("╭─ Alice", 1, true) ~= nil, "bubble header carries sender")
  check(joined_b:find("│ that needs wrapping", 1, true) ~= nil, "long text wraps inside the box")
  local head_w, foot_w
  for _, l in ipairs(blines) do
    if l:find("╭─ Alice", 1, true) then head_w = vim.fn.strdisplaywidth(l) end
    if l:find(os.date("%H:%M", 1760390000), 1, true) then foot_w = vim.fn.strdisplaywidth(l) end
  end
  check(head_w == foot_w, "box header and footer have equal width")
  local me_head
  for i, l in ipairs(blines) do
    if l:find("╭─ me", 1, true) then
      me_head = i
    end
  end
  check(me_head and blines[me_head]:match("^%s+╭") ~= nil, "own bubble is right-aligned")
  local me_fill
  for _, sp in ipairs(bspans) do
    if sp[1] == me_head - 1 and sp[4] == "WhatsAppBubbleMe" then
      me_fill = sp
    end
  end
  check(me_fill and me_fill[2] == #blines[me_head]:match("^%s*") and me_fill[3] == #blines[me_head], "own bubble fill covers the box, not the margin")
  check(me_head and bowners[me_head] and bowners[me_head].id == "2", "bubble lines map to their message")
  for _, l in ipairs(blines) do
    check(vim.fn.strdisplaywidth(l) <= 40, "bubble line fits width: " .. l)
  end

  local edited = { id = "e1", chat_jid = "g", sender = "x", sender_name = "Ada", text = "Running 20 late", ts = 1760400000, from_me = false, edited = true }
  local elines = format.conversation({ edited }, true)
  check(elines[#elines]:match("Running 20 late edited$") ~= nil, "lines layout marks an edited message")
  local ebubble = format.bubbles({ edited }, true, 40)
  local efoot
  for _, l in ipairs(ebubble) do
    efoot = l:match("edited %d%d:%d%d") and l or efoot
  end
  check(efoot ~= nil, "bubble marks an edited message beside its time")

  -- Right-to-left text is put in display order, one wrapped line at a time.
  local bidi = require("whatsapp.bidi")
  check(bidi.visual("שלום עולם") == "םלוע םולש", "a Hebrew line reads right to left: " .. bidi.visual("שלום עולם"))
  check(bidi.visual("שלום world") == "world םולש" and bidi.visual("שלום world", "L") == "םולש world",
    "English inside Hebrew keeps its order, placed by the paragraph's direction")
  check(bidi.visual("פגישה ב-10:30 מחר") == "רחמ 10:30-ב השיגפ", "numbers and times keep their order: " .. bidi.visual("פגישה ב-10:30 מחר"))
  check(bidi.visual("מחיר: 1,000 ₪") == "₪ 1,000 :ריחמ", "separators inside a number stay with it")
  check(bidi.visual("אמר (כן)") == "(ןכ) רמא", "brackets are mirrored in right-to-left runs: " .. bidi.visual("אמר (כן)"))
  check(bidi.visual("שָׁלוֹם") == "ם" .. "וֹ" .. "ל" .. "שָׁ", "niqqud stays on its letter")
  check(bidi.visual("תודה 👍🏽") == "👍🏽 הדות", "an emoji with a skin tone stays whole")
  check(bidi.visual("مرحبا ١٢٣") == "١٢٣ ابحرم", "Arabic and Arabic-Indic digits")
  check(bidi.visual("שלום\u{200f}!") == "!םולש", "RLM places punctuation and is not drawn")
  check(bidi.visual("שלום \u{202e}abc") == "abc םולש", "overrides are dropped, not honoured")
  check(bidi.visual("hello world") == "hello world", "left-to-right text is left alone")
  check(bidi.direction("  12 שלום hi") == "R" and bidi.direction("hi שלום") == "L" and bidi.direction("12 !") == nil,
    "direction comes from the first strong letter")
  check(bidi.search_pattern("שלום עולם", "/") == "\\Vםלוע םולש", "a Hebrew search becomes the text as drawn")
  check(bidi.search_pattern("a/ב", "/") == "\\Vב\\/a\\|a\\/ב", "a mixed search tries both directions, delimiter escaped: "
    .. bidi.search_pattern("a/ב", "/"))
  check(bidi.search_pattern("hello", "/") == "hello", "a left-to-right search is left alone")

  local heb = { id = "h1", chat_jid = "d", sender = "x", sender_name = "דנה לוי", text = "שלום עולם", ts = 1760400000, from_me = false }
  local hlines = format.bubbles({ heb }, false, 40)
  local hjoined = table.concat(hlines, "\n")
  check(hjoined:find("╭─ יול הנד ", 1, true) ~= nil, "a Hebrew sender name reads right to left")
  check(vim.iter(hlines):any(function(l) return l:match("│ +םלוע םולש │$") ~= nil end),
    "a Hebrew message sits flush right in its bubble: " .. hjoined)
  local hpic = { id = "h2", chat_jid = "d", sender = "x", sender_name = "Dana", text = "תמונה יפה", ts = 1760400000,
    from_me = false, media_type = "image", filename = "image.jpg", quoted_id = "h1", quoted_sender = "Dana", quoted_text = "שלום עולם" }
  local plines, _, pspans = format.bubbles({ hpic }, false, 40)
  local prow = vim.iter(ipairs(plines)):find(function(_, l) return l:find("[image", 1, true) end)
  check(prow and plines[prow]:match("^│ %[image ⇣%] +הפי הנומת │$") ~= nil,
    "the media tag stays left to right before a Hebrew caption: " .. tostring(prow and plines[prow]))
  check(vim.iter(pspans):any(function(s) return s[1] == prow - 1 and s[4] == "WhatsAppMedia"
    and plines[prow]:sub(s[2] + 1, s[3]) == "[image ⇣]" end), "the tag keeps its highlight")
  check(table.concat(plines, "\n"):find("↳ Dana · םלוע םולש", 1, true) ~= nil, "a Hebrew quote reads right to left")
  hpic.quoted_sender = "דנה"
  check(table.concat(format.bubbles({ hpic }, false, 40), "\n"):find("↳ הנד · םלוע םולש", 1, true) ~= nil,
    "a Hebrew name in a quote stays before the snippet")
  check(format.chat_list({ { jid = "d", name = "דנה לוי", last_ts = 0, unread = 0 } }, 20)[1]:find("יול הנד", 1, true) ~= nil,
    "a Hebrew chat name reads right to left in the list")
  local long_heb = { id = "h3", chat_jid = "d", sender = "x", sender_name = "Dana",
    text = "אחת שתיים שלוש ארבע חמש שש שבע", ts = 1760400000, from_me = false }
  local llines = format.conversation({ long_heb }, false, 30)
  check(#llines >= 3 and llines[2]:match("Dana: .*תחא$") ~= nil and vim.iter(llines):all(function(l) return vim.fn.strdisplaywidth(l) <= 30 end),
    "the lines layout wraps a Hebrew paragraph before reordering, first words on the right: " .. table.concat(llines, " | "))
  check(llines[3]:match("^ +%S") ~= nil and #llines[3]:match("^ +") >= #"12:00 Dana: ",
    "wrapped Hebrew lines hang under the text, not the name")
  bidi.enabled = false
  check(table.concat(format.bubbles({ heb }, false, 40), "\n"):find("│ שלום עולם ", 1, true) ~= nil,
    "with bidi off, text is left in logical order for a terminal that reorders it")
  bidi.enabled = true

  -- Reactions: a badge in the bubble's bottom edge, most used first, the
  -- total when more than one person reacted.
  local reacted = { id = "r1", chat_jid = "g", sender = "x", sender_name = "Ada", text = "Lasagne on Friday", ts = 1760400000,
    from_me = false, reactions = {
      { emoji = "😍", count = 3, mine = true, who = { "Bram", "me", "Cleo" } },
      { emoji = "👍", count = 1, who = { "Dev" } },
    } }
  check(format.reaction_badge(reacted) == "😍👍 4", "the badge shows each emoji once and the total: " .. tostring(format.reaction_badge(reacted)))
  check(format.reaction_badge({ reactions = { { emoji = "❤️", count = 1, who = { "Ada" } } } }) == "❤️", "one reaction shows no count")
  check(format.reaction_badge({ reactions = {} }) == nil and format.reaction_badge({}) == nil, "no reactions, no badge")
  do
    local long = { id = "R9", text = "hi", ts = 1760390000, from_me = false, sender_name = "Alice", sender = "x",
      reactions = { { emoji = string.rep("spam ", 20), count = 1, who = { "Mallory" } } } }
    check(vim.fn.strdisplaywidth(format.reaction_badge(long)) <= 4, "a reaction is shown at most two emoji wide, whatever was sent")
    local rl = format.bubbles({ long }, false, 60)
    local widths = {}
    for _, l in ipairs(rl) do
      if vim.startswith(l, "╭") or vim.startswith(l, "│") or vim.startswith(l, "╰") then
        widths[vim.fn.strdisplaywidth(l)] = true
      end
    end
    check(vim.tbl_count(widths) == 1, "a long reaction keeps the bubble's edges in line: " .. vim.inspect(rl))
  end
  local rlines, _, rspans = format.bubbles({ reacted }, true, 40)
  local rfoot_row = vim.iter(ipairs(rlines)):find(function(_, l) return l:find("╰", 1, true) end)
  local rfoot = rlines[rfoot_row]
  check(vim.startswith(rfoot, "╰─ 😍👍 4 ─") and rfoot:match("─ %d%d:%d%d ─╯$") ~= nil, "the badge sits in the bubble's bottom edge, left of the time: " .. rfoot)
  check(vim.fn.strdisplaywidth(rfoot) == vim.fn.strdisplaywidth(rlines[rfoot_row - 1]), "the edge with a badge keeps the bubble's width")
  check(vim.iter(rspans):any(function(sp) return sp[1] == rfoot_row - 1 and sp[4] == "WhatsAppReaction"
    and rfoot:sub(sp[2] + 1, sp[3]) == "😍👍 4" end), "the badge has its own highlight")
  local tiny = { id = "r2", chat_jid = "g", sender = "x", sender_name = "A", text = "ok", ts = 1760400000, from_me = false,
    reactions = { { emoji = "👍", count = 2, who = { "B", "C" } }, { emoji = "😂", count = 1, who = { "D" } },
      { emoji = "🎉", count = 1, who = { "E" } }, { emoji = "🙏", count = 1, who = { "F" } } } }
  local tlines = format.bubbles({ tiny }, true, 40)
  check(vim.iter(tlines):all(function(l)
      local boxed = vim.startswith(l, "╭") or vim.startswith(l, "│") or vim.startswith(l, "╰")
      return not boxed or vim.fn.strdisplaywidth(l) == vim.fn.strdisplaywidth(tlines[#tlines])
    end)
    and tlines[#tlines]:find("👍😂🎉 5", 1, true) ~= nil, "a short message widens its bubble for the badge, three emoji at most: " .. tlines[#tlines])
  local plines, _, pspans = format.conversation({ reacted }, true)
  check(plines[#plines]:match("Lasagne on Friday  😍👍 4$") ~= nil, "the lines layout puts the badge after the text: " .. plines[#plines])
  check(vim.iter(pspans):any(function(sp) return sp[4] == "WhatsAppReaction" and plines[#plines]:sub(sp[2] + 1, sp[3]) == "😍👍 4" end),
    "and highlights it")

  -- Now the real UI against the fake bridge.
  local wa = require("whatsapp")
  wa.setup({ bin = root .. "/test/fake-bridge.sh", store = vim.fn.tempname(), notify = false, layout = "lines" })
  local S = require("whatsapp.state")
  local client = require("whatsapp.client")
  local events, on = {}, client.on
  client.on = function(event, callback)
    events[event] = callback
    on(event, callback)
  end

  -- User configs toggle number options on insert, defined before the plugin
  -- builds its layout as a vimrc would be; the panes must reset them.
  vim.api.nvim_create_autocmd("InsertEnter", { callback = function() vim.cmd("set number norelativenumber") end })
  wa.open()
  client.on = on
  check(wait_for(function() return #S.chats == 2 end), "chats loaded from bridge")
  check(S.layout_valid() and S.win_valid("list") and S.win_valid("chat"), "list and chat windows built")
  check(not S.win_valid("compose"), "compose hidden until a chat opens")
  local splash = table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n")
  check(splash:find("WhatsApp", 1, true) ~= nil and splash:find("next unread", 1, true) ~= nil, "splash shows keys")
  local function splash_has(s)
    return table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n"):find(s, 1, true) ~= nil
  end
  check(not splash_has("out of sync"), "splash quiet while read marks sync")
  events["appstate.waiting"]({ name = "regular_low" })
  check(splash_has("read marks out of sync · open WhatsApp on your phone"), "splash says read marks wait on the phone")
  events["appstate.synced"]({ name = "regular_low" })
  check(not splash_has("out of sync"), "splash clears once the phone's copy arrives")
  events["appstate.waiting"]({ name = "regular_high" })
  check(splash_has("chat settings out of sync"), "other collections are not called read marks")
  events["appstate.synced"]({ name = "regular_high" })

  -- Startup replays missed messages; the list shows progress in its winbar
  -- and redraws once per burst instead of once per message.
  local function list_bar() return vim.wo[S.wins.list].winbar end
  local was_synced = S.synced
  S.synced = false
  events["sync.progress"]({ percent = 34 })
  check(list_bar():find("Syncing 34%%", 1, true) ~= nil and splash_has("syncing history · 34%"), "sync progress shows in the list winbar and the splash")
  check(vim.api.nvim_eval_statusline(list_bar(), { winid = S.wins.list, use_winbar = true }).width <= 32, "the syncing winbar fits the default list width")
  local list_mod = require("whatsapp.ui.list")
  local renders, list_render = 0, list_mod.render
  list_mod.render = function(...) renders = renders + 1; return list_render(...) end
  for _ = 1, 50 do events["chats.changed"]() end
  check(renders == 0, "a burst of changes does not redraw the list at once")
  events["sync.done"]()
  check(wait_for(function() return renders >= 1 end) and list_bar():find("Syncing", 1, true) == nil, "sync done redraws the list and clears the progress")
  check(wait_for(function() return false end, 1300) == false and renders <= 2, "the burst collapsed into one redraw: " .. renders)
  list_mod.render = list_render
  S.synced = was_synced

  local list_lines = vim.api.nvim_buf_get_lines(S.bufs.list, 0, -1, false)
  check(#list_lines == 3 and list_lines[2]:find("Alice", 1, true) ~= nil, "list buffer shows the filter line then Alice first")
  check(list_lines[1]:find("All", 1, true) ~= nil and list_lines[1]:find("Unread", 1, true) ~= nil and list_lines[1]:find("Groups", 1, true) ~= nil and list_lines[1]:find("Archived", 1, true) == nil, "filter line names every filter, and archived is not one")
  check(vim.startswith(list_lines[1], "f "), "filter line leads with its key")
  check(vim.api.nvim_win_get_cursor(S.wins.list)[1] == 2, "cursor starts on the first chat, not the filter line")

  -- f cycles the filter under the title; <CR> on the filter line does too.
  local list = require("whatsapp.ui.list")
  list.cycle_filter()
  list_lines = vim.api.nvim_buf_get_lines(S.bufs.list, 0, -1, false)
  check(S.filter == "unread" and #list_lines == 2 and list_lines[2]:find("Alice", 1, true) ~= nil, "unread filter keeps only unread chats")
  check(vim.api.nvim_win_get_cursor(S.wins.list)[1] == 2, "cycling the filter parks the cursor on the first chat")
  list.cycle_filter()
  list_lines = vim.api.nvim_buf_get_lines(S.bufs.list, 0, -1, false)
  check(S.filter == "groups" and #list_lines == 2 and list_lines[2]:find("Climbing", 1, true) ~= nil, "groups filter keeps only groups")
  check(list.jid_under_cursor() == "222@g.us", "jid under cursor accounts for the filter line")
  vim.api.nvim_win_set_cursor(S.wins.list, { 1, 0 })
  check(list.jid_under_cursor() == nil, "filter line has no chat")
  vim.api.nvim_set_current_win(S.wins.list)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
  check(S.filter == "all" and #vim.api.nvim_buf_get_lines(S.bufs.list, 0, -1, false) == 3, "<CR> on the filter line cycles back to all, with no Archived row when nothing is archived")
  S.filter = "groups"
  list.render()
  check(vim.api.nvim_buf_get_lines(S.bufs.list, 1, 2, false)[1]:find("Climbing", 1, true) ~= nil, "render honours a preset filter")
  S.filter = "unread"
  S.chat_by_jid["111@s.whatsapp.net"].unread = 0
  list.render()
  check(vim.api.nvim_buf_get_lines(S.bufs.list, 1, 2, false)[1]:find("no unread chats", 1, true) ~= nil, "empty filter says so")
  S.current = "111@s.whatsapp.net"
  list.render()
  check(list.jid_under_cursor() == "111@s.whatsapp.net", "the open chat stays under the unread filter once read")
  S.current = nil
  S.chat_by_jid["111@s.whatsapp.net"].unread = 2
  S.filter = "all"
  list.render()
  vim.api.nvim_win_set_cursor(S.wins.list, { 3, 0 })
  S.chats[1], S.chats[2] = S.chats[2], S.chats[1]
  list.render()
  check(list.jid_under_cursor() == "222@g.us", "cursor follows its chat when the list reorders")
  S.chats[1], S.chats[2] = S.chats[2], S.chats[1]
  list.render()
  vim.api.nvim_win_set_cursor(S.wins.list, { 3, 0 })
  list.next_unread()
  check(S.current == "111@s.whatsapp.net" and vim.api.nvim_win_get_cursor(S.wins.list)[1] == 2, "u wraps to the unread chat past the filter line")
  S.current = nil

  -- Archived chats sit behind one row under All, as on the phone, and stay
  -- out of every count, so a busy archived group cannot bury the chats that
  -- matter.
  local chat_ui = require("whatsapp.ui.chat")
  local before_chats = S.chats
  local with_archived = vim.deepcopy(before_chats)
  for _, c in ipairs(with_archived) do
    c.unread = c.jid == "111@s.whatsapp.net" and 2 or 0
  end
  S.set_chats(vim.list_extend(with_archived, {
    { jid = "333@g.us", name = "Five-a-side", is_group = true, last_ts = 1760500000, unread = 39, archived = true },
  }))
  list.render()
  local rows = vim.api.nvim_buf_get_lines(S.bufs.list, 0, -1, false)
  check(#rows == 4 and not table.concat(rows, "\n"):find("Five-a-side", 1, true), "all leaves archived chats out")
  check(rows[2]:match("^  Archived +1$") ~= nil and vim.fn.strdisplaywidth(rows[2]) == vim.fn.strdisplaywidth(rows[3]), "an Archived row with the count sits above the chats, as wide as a chat row: " .. rows[2])
  local row_hl = vim.api.nvim_buf_get_extmarks(S.bufs.list, vim.api.nvim_create_namespace("whatsapp_list"), { 1, 0 }, { 1, -1 }, { details = true })
  check(#row_hl == 1 and row_hl[1][4].line_hl_group == "Comment", "the Archived row never looks unread")
  check(list.jid_under_cursor() ~= nil, "the cursor stays on a chat, not the Archived row")
  vim.api.nvim_win_set_cursor(S.wins.list, { 2, 0 })
  S.current = "111@s.whatsapp.net"
  list.render()
  check(vim.api.nvim_win_get_cursor(S.wins.list)[1] == 2, "a redraw leaves the cursor on the Archived row")
  S.current = nil
  check(list_bar():find("1 unread", 1, true) ~= nil, "winbar unread count leaves archived chats out: " .. list_bar())
  chat_ui.render()
  check(splash_has("2 chats · 1 unread"), "splash counts leave archived chats out")
  S.filter = "groups"
  list.render()
  rows = table.concat(vim.api.nvim_buf_get_lines(S.bufs.list, 0, -1, false), "\n")
  check(not rows:find("Five-a-side", 1, true) and not rows:find("\n  Archived", 1, true), "groups leaves archived groups out, and has no Archived row")
  S.filter = "unread"
  list.render()
  rows = table.concat(vim.api.nvim_buf_get_lines(S.bufs.list, 0, -1, false), "\n")
  check(not rows:find("Five-a-side", 1, true) and not rows:find("\n  Archived", 1, true), "unread leaves archived chats out, and has no Archived row")
  S.filter = "all"
  list.render()
  local feed = function(keys)
    vim.api.nvim_set_current_win(S.wins.list)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
  end
  vim.api.nvim_win_set_cursor(S.wins.list, { 2, 0 })
  feed("<CR>")
  rows = vim.api.nvim_buf_get_lines(S.bufs.list, 0, -1, false)
  check(S.filter == "archived" and rows[1] == "q ← Archived" and #rows == 2 and rows[2]:find("Five-a-side", 1, true) ~= nil, "<CR> on the Archived row lists only archived chats")
  check(list.jid_under_cursor() == "333@g.us" and vim.api.nvim_buf_get_lines(S.bufs.list, 1, 2, false)[1]:match("^%d") ~= nil, "the archived view parks on the first chat and keeps its unread count")
  check(list_bar():find("1 unread", 1, true) ~= nil, "the winbar still counts only the inbox: " .. list_bar())
  feed("q")
  check(S.filter == "all" and S.layout_valid() and list.jid_under_cursor() ~= nil, "q leaves the archived view without closing WhatsApp")
  vim.api.nvim_win_set_cursor(S.wins.list, { 2, 0 })
  feed("l")
  check(S.filter == "archived", "l on the Archived row opens it too")
  feed("<BS>")
  check(S.filter == "all", "<BS> leaves the archived view")
  list.open_archived()
  vim.api.nvim_win_set_cursor(S.wins.list, { 1, 0 })
  feed("<CR>")
  check(S.filter == "all", "<CR> on the header leaves the archived view")
  list.open_archived()
  feed("f")
  check(S.filter == "all", "f from the archived view returns to All")
  S.filter = "all"
  S.set_chats(before_chats)
  list.render()
  chat_ui.render()

  wa.open_chat("111@s.whatsapp.net")
  check(wait_for(function() return S.messages["111@s.whatsapp.net"] ~= nil end), "messages loaded")
  check(vim.api.nvim_win_get_cursor(S.wins.chat)[1] == vim.api.nvim_buf_line_count(S.bufs.chat), "opened chat starts at the bottom")
  check(S.win_valid("compose"), "compose window created on open")
  vim.api.nvim_set_current_win(S.wins.compose)
  vim.cmd("startinsert")
  vim.api.nvim_exec_autocmds("InsertEnter", {})
  vim.cmd("stopinsert")
  check(vim.wo[S.wins.compose].number == false, "compose pane keeps number off after InsertEnter")
  local chat_lines = vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false)
  local joined = table.concat(chat_lines, "\n")
  check(joined:find("Alice: hello", 1, true) ~= nil, "chat shows incoming text")
  check(joined:find("↳ hello", 1, true) ~= nil, "chat shows quoted reply context")
  check(joined:find("me: see you", 1, true) ~= nil, "chat shows own message")

  -- Remote names land in winbar, which evaluates %{} unless escaped.
  local marker = vim.fn.tempname()
  S.chat_by_jid["111@s.whatsapp.net"].name = '%{system("touch ' .. marker .. '")}'
  require("whatsapp.ui.chat").render()
  require("whatsapp.ui.compose").update_winbar()
  local rendered = vim.api.nvim_eval_statusline(vim.wo[S.wins.chat].winbar, { winid = S.wins.chat, maxwidth = 1000 }).str
  check(vim.fn.filereadable(marker) == 0, "winbar does not evaluate remote names")
  check(rendered:find("%{system", 1, true) ~= nil, "winbar shows remote name literally")
  check(rendered:find("+111", 1, true) ~= nil, "winbar shows phone number for direct chats")
  local compose_rendered = vim.api.nvim_eval_statusline(vim.wo[S.wins.compose].winbar, { winid = S.wins.compose, use_winbar = true }).str
  check(vim.fn.filereadable(marker) == 0 and compose_rendered:find("%{system", 1, true) ~= nil, "compose winbar shows remote names literally")
  S.chat_by_jid["111@s.whatsapp.net"].name = "Alice"

  -- Compose winbar: one line, keys pinned right, the recipient's number
  -- left to the chat pane unless there is no name.
  local compose_ui = require("whatsapp.ui.compose")
  local function compose_bar()
    compose_ui.update_winbar()
    return vim.api.nvim_eval_statusline(vim.wo[S.wins.compose].winbar, { winid = S.wins.compose, use_winbar = true })
  end
  local bar = compose_bar()
  check(bar.str:find("→ Alice", 1, true) ~= nil and bar.str:find("+111", 1, true) == nil, "compose names the recipient without the number: " .. bar.str)
  check(bar.str:match(":w send  g%? help %s*$") ~= nil and vim.wo[S.wins.compose].winbar:find("%=", 1, true) ~= nil, "compose keys sit on the right")
  S.chat_by_jid["111@s.whatsapp.net"].name = "111"
  check(compose_bar().str:find("→ +111", 1, true) ~= nil, "compose falls back to the number when there is no name")
  S.chat_by_jid["111@s.whatsapp.net"].name = "Alice"
  compose_ui.draft().reply_to = { from_me = false, sender_name = "Alice Fenwick", text = "", media_type = "document", filename = "route-plan.pdf" }
  bar = compose_bar()
  check(vim.startswith(bar.str, " ↳ Alice: [doc") and bar.str:find("→", 1, true) == nil, "a reply to a document replaces the recipient: " .. bar.str)
  local qwho, qsnip = format.quote_parts("Alice Fenwick", "", "document", "route-plan.pdf")
  check(qwho == "Alice" and qsnip == "[document route-plan.pdf]", "the reply names the sender's first name and the file")
  check(bar.str:match("q cancel  :w send  g%? help %s*$") ~= nil, "replying adds q cancel on the right")
  compose_ui.draft().reply_to.text = string.rep("a long quoted message ", 20)
  bar = compose_bar()
  check(bar.width <= vim.api.nvim_win_get_width(S.wins.compose) and bar.str:find("…", 1, true) ~= nil and vim.startswith(bar.str, " ↳ Alice: "), "a long quote is cut with … and the bar keeps its start")
  compose_ui.draft().reply_to = nil
  compose_ui.update_winbar()

  -- Quotes always say something: the text, or a tag for media without it.
  local fq = format.quote
  check(fq({ quoted_id = "x", quoted_sender = "Bram Okafor", quoted_media_type = "voice", quoted_filename = "audio.ogg" }) == "Bram · [voice]", "a reply to a voice note quotes a tag")
  check(fq({ quoted_id = "x", quoted_sender = "Bram Okafor", quoted_media_type = "image", quoted_filename = "image.jpg" }) == "Bram · [image]", "generic picture names are dropped from the quote")
  check(fq({ quoted_id = "x", quoted_sender = "me", quoted_text = "hi\nthere" }) == "You · hi there", "a quote of our own message says You, on one line")
  check(fq({ quoted_id = "x", quoted_text = "" }) == nil and fq({ quoted_text = "orphan" }) == nil, "nothing to quote, no quote line")

  -- The fake pushes a live message after the first messages.list.
  check(wait_for(function()
    local l = table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n")
    return l:find("pushed live", 1, true) ~= nil
  end), "pushed message appears in open chat")

  -- #25: a message in the open chat while the terminal is in the background
  -- stays unread until focus comes back, as on the phone.
  do
    local client = require("whatsapp.client")
    local real, reads = client.request, 0
    client.request = function(method, params, cb)
      if method == "chat.read" then
        reads = reads + 1
      end
      return real(method, params, cb)
    end
    local function push(id)
      client.dispatch(vim.json.encode({ event = "message", data = { chat_name = "Alice", message = {
        id = id, chat_jid = "111@s.whatsapp.net", sender = "111@s.whatsapp.net", sender_name = "Alice",
        text = "while away " .. id, ts = 1760400150, from_me = false } } }))
    end
    push("away0")
    check(reads == 1, "a message in the open chat is read while the terminal has focus")
    vim.api.nvim_exec_autocmds("FocusLost", {})
    push("away1")
    check(reads == 1, "a message in the open chat is not read while the terminal is in the background")
    vim.api.nvim_exec_autocmds("FocusGained", {})
    check(reads == 2, "it is read once the terminal has focus again")
    vim.api.nvim_exec_autocmds("FocusLost", {})
    vim.api.nvim_exec_autocmds("FocusGained", {})
    check(reads == 2, "focus coming back with nothing new sends no receipt")
    client.request = real
  end

  -- Compose and send via :w.
  vim.api.nvim_buf_set_lines(S.bufs.compose, 0, -1, false, { "from nvim" })
  vim.api.nvim_set_current_win(S.wins.compose)
  vim.cmd("write")
  check(wait_for(function()
    local l = table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n")
    return l:find("me: from nvim", 1, true) ~= nil
  end), ":w sends and echoes into the chat")
  check(vim.api.nvim_buf_get_lines(S.bufs.compose, 0, -1, false)[1] == "", "compose cleared after send")

  -- Replying means moving the cursor up to the quoted message; the sent
  -- message must still come into view, as on the phone.
  vim.api.nvim_win_set_cursor(S.wins.chat, { 1, 0 })
  vim.api.nvim_buf_set_lines(S.bufs.compose, 0, -1, false, { "after scrolling up" })
  vim.cmd("write")
  check(wait_for(function()
    local l = table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n")
    return l:find("after scrolling up", 1, true) ~= nil
  end), "second send echoes into the chat")
  check(vim.api.nvim_win_get_cursor(S.wins.chat)[1] == vim.api.nvim_buf_line_count(S.bufs.chat),
    "sending scrolls to the sent message even when the view was scrolled up")

  -- Drafts: a chat with unsent text says "draft" and moves to the top of the
  -- list, the latest edited first, and survives a restart.
  do
    local compose_ui = require("whatsapp.ui.compose")
    local list_lines = function() return vim.api.nvim_buf_get_lines(S.bufs.list, 0, -1, false) end
    local first_chat = function()
      for _, l in ipairs(list_lines()) do
        if l:find("Alice", 1, true) or l:find("Climbing", 1, true) or l:find("Cara", 1, true) then
          return l
        end
      end
    end
    check(first_chat():find("Alice", 1, true) ~= nil and first_chat():find("draft", 1, true) == nil, "the chat drops its draft marker once sent: " .. vim.inspect(list_lines()))
    compose_ui.draft("222@g.us").text = "half written @Ada"
    compose_ui.draft("222@g.us").mentions = { ["@Ada"] = "111@s.whatsapp.net" }
    compose_ui.draft("222@g.us").ts = os.time() - 60
    list.render()
    check(first_chat():find("Climbing", 1, true) ~= nil and first_chat():match(" draft$") ~= nil, "a chat with a draft moves to the top and says draft: " .. first_chat())
    vim.api.nvim_buf_set_lines(S.bufs.compose, 0, -1, false, { "typing to Alice" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = S.bufs.compose })
    check(wait_for(function() return first_chat():find("Alice", 1, true) ~= nil and first_chat():match(" draft$") ~= nil end, 1000),
      "typing makes the open chat the latest draft")
    compose_ui.save()
    local path = S.opts.store .. "/drafts.json"
    local saved = vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
    check(saved["222@g.us"].text == "half written @Ada" and saved["111@s.whatsapp.net"].text == "typing to Alice",
      "drafts are saved beside the store")
    check(vim.uv.fs_stat(path).mode % 512 == 384, "the drafts file is private to the user")
    S.drafts["222@g.us"] = nil
    compose_ui._reload()
    check(compose_ui.draft_text("222@g.us") == "half written @Ada" and S.drafts["222@g.us"].ts ~= nil, "drafts come back after a restart")
    check(vim.deep_equal(S.drafts["222@g.us"].mentions, { ["@Ada"] = "111@s.whatsapp.net" }), "a restored draft still knows who it mentions")
    check(vim.api.nvim_buf_get_lines(S.bufs.compose, 0, -1, false)[1] == "typing to Alice", "a draft being typed is not overwritten by the saved copy")
    compose_ui.clear("111@s.whatsapp.net")
    S.drafts["222@g.us"] = nil
    compose_ui.save()
    list.render()
    check(vim.fn.filereadable(path) == 0 and first_chat():find("draft", 1, true) == nil, "no drafts, no file and no marker")

    -- g/: one search over chats and contacts, as the phone's search bar.
    local items = wa.find_items({
      { jid = "333@s.whatsapp.net", name = "cara", phone = "333" },
      { jid = "999@lid", name = "Hidden", phone = "999" },
      { jid = "444@s.whatsapp.net", name = "", phone = "444" },
      { jid = "111@s.whatsapp.net", name = "Alice", phone = "111" },
    }, {
      { jid = "111@s.whatsapp.net", name = "Alice", is_group = false },
      { jid = "222@g.us", name = "Climbing", is_group = true, archived = true },
    })
    check(#items == 4 and items[1].jid == "111@s.whatsapp.net" and not items[1].new and items[2].jid == "222@g.us"
      and items[3].name == "+444" and items[3].new and items[4].name == "cara" and items[4].new,
      "chats come first in list order, then contacts without a chat by name, no lids or duplicates: " .. vim.inspect(items))
    local only = wa.find_items({ { jid = "333@s.whatsapp.net", name = "Cara", phone = "333" } }, { { jid = "111@s.whatsapp.net", name = "Alice" } }, "CAR")
    check(#only == 1 and only[1].jid == "333@s.whatsapp.net", "a query matches names without case")
    check(#wa.find_items({}, { { jid = "111@s.whatsapp.net", name = "Alice" } }, "111") == 1, "a query matches numbers too")

    local real_request = client.request
    client.request = function(method, params, cb)
      if method == "contacts.search" then
        return cb(nil, { { jid = "333@s.whatsapp.net", name = "Cara", phone = "333" } })
      end
      return real_request(method, params, cb)
    end
    for _, b in ipairs({ S.bufs.list, S.bufs.chat, S.bufs.compose }) do
      check(vim.fn.maparg("g/", "n", false, true).buffer == 1 or vim.api.nvim_buf_call(b, function()
        return vim.fn.maparg("g/", "n", false, true).buffer == 1
      end), "g/ is mapped in every pane")
    end
    local function search_buf()
      return vim.bo[vim.api.nvim_get_current_buf()].filetype == "whatsapp-search" and vim.api.nvim_get_current_buf() or nil
    end
    local function type_search(text)
      vim.api.nvim_buf_set_lines(search_buf(), 0, -1, false, { "Search: " .. text })
      vim.api.nvim_exec_autocmds("TextChangedI", { buffer = search_buf() })
    end
    local function list_rows()
      local out = list_lines()
      table.remove(out, 1)
      return out
    end
    vim.api.nvim_set_current_win(S.wins.list)
    wa.find()
    check(list.searching() and search_buf() ~= nil, "g/ opens a search prompt over the list")
    check(wait_for(function()
      local rows = list_rows()
      return #rows == 3 and rows[1]:find("Alice", 1, true) and rows[2]:find("Climbing", 1, true)
        and rows[3]:find("Cara", 1, true) and rows[3]:match(" new$")
    end, 1000), "the search lists chats, then contacts with no chat marked new: " .. vim.inspect(list_rows()))
    type_search("CAR")
    check(#list_rows() == 1 and list_rows()[1]:find("Cara", 1, true), "typing filters the list in place: " .. vim.inspect(list_rows()))
    list.search_accept()
    check(wait_for(function() return S.current == "333@s.whatsapp.net" end, 2000) and vim.api.nvim_get_current_win() == S.wins.compose,
      "<CR> on a contact with no chat opens it with compose focused")
    check(not list.searching() and list_lines()[1]:find("All", 1, true), "the full list comes back")
    vim.cmd("stopinsert")
    check(compose_bar().str:find("→ Cara", 1, true) ~= nil, "the new chat is named before it has any message")
    check(first_chat():find("Cara", 1, true) == nil, "a new chat with nothing typed is not listed")
    vim.api.nvim_buf_set_lines(S.bufs.compose, 0, -1, false, { "hello Cara" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = S.bufs.compose })
    check(wait_for(function() return first_chat():find("Cara", 1, true) ~= nil and first_chat():match(" draft$") ~= nil end, 1000),
      "once typed in, the new chat sits at the top as a draft")
    compose_ui.clear("333@s.whatsapp.net")
    S.drafts["333@s.whatsapp.net"] = nil
    -- From compose too; moving wraps, and an existing chat opens for reading.
    vim.api.nvim_set_current_win(S.wins.compose)
    wa.find()
    type_search("i")
    local before = vim.api.nvim_win_get_cursor(S.wins.list)[1]
    list.search_move(1)
    check(vim.api.nvim_win_get_cursor(S.wins.list)[1] == before + 1, "<C-n> moves the highlighted result")
    list.search_move(-1)
    list.search_accept()
    check(wait_for(function() return S.current == "111@s.whatsapp.net" end, 2000) and vim.api.nvim_get_current_win() == S.wins.chat,
      "an existing chat opens in the conversation pane")
    wa.find()
    type_search("zzz")
    check(list_rows()[1]:find("no chats or contacts match", 1, true) ~= nil, "a search with no match says so")
    list.close_search(true)
    check(not list.searching() and vim.api.nvim_get_current_win() == S.wins.list and #list_rows() == 2, "<Esc> brings the full list back")
    vim.cmd("WhatsApp cara")
    check(wait_for(function() return S.current == "333@s.whatsapp.net" end, 2000), ":WhatsApp <name> opens a single match straight away, contacts included")
    vim.cmd("stopinsert")
    S.drafts["333@s.whatsapp.net"] = nil
    vim.cmd("WhatsApp i")
    check(wait_for(function() return list.searching() end, 2000) and #list_rows() == 2, ":WhatsApp <name> with several matches opens the search prefilled")
    list.close_search(true)
    client.request = real_request
    -- Later checks hold on to this chat's message list; reopening fetches
    -- a new one, so put theirs back.
    local kept = S.messages["111@s.whatsapp.net"]
    S.messages["111@s.whatsapp.net"] = nil
    wa.open_chat("111@s.whatsapp.net")
    wait_for(function() return S.messages["111@s.whatsapp.net"] ~= nil end)
    S.messages["111@s.whatsapp.net"] = kept
    require("whatsapp.ui.chat").render()
  end

  -- Media hint sits on the target attachment: under the cursor, else the
  -- newest one. ]m / [m move between attachments.
  local chat = require("whatsapp.ui.chat")
  local hint_ns = vim.api.nvim_create_namespace("whatsapp_chat_hint")
  local function hint()
    local marks = vim.api.nvim_buf_get_extmarks(S.bufs.chat, hint_ns, 0, -1, { details = true })
    if not marks[1] then return nil end
    local parts = {}
    for _, c in ipairs(marks[1][4].virt_lines[1]) do parts[#parts + 1] = c[1] end
    return vim.trim(table.concat(parts)), marks[1][2] + 1
  end
  local msgs = S.messages["111@s.whatsapp.net"]
  local link = "https://example.com/" .. string.rep("abcdefghij", 12) .. "/end"
  table.insert(msgs, { id = "u1", chat_jid = "111@s.whatsapp.net", sender = "111@s.whatsapp.net",
    sender_name = "Alice", text = "look " .. link, ts = 1760400250, from_me = false })
  -- Bubbles wrap a long link inside the box; the lines layout leaves it to
  -- the window.
  S.opts.layout = "bubbles"
  chat.render()
  local link_marks = vim.tbl_filter(function(mk) return mk[4].url ~= nil end,
    vim.api.nvim_buf_get_extmarks(S.bufs.chat, vim.api.nvim_create_namespace("whatsapp_chat"), 0, -1, { details = true }))
  check(#link_marks > 1 and vim.iter(link_marks):all(function(mk) return mk[4].url == link end),
    "a wrapped link becomes terminal hyperlinks carrying the whole URL: " .. #link_marks)
  check(link_marks[1] and link_marks[1][4].hl_group == "WhatsAppLink", "links are underlined")

  -- #72: a colourscheme whose String is its DiffAdd background (onedark)
  -- would draw the name on an own bubble in the bubble's own colour.
  table.insert(msgs, { id = "u2", chat_jid = "111@s.whatsapp.net", sender = "me", sender_name = "me",
    text = "on my way", ts = 1760400260, from_me = true })
  local function me_label_hl()
    chat.render()
    local row = vim.iter(ipairs(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false)))
      :find(function(_, l) return l:find("╭─ me ", 1, true) end)
    local col = vim.api.nvim_buf_get_lines(S.bufs.chat, row - 1, row, false)[1]:find("me", 1, true) - 1
    for _, mk in ipairs(vim.api.nvim_buf_get_extmarks(S.bufs.chat, vim.api.nvim_create_namespace("whatsapp_chat"),
        { row - 1, 0 }, { row - 1, -1 }, { details = true })) do
      if mk[3] == col then
        return mk[4].hl_group
      end
    end
  end
  check(me_label_hl() == "WhatsAppMe", "the name on an own bubble keeps its colour when it reads well: " .. tostring(me_label_hl()))
  local saved = { vim.api.nvim_get_hl(0, { name = "WhatsAppMe" }), vim.api.nvim_get_hl(0, { name = "WhatsAppBubbleMe" }) }
  vim.api.nvim_set_hl(0, "WhatsAppMe", { fg = 0x98c379 })
  vim.api.nvim_set_hl(0, "WhatsAppBubbleMe", { fg = 0x282c34, bg = 0x98c379 })
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  local clash = me_label_hl()
  check(clash and vim.api.nvim_get_hl(0, { name = clash, link = false }).fg == 0x282c34,
    "the name on an own bubble takes the bubble's colour when its own would vanish: " .. tostring(clash))
  vim.api.nvim_set_hl(0, "WhatsAppMe", saved[1])
  vim.api.nvim_set_hl(0, "WhatsAppBubbleMe", saved[2])
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  table.remove(msgs)
  local opened
  local real_open = vim.ui.open
  vim.ui.open = function(u) opened = u end
  vim.api.nvim_set_current_win(S.wins.chat)
  vim.api.nvim_win_set_cursor(S.wins.chat, { link_marks[#link_marks][2] + 1, 0 })
  vim.api.nvim_feedkeys("gx", "x", false)
  check(opened == link, "gx on the last piece of a wrapped link opens the whole URL: " .. tostring(opened))
  opened = nil
  vim.api.nvim_set_current_win(S.wins.list)
  vim.api.nvim_feedkeys("gx", "x", false)
  check(opened == nil, "gx from the list still means media, not links")
  vim.ui.open = real_open
  table.remove(msgs)
  S.opts.layout = "lines"
  chat.render()
  check(hint() == nil, "no hint without media")
  table.insert(msgs, { id = "v1", chat_jid = "111@s.whatsapp.net", sender = "111@s.whatsapp.net",
    sender_name = "Alice", text = "", ts = 1760400300, from_me = false, media_type = "voice", filename = "audio.ogg", seconds = 3 })
  chat.render()
  vim.api.nvim_set_current_win(S.wins.chat)
  vim.cmd("normal! gg")
  chat.update_hint()
  local h, hrow = hint()
  check(h == "<CR> menu · gx open · [m ]m prev / next", "newest media carries the hint when the cursor is elsewhere: " .. tostring(h))
  check(hrow == vim.api.nvim_buf_line_count(S.bufs.chat), "hint hangs under the media message")
  local target = chat.media_target()
  check(target and target.id == "v1", "<CR> target falls back to the newest media")
  table.insert(msgs, { id = "t1", chat_jid = "111@s.whatsapp.net", sender = "111@s.whatsapp.net",
    sender_name = "Alice", text = "after", ts = 1760400400, from_me = false })
  table.insert(msgs, { id = "v2", chat_jid = "111@s.whatsapp.net", sender = "111@s.whatsapp.net",
    sender_name = "Alice", text = "", ts = 1760400500, from_me = false, media_type = "image", filename = "image.jpg", cached = true })
  chat.render()
  vim.cmd("normal! gg")
  chat.update_hint()
  check(select(1, hint()) == "<CR> menu · gx open · [m ]m prev / next", "hint keeps the same keys with several attachments")
  chat.next_media(1)
  check(chat.media_target().id == "v1", "]m from the top lands on the first attachment")
  chat.next_media(1)
  check(chat.media_target().id == "v2", "]m again lands on the second")
  chat.next_media(-1)
  check(chat.media_target().id == "v1", "[m goes back")
  vim.api.nvim_set_current_win(S.wins.chat)
  vim.cmd("normal! G")
  check(chat.message_under_cursor() and chat.message_under_cursor().id == "v2", "message_under_cursor maps the row to its message")
  vim.cmd("normal! gg")
  vim.api.nvim_set_current_win(S.wins.list)
  wa.next_media(1)
  check(vim.api.nvim_get_current_win() == S.wins.chat and chat.media_target().id == "v1", "]m from the list focuses the chat and moves")
  wa.ensure_compose()
  vim.api.nvim_set_current_win(S.wins.compose)
  wa.next_media(-1)
  check(vim.api.nvim_get_current_win() == S.wins.chat and chat.media_target().id == "v2", "[m from compose lands on the newest media")
  wa.next_media(1)
  check(vim.api.nvim_get_current_win() == S.wins.compose, "]m past the last media returns to compose")
  wa.next_media(1)
  check(vim.api.nvim_get_current_win() == S.wins.chat and chat.media_target().id == "v1", "]m from compose starts at the first media")
  check(vim.fn.maparg("<CR>", "n", false, true).buffer == 1 and vim.fn.maparg("gx", "n", false, true).buffer == 1,
    "chat has buffer-local <CR> and gx")
  local tag_line = vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false)
  check(table.concat(tag_line, "\n"):find("[voice 0:03 ⇣]", 1, true) ~= nil, "undownloaded media shows ⇣")
  check(table.concat(tag_line, "\n"):find("[image ✓]", 1, true) ~= nil, "cached media shows ✓")

  -- Right-to-left text in the panes: a search typed in logical order finds
  -- the reordered text, Y copies the message as written, and a Hebrew
  -- draft is written right to left.
  table.insert(msgs, { id = "rtl1", chat_jid = "111@s.whatsapp.net", sender = "111@s.whatsapp.net",
    sender_name = "Alice", text = "נתראה מחר ב-10", ts = 1760400600, from_me = false })
  chat.render()
  local rtl_row = #vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false)
  check(vim.api.nvim_buf_get_lines(S.bufs.chat, rtl_row - 1, rtl_row, false)[1]:find("10-ב רחמ הארתנ", 1, true) ~= nil,
    "the chat pane draws Hebrew right to left")
  vim.api.nvim_set_current_win(S.wins.chat)
  vim.cmd("normal! gg")
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("/מחר ב<CR>", true, false, true), "xt", false)
  check(vim.api.nvim_win_get_cursor(S.wins.chat)[1] == rtl_row, "/ finds Hebrew typed in logical order: "
    .. vim.inspect(vim.api.nvim_win_get_cursor(S.wins.chat)) .. " " .. vim.fn.getreg("/"))
  vim.cmd("normal! gg")
  vim.cmd("normal! n")
  check(vim.api.nvim_win_get_cursor(S.wins.chat)[1] == rtl_row, "n repeats the Hebrew search")
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(":let g:wa_typed = 'נועה'<CR>", true, false, true), "xt", false)
  check(vim.g.wa_typed == "נועה", "an Ex command with Hebrew runs as typed, not as a search: " .. tostring(vim.g.wa_typed))
  vim.fn.setreg('"', "")
  vim.api.nvim_feedkeys("Y", "x", false)
  check(vim.fn.getreg('"') == "נתראה מחר ב-10", "Y copies the message under the cursor as written: " .. vim.fn.getreg('"'))
  wa.ensure_compose()
  vim.api.nvim_buf_set_lines(S.bufs.compose, 0, -1, false, { "שלום" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = S.bufs.compose })
  check(vim.wo[S.wins.compose].rightleft, "a draft that starts in Hebrew is written right to left")
  vim.api.nvim_buf_set_lines(S.bufs.compose, 0, -1, false, { "hi שלום" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = S.bufs.compose })
  check(not vim.wo[S.wins.compose].rightleft, "a draft that starts in English stays left to right")
  vim.api.nvim_buf_set_lines(S.bufs.compose, 0, -1, false, { "שלום" })
  require("whatsapp.ui.compose").clear()
  check(not vim.wo[S.wins.compose].rightleft, "clearing the draft returns to left to right")
  local saved_name = S.chat_by_jid["111@s.whatsapp.net"].name
  S.chat_by_jid["111@s.whatsapp.net"].name = "נועה שחר"
  chat.render()
  local heb_bar = vim.api.nvim_eval_statusline(vim.wo[S.wins.chat].winbar, { winid = S.wins.chat, maxwidth = 1000 }).str
  check(heb_bar:find("רחש העונ  +111", 1, true) ~= nil, "the winbar draws a Hebrew name right to left and the number apart: " .. heb_bar)
  S.chat_by_jid["111@s.whatsapp.net"].name = saved_name
  table.remove(msgs)
  vim.fn.setreg("/", "")
  chat.render()

  -- Reactions arrive live, and r shows who reacted and can take ours back.
  local last_msg = msgs[#msgs]
  events["message.reacted"]({ chat_jid = "111@s.whatsapp.net", id = last_msg.id,
    reactions = { { emoji = "👍", count = 2, mine = true, who = { "Alice", "me" } } } })
  check(table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n"):find("👍 2", 1, true) ~= nil,
    "a live reaction shows on its message")
  local real_input, real_request = vim.ui.input, client.request
  local asked, sent_react
  vim.ui.input = function(opts, cb) asked = opts.prompt; cb("") end
  client.request = function(method, params, cb)
    if method ~= "message.react" then return real_request(method, params, cb) end
    sent_react = params
    cb(nil, {})
  end
  wa.react_to(last_msg)
  check(asked:find("👍 Alice, You", 1, true) ~= nil and asked:find("empty removes 👍", 1, true) ~= nil,
    "r names who reacted and offers to take ours back: " .. tostring(asked))
  check(sent_react and sent_react.emoji == "" and last_msg.reactions and #last_msg.reactions == 0,
    "an empty answer takes our reaction back")
  check(table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n"):find("👍 2", 1, true) == nil,
    "and the badge goes")
  wa.react_to(last_msg)
  check(asked:find("empty = " .. S.opts.default_reaction, 1, true) ~= nil and sent_react.emoji == S.opts.default_reaction,
    "without a reaction of ours, an empty answer sends the default")
  vim.ui.input, client.request = real_input, real_request
  last_msg.reactions = nil
  chat.render()

  -- Inline images: pure helpers first, then the kitty pipeline end to end
  -- against a two-pixel BMP, then tag mode leaves nothing behind.
  local images = require("whatsapp.ui.images")
  local img_ns = vim.api.nvim_create_namespace("whatsapp_images")
  local cols, rows = images.fit(800, 600, 60, 12, 9, 18)
  check(cols == 32 and rows == 12, "fit keeps the aspect inside the box: " .. cols .. "x" .. rows)
  check(select(1, images.fit(600, 800, 60, 12, 9, 18)) == 18, "fit narrows a tall image to the row limit")
  local fc, fr, crop = images.fit_fill(800, 600, 60, 20, 9, 18)
  check(fc == 60 and fr == 20 and crop and crop.h == 533 and crop.y == 33 and crop.w == 800, "fit_fill fills the width and centre-crops the overflow: " .. vim.inspect({ fc, fr, crop }))
  fc, fr, crop = images.fit_fill(600, 800, 60, 20, 9, 18)
  check(fc == 60 and fr == 20 and crop.h == 400 and crop.y == 200, "fit_fill crops a portrait to the row cap")
  fc, fr, crop = images.fit_fill(800, 100, 60, 20, 9, 18)
  check(fc == 60 and fr == 4 and crop == nil, "fit_fill leaves a wide image uncropped")
  fc, fr, crop = images.fit_fill(100, 50, 60, 20, 9, 18)
  check(fc == 12 and fr == 3 and crop == nil, "fit_fill does not blow up a small image")
  local png = "\137PNG\r\n\26\n" .. "\0\0\0\13IHDR" .. "\0\0\3\32" .. "\0\0\2\88"
  local pw, ph = images.png_size(png)
  check(pw == 800 and ph == 600, "png_size reads IHDR")
  check(images.png_size("not a png") == nil, "png_size rejects other data")
  local function bmp(w, h, pixels)
    local stride = math.ceil(w * 3 / 4) * 4
    local function u32(n) return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256) end
    local body = {}
    for y = h - 1, 0, -1 do
      local row = {}
      for x = 0, w - 1 do
        local r, g, b = unpack(pixels[y * w + x + 1])
        row[#row + 1] = string.char(b, g, r)
      end
      body[#body + 1] = table.concat(row) .. string.rep("\0", stride - w * 3)
    end
    local data = table.concat(body)
    return "BM" .. u32(54 + #data) .. u32(0) .. u32(54) .. u32(40) .. u32(w) .. u32(h) .. string.char(1, 0, 24, 0) .. string.rep("\0", 24) .. data
  end
  local pl = images.placeholder_lines(7, 3, 2, "  ")
  check(#pl == 2 and pl[1][2][2] == "WhatsAppImage7" and vim.fn.strchars(pl[1][2][1]) == 9, "placeholder_lines builds a cells x rows grid")
  check(vim.fn.hlexists("WhatsAppImage7") == 1, "placeholder highlight carries the image id")
  check(images.kitty_cmd({ a = "T", i = 5 }, "x") == "\27_Ga=T,i=5;x\27\\", "kitty_cmd formats an APC command")
  local chunks = images.kitty_chunks({ a = "T", i = 5, q = 2 }, string.rep("x", 3073))
  check(#chunks == 2 and vim.startswith(chunks[1], "\27_Ga=T,i=5,m=1,q=2;") and #chunks[1] == 4096 + #"\27_Ga=T,i=5,m=1,q=2;\27\\"
    and vim.startswith(chunks[2], "\27_Gm=0,q=2;"), "kitty_chunks splits at 4096 and keeps keys on the first chunk only")
  do
    local client = require("whatsapp.client")
    local real, calls = client.request, {}
    client.request = function(method, params, cb)
      if method ~= "media.download" then
        return real(method, params, cb)
      end
      calls[#calls + 1] = { id = params.id, cb = cb }
    end
    local prev = S.current
    S.current = "auto@s.whatsapp.net"
    local old = { id = "p1", chat_jid = S.current, media_type = "image", ts = 1 }
    local new = { id = "p2", chat_jid = S.current, media_type = "sticker", ts = 2 }
    images.auto_download(old)
    images.auto_download(new)
    images.auto_download({ id = "v1", chat_jid = S.current, media_type = "voice", ts = 3 })
    images.auto_download({ id = "p3", chat_jid = S.current, media_type = "image", ts = 4, cached = true })
    vim.wait(200, function() return #calls > 0 end, 10)
    check(#calls == 1 and calls[1].id == "p2", "auto download starts with the newest picture, one at a time")
    calls[1].cb(nil, { path = "/nonexistent/p2.webp" })
    vim.wait(200, function() return #calls > 1 end, 10)
    check(#calls == 2 and calls[2].id == "p1" and new.cached, "the next picture follows once the first lands")
    calls[2].cb("boom")
    images.auto_download(old)
    vim.wait(100, function() return #calls > 2 end, 10)
    check(#calls == 2, "no retry after a failure, and voice notes and cached pictures are never fetched")
    client.request = real
    S.current = prev
    vim.wait(150)
  end
  check(images.shrink_to(1512, 2016, 405, nil) == 540 and images.shrink_to(1512, 2016, 405, 360) == 360,
    "shrink_to bounds the longest side by the width, or by the whole box when fitting")
  check(images.shrink_to(300, 200, 405, 360) == nil, "shrink_to leaves a picture that already fits")
  check(images.near_view(10, 10, 40) and images.near_view(43, 10, 40) and not images.near_view(44, 10, 40)
    and not images.near_view(6, 10, 40), "near_view keeps a few lines of slack around the window")
  images.client_changed("ttys001 100")
  check(images.client_changed("ttys001 100") == false
    and images.client_changed("ttys010 200") == true and images.client_changed("ttys010 200") == false,
    "client_changed fires only when tmux hands Neovim another terminal")
  local one = images.kitty_chunks({ a = "T" }, "png")
  check(#one == 1 and one[1] == "\27_Ga=T,m=0;" .. vim.base64.encode("png") .. "\27\\", "small payload is one final chunk")
  check(images.wrap_tmux("\27_Ga=T\27\\") == "\27Ptmux;\27\27_Ga=T\27\27\\\27\\", "wrap_tmux doubles inner escapes")
  do
    local tried = {}
    local got = images.enable_passthrough(function(cmd)
      tried[#tried + 1] = cmd[#cmd]
      return true
    end)
    check(got == "all" and #tried == 1, "passthrough reaches the terminal while the pane is hidden")
    tried = {}
    got = images.enable_passthrough(function(cmd)
      tried[#tried + 1] = cmd[#cmd]
      return cmd[#cmd] == "on"
    end)
    check(got == "on" and table.concat(tried, ",") == "all,on", "tmux without passthrough all falls back to on")
  end
  check(images.terminal_supports_kitty({ TERM_PROGRAM = "ghostty" }) and images.terminal_supports_kitty({ KITTY_WINDOW_ID = "1" })
    and not images.terminal_supports_kitty({ TERM_PROGRAM = "iTerm.app", TERM = "xterm-256color" }), "terminal detection reads the environment")
  check(images.terminal_supports_kitty({ TERM_PROGRAM = "tmux", TERM = "xterm-256color", TMUX = "x" }, "ghostty 1.3.1 xterm-256color")
    and images.terminal_supports_kitty({ TERM_PROGRAM = "tmux", TERM = "xterm-256color", TMUX = "x" }, " xterm-kitty")
    and not images.terminal_supports_kitty({ TERM_PROGRAM = "tmux", TERM = "xterm-256color", TMUX = "x" }, "iTerm2 3.6.11 xterm-256color"),
    "inside tmux the outer client's reported terminal decides")

  local function image_marks()
    return vim.api.nvim_buf_get_extmarks(S.bufs.chat, img_ns, 0, -1, { details = true })
  end
  images._set_mode("tag")
  chat.render()
  check(#image_marks() == 0, "tag mode hangs nothing under the tag")
  local has_converter = vim.fn.executable("magick") == 1 or vim.fn.executable("convert") == 1 or vim.fn.executable("sips") == 1
  if has_converter then
    local fixture = vim.fn.tempname() .. ".bmp"
    local f = assert(io.open(fixture, "wb"))
    f:write(bmp(2, 2, { { 0, 0, 0 }, { 255, 255, 255 }, { 128, 128, 128 }, { 255, 0, 0 } }))
    f:close()
    msgs[#msgs].path = fixture
    images._set_mode("kitty")
    chat.render()
    check(wait_for(function()
      local ms = image_marks()
      return ms[1] and ms[1][4].virt_lines[1][2][2]:match("^WhatsAppImage%d+$") ~= nil
    end, 5000), "kitty mode converts to PNG and hangs a placeholder grid")
    local marks = image_marks()
    local kvl = marks[1][4].virt_lines
    check(#kvl >= 1 and #kvl <= 20 and vim.fn.strchars(kvl[1][2][1]) % 3 == 0, "placeholder rows are cell triplets")
    check(marks[1][2] + 1 == vim.api.nvim_buf_line_count(S.bufs.chat) and not marks[1][4].virt_lines_above, "lines layout hangs the rows under the message")
    S.opts.layout = "bubbles"
    chat.render()
    check(wait_for(function()
      local ms = image_marks()
      return ms[1] and ms[1][4].virt_lines_above == true
    end, 5000), "bubbles layout puts the rows above the footer")
    local bvl = image_marks()[1][4].virt_lines[1]
    local footer = vim.api.nvim_buf_get_lines(S.bufs.chat, image_marks()[1][2], image_marks()[1][2] + 1, false)[1]
    check(bvl[2][1] == "│ " and bvl[4][1]:match(" │$") ~= nil and bvl[2][2] == "WhatsAppBubble" and bvl[1][2] == nil, "picture rows carry the bubble's borders, the margin unfilled")
    check(vim.fn.strdisplaywidth(bvl[1][1] .. bvl[2][1] .. bvl[4][1]) + vim.fn.strchars(bvl[3][1]) / 3 == vim.fn.strdisplaywidth(footer), "picture rows are as wide as the box")
    S.opts.layout = "lines"
    -- Reopening a chat rebuilds its message objects without the path; the
    -- picture must survive that.
    local old_m = msgs[#msgs]
    msgs[#msgs] = { id = old_m.id, chat_jid = old_m.chat_jid, sender = old_m.sender, sender_name = old_m.sender_name,
      text = "", ts = old_m.ts, from_me = false, media_type = "image", filename = "image.jpg", cached = true }
    chat.render()
    check(wait_for(function() return #image_marks() > 0 end, 5000) and msgs[#msgs].path == fixture, "a rebuilt message without a path still shows its picture")
    -- View: the picture takes over the chat pane, q brings the chat back.
    vim.api.nvim_set_current_win(S.wins.list)
    wa.view_image(msgs[#msgs])
    check(S.view == msgs[#msgs] and vim.api.nvim_get_current_win() == S.wins.chat, "view takes the chat pane and focus")
    local placeholder = vim.fn.nr2char(0x10EEEE)
    check(wait_for(function()
      return table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n"):find(placeholder, 1, true) ~= nil
    end, 5000), "view fills the pane with the placeholder grid")
    check(vim.wo[S.wins.chat].winbar:find("q closes", 1, true) ~= nil, "view names its exit in the title")
    check(#image_marks() == 0, "no inline picture while viewing")
    vim.api.nvim_feedkeys("q", "x", false)
    check(S.view == nil and table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n"):find("hello", 1, true) ~= nil, "q restores the conversation")
    -- A video draws the thumbnail it carries, stretched to the bubble, with
    -- the play mark and duration under it; nothing is downloaded for it.
    local image_m = msgs[#msgs]
    local thumb = vim.fn.tempname() .. ".bmp"
    vim.fn.writefile(vim.fn.readblob(fixture), thumb)
    local video = { id = "vid1", chat_jid = image_m.chat_jid, sender = image_m.sender, sender_name = image_m.sender_name,
      text = "", ts = image_m.ts, from_me = false, media_type = "video", filename = "video.mp4", seconds = 12, thumb = thumb }
    msgs[#msgs] = video
    chat.render()
    check(wait_for(function()
      local ms = image_marks()
      return ms[1] and #ms[1][4].virt_lines > 1
    end, 5000), "a video with a thumbnail hangs a picture")
    local vvl = image_marks()[1][4].virt_lines
    check(vvl[#vvl][2][1] == "▶ 0:12" and vvl[1][2][2]:match("^WhatsAppImage%d+$") ~= nil,
      "the duration sits under the thumbnail: " .. vim.inspect(vvl[#vvl]))
    check(vim.fn.strchars(vvl[1][2][1]) / 3 > 2, "a two-pixel thumbnail is stretched past its own size")
    check(table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n"):find("[video video.mp4 0:12 ⇣]", 1, true) ~= nil,
      "the tag stays under the thumbnail")
    check(video.path == nil and not video.cached, "showing the thumbnail fetches nothing")
    S.opts.layout = "bubbles"
    chat.render()
    check(wait_for(function()
      local ms = image_marks()
      return ms[1] and ms[1][4].virt_lines_above == true
    end, 5000), "bubbles layout puts the thumbnail above the footer")
    local brow = image_marks()[1][4].virt_lines
    local bfoot = vim.api.nvim_buf_get_lines(S.bufs.chat, image_marks()[1][2], image_marks()[1][2] + 1, false)[1]
    local bcap = brow[#brow]
    check(bcap[3][1] == "▶ 0:12" and bcap[2][1] == "│ " and bcap[4][1]:match(" │$") ~= nil,
      "the duration row carries the bubble's borders")
    check(vim.fn.strdisplaywidth(bcap[1][1] .. bcap[2][1] .. bcap[3][1] .. bcap[4][1]) == vim.fn.strdisplaywidth(bfoot),
      "the duration row is as wide as the box")
    S.opts.layout = "lines"
    video.gif = true
    chat.render()
    check(wait_for(function()
      local ms = image_marks()
      return ms[1] ~= nil
    end, 5000) and image_marks()[1][4].virt_lines[#image_marks()[1][4].virt_lines][2][2]:match("^WhatsAppImage%d+$") ~= nil,
      "a GIF has no duration under it")
    check(images.poster_caption({ media_type = "video", thumb = "/x.jpg" }) == "▶"
      and images.poster_caption({ media_type = "video" }) == nil
      and images.poster_caption({ media_type = "image", thumb = "/x.jpg", seconds = 3 }) == nil,
      "poster_caption only for videos with a thumbnail")
    msgs[#msgs] = image_m
    msgs[#msgs].path = nil
    images._set_mode("tag")
    chat.render()
    check(#image_marks() == 0, "back to tag mode clears the rows")
    check(images.full(msgs[#msgs], 40, 20) == nil, "full is a no-op in tag mode")
  else
    io.stderr:write("skip: no image converter on this machine\n")
  end
  for _ = 1, 3 do table.remove(msgs) end
  chat.render()

  -- g? takes over the chat pane from any pane and hands focus back on close.
  vim.api.nvim_set_current_win(S.wins.list)
  wa.toggle_help()
  local help_text = table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n")
  check(S.help and vim.api.nvim_get_current_win() == S.wins.chat, "g? shows help in the chat pane and focuses it")
  check(help_text:find("conversation", 1, true) ~= nil and help_text:find(":WhatsApp login", 1, true) ~= nil, "help lists panes and commands")
  wa.toggle_help()
  local back_text = table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n")
  check(not S.help and vim.api.nvim_get_current_win() == S.wins.list, "closing help returns focus to the list")
  check(back_text:find("hello", 1, true) ~= nil, "closing help restores the conversation")
  -- Opening a chat while help is up dismisses it; the conversation wins.
  wa.toggle_help()
  vim.api.nvim_set_current_win(S.wins.list)
  wa.open_chat("111@s.whatsapp.net")
  local opened_text = table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n")
  check(not S.help and S.help_return == nil, "opening a chat clears the help flag")
  check(opened_text:find("hello", 1, true) ~= nil and opened_text:find("WhatsApp keys", 1, true) == nil, "opening a chat replaces help with the conversation")
  vim.api.nvim_set_current_win(S.wins.chat)

  -- Typing indicator: rows under the last message for the open chat only,
  -- cleared on pause.
  local function typing_shown()
    local last = vim.api.nvim_buf_get_lines(S.bufs.chat, -2, -1, false)[1] or ""
    return last:find("is typing", 1, true) ~= nil
  end
  events["typing"]({ chat = "222@g.us", sender = "333@s.whatsapp.net", sender_name = "Bob", state = "composing", media = "" })
  check(not typing_shown(), "typing in another chat is ignored")
  events["typing"]({ chat = "111@s.whatsapp.net", sender = "111@s.whatsapp.net", sender_name = "Alice", state = "composing", media = "" })
  check(typing_shown(), "typing shows under the open chat")
  check(vim.api.nvim_win_get_cursor(S.wins.chat)[1] == vim.api.nvim_buf_line_count(S.bufs.chat), "view follows the indicator")
  events["typing"]({ chat = "111@s.whatsapp.net", sender = "111@s.whatsapp.net", sender_name = "Alice", state = "paused", media = "" })
  check(not typing_shown() and S.typing == nil, "paused clears the indicator")
  check(S.available == true, "open chat marks the device online")

  -- ~ on the open chat flags it unread, mirrors to the bridge, and closes it.
  -- The fake's chats.list always reports Alice unread, so pin the local
  -- state first; the real bridge persists the flag.
  S.chat_by_jid["111@s.whatsapp.net"].unread = 0
  wa.toggle_unread("111@s.whatsapp.net")
  check(S.current == nil and S.chat_by_jid["111@s.whatsapp.net"].unread == 1, "toggle_unread flags and closes the open chat")
  check(vim.startswith(vim.api.nvim_buf_get_lines(S.bufs.list, 1, 2, false)[1], "1 "), "list shows the unread count")
  wa.toggle_unread("111@s.whatsapp.net")
  check(S.chat_by_jid["111@s.whatsapp.net"].unread == 0, "toggle_unread clears again")
  wa.set_unread("111@s.whatsapp.net", true)
  wa.set_unread("111@s.whatsapp.net", false)
  check(S.chat_by_jid["111@s.whatsapp.net"].unread == 0, "set_unread round-trips")
  vim.api.nvim_set_current_win(S.wins.list)
  wa.focus_next(1)
  check(vim.api.nvim_get_current_win() == S.wins.chat, "Tab moves list to chat")
  wa.focus_next(-1)
  check(vim.api.nvim_get_current_win() == S.wins.list, "S-Tab moves back")

  -- A second bridge on the same store is refused: one message, not a
  -- "bridge failed" plus a "bridge exited" pair.
  local notes, real_notify = {}, vim.notify
  vim.notify = function(msg) notes[#notes + 1] = msg end
  events["fatal"]({ error = "WhatsApp client already connected on pid 42" })
  events["exit"]({ code = 1, stderr = {} })
  check(#notes == 1 and notes[1]:find("pid 42", 1, true) ~= nil, "refused start notifies once with the holder pid")
  check(S.fatal ~= nil, "refused start is remembered for the splash")
  events["ready"]({ paired = true, connected = false })
  check(S.fatal == nil, "ready clears the refusal")

  -- Another client taking the session is a disconnect the bridge reports;
  -- the editor must stop claiming it is connected.
  notes = {}
  events["disconnected"]({ reason = "replaced" })
  check(S.status.connected == false and S.replaced, "replaced session shows as disconnected")
  check(#notes == 1 and notes[1]:find("another client", 1, true) ~= nil, "replaced session warns once")
  events["connected"]()
  check(S.status.connected and not S.replaced, "reconnect clears the takeover")
  vim.notify = real_notify

  require("test.security")(check, events)

  -- pair.qr renders the code in the chat pane splash, pair.ok clears it.
  wa.pair()
  check(S.pairing == true, "pair shows the connecting state until the code arrives")
  check(wait_for(function()
    for _, l in ipairs(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false)) do
      if l:find("█▀▀▀█ ▄ █▀▀▀█", 1, true) then return true end
    end
    return false
  end), "QR code renders in the chat pane")
  check(vim.api.nvim_win_get_cursor(S.wins.chat)[1] == 1, "QR view starts at the top")
  events["pair.ok"]()
  check(S.qr == nil and not S.pairing and S.status.paired == true, "pair.ok clears the QR code")

  -- Each open rebuilds the layout; its handlers must not pile up.
  local function layout_handlers(event)
    local ok, list = pcall(vim.api.nvim_get_autocmds, { group = "WhatsAppLayout", event = event })
    return ok and #list or 0
  end
  for _ = 1, 3 do
    wa.close()
    wa.open()
  end
  check(layout_handlers("FocusGained") == 1 and layout_handlers("VimResized") == 1, "reopening keeps one copy of each layout handler")

  -- A hidden tab skips renders and list refreshes, then catches up when
  -- it is back on screen.
  local wa_tab = S.tab
  vim.cmd("tabnew")
  local other_tab = vim.api.nvim_get_current_tabpage()
  local chat_tick = vim.api.nvim_buf_get_changedtick(S.bufs.chat)
  require("whatsapp.ui.chat").render()
  events["chats.changed"]()
  check(vim.api.nvim_buf_get_changedtick(S.bufs.chat) == chat_tick and S.stale.chat and S.stale.chats,
    "hidden tab defers the chat render and the list refresh")
  local list_tick = vim.api.nvim_buf_get_changedtick(S.bufs.list)
  vim.api.nvim_set_current_tabpage(wa_tab)
  check(vim.api.nvim_buf_get_changedtick(S.bufs.chat) > chat_tick and not S.stale.chat, "returning to the tab renders the chat")
  check(wait_for(function() return vim.api.nvim_buf_get_changedtick(S.bufs.list) > list_tick end) and not S.stale.chats,
    "returning to the tab refreshes the list")
  vim.api.nvim_set_current_tabpage(other_tab)
  vim.cmd("tabclose")

  -- The panes switch like one buffer: a file opened in any of them takes
  -- the whole view, and going back to the WhatsApp buffer rebuilds it.
  check(S.opts.open == "tab", "WhatsApp opens in a new tab unless asked otherwise")
  S.opts.open = "window"
  wa.close()
  vim.cmd("silent! only")
  vim.o.columns = 160
  local file, file2 = vim.fn.tempname(), vim.fn.tempname()
  vim.fn.writefile({ "one", "two" }, file)
  vim.fn.writefile({ "three" }, file2)
  -- Buffers are named by their real path; on macOS the temporary directory
  -- sits behind a link (/var is /private/var), so compare real paths.
  file, file2 = vim.uv.fs_realpath(file), vim.uv.fs_realpath(file2)
  vim.cmd("edit " .. file)
  vim.cmd("setlocal number nowrap")
  vim.cmd("rightbelow vsplit " .. file2)
  local side = vim.api.nvim_get_current_win()
  vim.cmd("wincmd p")
  local tabs, side_width = #vim.api.nvim_list_tabpages(), vim.api.nvim_win_get_width(side)
  local function settle() vim.wait(60, function() return false end) end
  local function keys_in(k)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(k, true, false, true), "xt", false)
    settle()
  end
  local function pane_count() return #vim.api.nvim_tabpage_list_wins(0) end
  wa.open()
  check(#vim.api.nvim_list_tabpages() == tabs and S.visible(), ":WhatsApp opens in the current window, not a tab")
  wa.open_chat("111@s.whatsapp.net")
  check(wait_for(function() return S.messages["111@s.whatsapp.net"] ~= nil end), "a chat opens in the window layout")
  settle()
  check(pane_count() == 4 and vim.api.nvim_win_get_width(side) == side_width, "the panes leave other splits alone")
  check(vim.bo[S.bufs.chat].buflisted and vim.bo[S.bufs.chat].buftype ~= "nofile" and not vim.bo[S.bufs.chat].modified,
    "buffer pickers can list the view, and it never counts as unsaved")
  local long = S.messages["111@s.whatsapp.net"]
  for i = 1, 60 do
    long[#long + 1] = { id = "fill" .. i, chat_jid = "111@s.whatsapp.net", sender = "x", sender_name = "Alice",
      text = "line " .. i, ts = 1760401000 + i, from_me = false }
  end
  require("whatsapp.ui.chat").render()
  vim.api.nvim_buf_set_lines(S.bufs.compose, 0, -1, false, { "half a draft" })
  for _, pane in ipairs({ "list", "chat", "compose" }) do
    vim.api.nvim_win_call(S.wins.chat, function() vim.fn.winrestview({ lnum = 12, topline = 8, col = 0 }) end)
    vim.api.nvim_set_current_win(S.wins[pane])
    vim.cmd("buffer " .. vim.fn.bufnr(file))
    settle()
    local w = vim.api.nvim_get_current_win()
    check(pane_count() == 2 and vim.api.nvim_buf_get_name(0) == file and not S.layout_valid(),
      "a file opened in the " .. pane .. " pane takes the whole view")
    check(vim.api.nvim_win_get_width(w) + 1 + side_width == vim.o.columns and vim.api.nvim_win_get_width(side) == side_width,
      "it gets the view's full width from the " .. pane .. " pane")
    check(vim.wo[w].winbar == "" and not vim.wo[w].rightleft and not vim.wo[w].winfixwidth and not vim.wo[w].winfixheight,
      "no pane option leaks into the file from the " .. pane .. " pane")
    check(S.available == false, "switching away goes offline")
    keys_in("<C-^>")
    check(S.visible() and pane_count() == 4 and vim.api.nvim_get_current_win() == S.wins[pane],
      "<C-^> brings the view back with focus in the " .. pane .. " pane")
    local v = vim.api.nvim_win_call(S.wins.chat, vim.fn.winsaveview)
    check(v.lnum == 12 and v.topline == 8, "the conversation keeps its scroll position: " .. v.lnum .. "/" .. v.topline)
    check(compose_ui.text() == "half a draft", "the draft is still there")
    keys_in("<C-^>")
    check(not S.layout_valid() and vim.api.nvim_buf_get_name(0) == file, "<C-^> in the " .. pane .. " pane goes to the file")
    vim.cmd("buffer WhatsApp")
    settle()
    check(S.visible() and pane_count() == 4, ":b WhatsApp brings the view back")
  end
  vim.cmd("edit " .. file2)
  settle()
  check(not S.layout_valid() and pane_count() == 2, "a file already shown elsewhere also takes the view")
  vim.cmd("buffer WhatsApp")
  settle()
  -- A float over a pane, and a split of one, leave the view in place.
  local float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true,
    { relative = "editor", row = 1, col = 1, width = 10, height = 2 })
  settle()
  check(S.visible() and S.win_valid("list") and S.win_valid("compose"), "a float does not disturb the view")
  vim.api.nvim_win_close(float, true)
  vim.api.nvim_set_current_win(S.wins.chat)
  local chat_win = S.wins.chat
  vim.cmd("split")
  vim.cmd("wincmd p")
  vim.cmd("wincmd p")
  settle()
  check(S.wins.chat == chat_win and S.visible(), "splitting the chat pane does not move the view")
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.w[w].whatsapp_split then vim.api.nvim_win_close(w, true) end
  end
  -- Opening the buffer in another window moves the view there.
  vim.api.nvim_set_current_win(side)
  vim.cmd("buffer WhatsApp")
  settle()
  check(S.visible() and S.wins.chat == side and #vim.fn.win_findbuf(S.bufs.chat) == 1, "the view moves to the window that asks for it")
  -- :bdelete closes the view; the next open starts from a fresh buffer.
  vim.api.nvim_set_current_win(S.wins.chat)
  vim.cmd("bdelete")
  settle()
  check(not S.layout_valid() and pane_count() == 1, ":bdelete closes every pane: " .. pane_count())
  wa.open()
  settle()
  check(S.visible(), "it opens again after :bdelete")
  vim.api.nvim_set_current_win(S.wins.chat)
  check(vim.fn.maparg("R", "n", false, true).buffer == 1, "with its keys")
  vim.cmd("quit")
  settle()
  check(not S.layout_valid() and pane_count() == 1 and vim.bo.filetype ~= "whatsapp-chats",
    ":q in the chat pane closes the view and keeps Neovim open")
  vim.cmd("edit " .. file)
  wa.open()
  wa.close()
  check(pane_count() == 1 and vim.api.nvim_buf_get_name(0) == file and not vim.bo[S.bufs.chat].buflisted
    and vim.wo.number and not vim.wo.wrap, "closing returns to the file with its own window options")
  S.opts.open = "tab"
  wa.open()
  check(#vim.api.nvim_list_tabpages() == tabs + 1, 'open = "tab" opens a tab')
  wa.close()
  check(#vim.api.nvim_list_tabpages() == tabs and vim.api.nvim_buf_get_name(0) == file, "and closing closes it")
  S.opts.open = "window"
  wa.open()
  -- Mentions: "@" in a group completes a member's name, and :w sends the
  -- "@<user>" WhatsApp expects with the JIDs it mentions.
  do
    local client = require("whatsapp.client")
    local compose = require("whatsapp.ui.compose")
    local real, sent = client.request, nil
    local group = "120363000000000001@g.us"
    client.request = function(method, params, cb)
      if method == "group.members" then
        return cb(nil, {
          { jid = "111111111111111@lid", name = "Ana" },
          { jid = "222222222222222@lid", name = "Ana Rita" },
          { jid = "351910000000@s.whatsapp.net", name = "Joana" },
        })
      elseif method == "message.send" then
        sent = params
        return cb(nil, { id = "m1", chat_jid = group, sender = "me", sender_name = "me", text = "x", ts = 1, from_me = true })
      end
      return real(method, params, cb)
    end
    -- Neovim's default completeopt, as a user without a completion plugin
    -- has it.
    local prev, opt = S.current, vim.o.completeopt
    vim.o.completeopt = "menu,popup"
    S.current = group
    local buf = compose.ensure_buf(group)
    check(vim.bo[buf].omnifunc ~= "" and #compose.draft(group).members == 3, "a group compose buffer completes members")
    check(vim.bo[buf].completeopt:find("noselect", 1, true) ~= nil, "typing @ inserts nothing until a member is picked")
    vim.cmd("tabnew")
    vim.api.nvim_win_set_buf(0, buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "mail a@" })
    vim.api.nvim_win_set_cursor(0, { 1, 7 })
    check(compose.omnifunc(1, "") == -3, "an @ inside a word, as in an email address, completes nothing")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "mail" })
    vim.api.nvim_feedkeys(vim.keycode("A a@b.c<Esc>"), "x", false)
    check(vim.api.nvim_get_current_line() == "mail a@b.c" and compose.draft(group).mentions == nil, "typing an email address stays as typed")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "hi" })
    vim.api.nvim_feedkeys(vim.keycode("A @Ana<C-n><C-n><C-y> and @Jo<C-n><C-y> and @Ana<C-n><C-y>!<Esc>"), "x", false)
    check(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == "hi @Ana Rita and @Joana and @Ana!",
      "choosing a member inserts @Name")
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    local items = compose.omnifunc(0, "@rita")
    check(#items == 1 and items[1].word == "@Ana Rita", "the list narrows to names containing what was typed")
    wa.send_compose(group)
    check(sent and sent.text == "hi @222222222222222 and @351910000000 and @111111111111111!",
      "sending swaps each name for the number WhatsApp expects, longest name first")
    table.sort(sent and sent.mentions or {})
    check(sent and vim.deep_equal(sent.mentions, { "111111111111111@lid", "222222222222222@lid", "351910000000@s.whatsapp.net" }),
      "sending lists everyone mentioned")
    check(compose.draft(group).mentions == nil, "a sent draft forgets its mentions")
    local direct = compose.ensure_buf("333@s.whatsapp.net")
    check(vim.bo[direct].omnifunc == "", "direct chats have nobody to mention")
    vim.cmd("tabclose")
    vim.o.completeopt = opt
    client.request = real
    S.current = prev
  end

  -- logout closes the view, forgets the session and stops the bridge.
  wa.logout()
  check(wait_for(function() return not client.running() end), "logout stops the bridge")
  check(not S.layout_valid() and S.status.paired == false, "logout closes the tab and clears paired state")
  check(S.current == nil and next(S.messages) == nil and #S.chats == 0 and next(S.drafts) == nil,
    "logout forgets the open chat, messages, chats and drafts")

  -- :WhatsApp login is what people type after logout; it pairs, and the
  -- pane shows the QR code, not the last chat of the old session.
  vim.cmd("WhatsApp login")
  check(wait_for(function() return S.qr ~= nil end), ":WhatsApp login starts pairing")
  local relinked = table.concat(vim.api.nvim_buf_get_lines(S.bufs.chat, 0, -1, false), "\n")
  check(relinked:find("hello", 1, true) == nil, "reopening after logout shows no old messages")
  events["pair.ok"]()

  wa.close()
  check(not S.layout_valid(), "close tears down the tab")
  check(layout_handlers("FocusGained") == 0, "close removes the layout handlers")
  client.stop()

  if failures > 0 then
    io.stderr:write(failures .. " failure(s)\n")
    vim.cmd("cquit 1")
  end
  io.stderr:write("all passed\n")
end
