-- Pure functions that turn bridge rows into buffer lines plus highlight
-- spans. Kept free of editor calls so they are easy to test.
local M = {}
local text = require("whatsapp.text")
local bidi = require("whatsapp.bidi")

-- A name, or a quoted snippet: cut to width in logical order first, so the
-- end of the text is what goes, then put in display order on its own, so
-- it never trades places with what stands beside it.
local function label(s, width)
  if width then
    s = text.fit(s, math.max(0, width))
  end
  return bidi.visual(s)
end

local function pad_right(s, width)
  local len = vim.fn.strdisplaywidth(s)
  if len >= width then
    return text.fit(s, width)
  end
  return s .. string.rep(" ", width - len)
end

local function day_of(ts)
  return os.date("%Y-%m-%d", ts)
end

function M.short_time(ts)
  if ts == 0 then
    return ""
  end
  if day_of(ts) == day_of(os.time()) then
    return os.date("%H:%M", ts)
  end
  return os.date("%d %b", ts)
end

-- Chat list: "3 Name              12:40", or "● Name              12:40" with
-- show_counts off. The count replaces the dot rather than sitting by the
-- time, so the eye finds unread chats down one column. The column is as
-- wide as the widest count shown, so a list of single digits keeps the
-- dot's width. Counts from a history sync are approximate, so they stop at
-- 99+. A chat with an unsent draft says "draft" where the time goes, as
-- the phone's list does, and a contact with no chat (in a search) says
-- "new". Returns lines, jids per line, which lines are unread, the byte
-- span of each count, the display width of the left column and the byte
-- span and highlight of each "draft" or "new".
function M.chat_list(chats, width, show_counts)
  local lines, jids, unread, counts, drafts = {}, {}, {}, {}, {}
  local marks, gutter = {}, 1
  for i, c in ipairs(chats) do
    if c.unread <= 0 then
      marks[i] = ""
    elseif show_counts then
      marks[i] = c.unread > 99 and "99+" or tostring(c.unread)
    else
      marks[i] = "●"
    end
    gutter = math.max(gutter, vim.fn.strdisplaywidth(marks[i]))
  end
  for i, c in ipairs(chats) do
    local mark = marks[i]
    local pad = string.rep(" ", gutter - vim.fn.strdisplaywidth(mark))
    local right = c.draft and "draft" or c.new and "new" or M.short_time(c.last_ts)
    local name_width = math.max(4, width - gutter - 1 - #right - 1)
    local name = label(text.name(c.name ~= "" and c.name or c.jid), name_width)
    lines[i] = pad .. mark .. " " .. pad_right(name, name_width) .. " " .. right
    jids[i] = c.jid
    unread[i] = c.unread > 0
    if show_counts and mark ~= "" then
      counts[i] = { #pad, #pad + #mark }
    end
    if c.draft or c.new then
      drafts[i] = { #lines[i] - #right, #lines[i], c.draft and "WhatsAppDraft" or "Comment" }
    end
  end
  return lines, jids, unread, counts, gutter, drafts
end

function M.duration(seconds)
  return string.format("%d:%02d", math.floor(seconds / 60), seconds % 60)
end
local duration = M.duration

-- Voice note levels (0-100) as a row of block characters. Buckets take the
-- loudest sample so the shape stays spiky, and levels are scaled to the
-- loudest point in the clip so quiet notes still show a shape.
function M.waveform(levels, cols)
  local blocks = { "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" }
  if not levels or #levels == 0 then
    return ""
  end
  cols = math.min(cols, #levels)
  local peak = 1
  for _, v in ipairs(levels) do
    peak = math.max(peak, v)
  end
  local out = {}
  for i = 1, cols do
    local lo = math.floor((i - 1) * #levels / cols) + 1
    local hi = math.floor(i * #levels / cols)
    local v = 0
    for j = lo, math.max(lo, hi) do
      v = math.max(v, levels[j] or 0)
    end
    out[i] = blocks[math.max(1, math.ceil(v / peak * #blocks))]
  end
  return table.concat(out)
end

-- Reactions as the phone's badge shows them: up to three emoji, most used
-- first, and the total when more than one person reacted. nil when none.
function M.reaction_badge(m)
  local rs = m.reactions
  if not rs or #rs == 0 then
    return nil
  end
  local shown, total = {}, 0
  for i, r in ipairs(rs) do
    if i <= 3 then
      -- A reaction is one emoji on the phone, but the text comes from the
      -- sender; a long one would push the badge past the bubble's edge.
      shown[#shown + 1] = text.fit(text.single_line(r.emoji), 4)
    end
    total = total + (r.count or 1)
  end
  return table.concat(shown) .. (total > 1 and (" " .. total) or "")
end

local function media_tag(m)
  if m.media_type == nil or m.media_type == "" then
    return nil
  end
  local parts = { m.media_type }
  -- Generic names say nothing: voice notes are always audio.ogg and phone
  -- photos arrive as image.jpg. A real filename is worth the space.
  local generic = m.media_type == "voice" or (m.filename or ""):match("^image%.%w+$") ~= nil
  if not generic and m.filename and m.filename ~= "" then
    parts[#parts + 1] = text.name(m.filename)
  end
  if m.seconds and m.seconds > 0 then
    parts[#parts + 1] = duration(m.seconds)
  end
  if m.media_type == "voice" then
    local wave = M.waveform(m.waveform, 12)
    if wave ~= "" then
      parts[#parts + 1] = wave
    end
  end
  parts[#parts + 1] = m.cached and "✓" or "⇣"
  return "[" .. table.concat(parts, " ") .. "]"
end

local function dw(s)
  return vim.fn.strdisplaywidth(s)
end

local generic_names = { image = true, audio = true, video = true, sticker = true, document = true }

-- What a reply quotes, as the phone's quote strip shows it: the sender's
-- first name, and the text or, when there is none, a media tag, so a reply
-- to a voice note or document still says what it answered. Returns
-- who, snippet; who is nil when the bridge did not say.
function M.quote_parts(sender, body, media, filename)
  local snippet = (text.single_line(body or ""):gsub("%s+", " "))
  if snippet == "" and media and media ~= "" then
    -- Generic names (audio.ogg, image.jpg, sticker.webp) say nothing.
    local name = filename or ""
    local kind = name:match("^(%a+)%.%w+$")
    if media == "voice" or (kind and generic_names[kind]) then
      name = ""
    end
    snippet = "[" .. media .. (name ~= "" and (" " .. text.name(name)) or "") .. "]"
  end
  if snippet == "" then
    return nil, nil
  end
  local who
  if sender == "me" then
    who = "You"
  elseif sender and sender ~= "" then
    who = text.name(sender):match("^%S+")
  end
  return who, snippet
end

-- What a reply's quote line says, "who · snippet", or nil when there is
-- nothing to quote. Cut to width when given.
function M.quote(m, width)
  if not m.quoted_id or m.quoted_id == "" then
    return nil
  end
  local who, snippet = M.quote_parts(m.quoted_sender, m.quoted_text, m.quoted_media_type, m.quoted_filename)
  if not snippet then
    return nil
  end
  local head = who and (label(who) .. " · ") or ""
  if width and dw(head) >= width then
    return text.fit(head, width)
  end
  return head .. label(snippet, width and (width - dw(head)))
end

-- Word-wrap text to a display width, paragraph by paragraph. Words longer
-- than the width are split by character. first, when given, is the room
-- left on the first line beside something already there (a media tag); an
-- empty first line means nothing fitted beside it. Also returns each
-- line's paragraph direction, "R" or "L", from its first strong letter.
local function wrap(text, width, first)
  local out, dirs = {}, {}
  for para in (text .. "\n"):gmatch("(.-)\n") do
    local dir = bidi.direction(para) or "L"
    local line, cap = "", first or width
    first = nil
    local function emit(l)
      out[#out + 1] = l
      dirs[#out] = dir
      cap = width
    end
    for word in para:gmatch("%S+") do
      if line == "" and cap < width and dw(word) > cap then
        emit("")
      end
      while dw(word) > cap do
        if line ~= "" then
          emit(line)
          line = ""
        end
        emit(vim.fn.strcharpart(word, 0, cap))
        word = vim.fn.strcharpart(word, cap)
      end
      if line == "" then
        line = word
      elseif dw(line) + 1 + dw(word) <= cap then
        line = line .. " " .. word
      else
        emit(line)
        line = word
      end
    end
    emit(line)
  end
  return out, dirs
end

-- The text of a message as rows: { lead, text, rtl }. lead is the media
-- tag, kept left to right at the start of its rows; text is in logical
-- order. The tag leads the first paragraph as before, and each paragraph
-- keeps its own direction, as on the phone.
local function body_rows(m, tag, width)
  local rows = {}
  local lead
  if tag then
    local tl = wrap(tag, width)
    lead = table.remove(tl)
    for _, l in ipairs(tl) do
      rows[#rows + 1] = { lead = l, text = "" }
    end
  end
  local body = m.text or ""
  if lead and body == "" then
    rows[#rows + 1] = { lead = lead, text = "" }
    return rows
  end
  local lines, dirs = wrap(body, width, lead and (width - dw(lead) - 1))
  for i, l in ipairs(lines) do
    rows[#rows + 1] = { lead = i == 1 and lead or "", text = l, rtl = dirs[i] == "R" }
  end
  return rows
end

-- A row in display order, and the part of it before the text (the tag and
-- its space), where a right-to-left row takes its padding.
local function row_text(r)
  local vis = bidi.visual(r.text, r.rtl and "R" or "L")
  local before = r.lead
  if r.lead ~= "" and vis ~= "" then
    before = r.lead .. " "
  end
  return before .. vis, before
end

-- A row padded to width: left-aligned, or right-aligned when its
-- paragraph is right-to-left and reordered here.
local function aligned(r, width)
  local s, before = row_text(r)
  local gap = string.rep(" ", math.max(0, width - dw(s)))
  if r.rtl and bidi.enabled then
    return before .. gap .. s:sub(#before + 1)
  end
  return s .. gap
end

local function centered(text, width)
  local pad = math.max(0, math.floor((width - dw(text)) / 2))
  return string.rep(" ", pad) .. text
end

-- Bubble layout: each message in a box, incoming on the left, own messages
-- on the right. Returns the same triple as M.conversation.
-- image_cols(m) may return the width in cells of a picture that will hang
-- inside m's bubble, so the box is drawn wide enough to frame it.
function M.bubbles(messages, is_group, width, image_cols)
  local lines, owners, spans = {}, {}, {}
  local last_day = nil
  local max_box = math.max(24, math.floor(width * 0.7))
  local inner_max = max_box - 4
  -- from: first byte of the bubble. Its fill stops at the box so own
  -- messages read as bubbles rather than full-width bands.
  local function add(text, owner, group, from)
    lines[#lines + 1] = text
    owners[#lines] = owner
    if group then
      spans[#spans + 1] = from and { #lines - 1, from, #text, group } or { #lines - 1, 0, -1, group }
    end
    return #lines
  end
  for _, m in ipairs(messages) do
    local day = day_of(m.ts)
    if day ~= last_day then
      if #lines > 0 then
        add("", nil)
      end
      add(centered("── " .. os.date("%a %d %b %Y", m.ts) .. " ──", width), nil, "WhatsAppSeparator")
      last_day = day
    end
    local who = label(text.name(m.from_me and "me" or (m.sender_name ~= "" and m.sender_name or m.sender)), inner_max - 1)
    -- The phone marks an edited message beside its time.
    local time = (m.edited and "edited " or "") .. os.date("%H:%M", m.ts)
    local tag = media_tag(m)
    local quote = M.quote(m, inner_max - 2)
    if quote then
      quote = "↳ " .. quote
    end
    local rows = body_rows(m, tag, inner_max)
    local badge = M.reaction_badge(m)
    -- The footer holds the badge on the left and the time on the right.
    local foot_need = #time + 2 + (badge and (dw(badge) + 3) or 0)
    local inner = math.min(inner_max, math.max(dw(who) + 2, foot_need, 8))
    if quote then
      inner = math.max(inner, dw(quote))
    end
    for _, r in ipairs(rows) do
      inner = math.max(inner, dw((row_text(r))))
    end
    local pic = image_cols and image_cols(m)
    if pic then
      inner = math.max(inner, pic)
    end
    inner = math.min(inner, inner_max)
    local box_w = inner + 4
    local indent = m.from_me and string.rep(" ", math.max(0, width - box_w - 1)) or ""
    local bubble = m.from_me and "WhatsAppBubbleMe" or "WhatsAppBubble"

    add("", nil)
    local head = indent .. "╭─ " .. who .. " " .. string.rep("─", inner - dw(who) - 1) .. "╮"
    local n = add(head, m, bubble, #indent)
    spans[#spans + 1] = { n - 1, #indent + #"╭─ ", #indent + #"╭─ " + #who, m.from_me and "WhatsAppMe" or "WhatsAppSender" }
    local left = #indent + #"│ "
    if quote then
      local n2 = add(indent .. "│ " .. quote .. string.rep(" ", inner - dw(quote)) .. " │", m, bubble, #indent)
      spans[#spans + 1] = { n2 - 1, left, left + #quote, "WhatsAppQuote" }
    end
    for _, r in ipairs(rows) do
      local n2 = add(indent .. "│ " .. aligned(r, inner) .. " │", m, bubble, #indent)
      if r.lead ~= "" then
        spans[#spans + 1] = { n2 - 1, left, left + #r.lead, "WhatsAppMedia" }
      end
    end
    local foot_prefix = indent .. "╰" .. string.rep("─", inner - #time - 1) .. " "
    if badge then
      local start = indent .. "╰─ "
      foot_prefix = start .. badge .. " " .. string.rep("─", math.max(1, inner - #time - dw(badge) - 4)) .. " "
      spans[#spans + 1] = { #lines, #start, #start + #badge, "WhatsAppReaction" }
    end
    local n3 = add(foot_prefix .. time .. " ─╯", m, bubble, #indent)
    spans[#spans + 1] = { n3 - 1, #foot_prefix, #foot_prefix + #time, "WhatsAppTime" }
  end
  return lines, owners, spans
end

-- Typing indicator as an incoming bubble whose body is one to three dots,
-- frame cycling 1..3. Same box rules as M.bubbles so it lines up.
function M.typing_bubble(who, frame, width)
  local max_box = math.max(24, math.floor(width * 0.7))
  local inner_max = max_box - 4
  who = label(text.name(who), inner_max - 1)
  local dots = string.rep("·", ((frame - 1) % 3) + 1)
  local inner = math.min(inner_max, math.max(dw(who) + 2, 8))
  return {
    "╭─ " .. who .. " " .. string.rep("─", inner - dw(who) - 1) .. "╮",
    "│ " .. dots .. string.rep(" ", inner - dw(dots)) .. " │",
    "╰" .. string.rep("─", inner + 2) .. "╯",
  }
end

-- Typing indicator for the lines layout: "Alice is typing..".
function M.typing_line(who, frame, media)
  local verb = media == "audio" and "is recording audio" or "is typing"
  return label(text.name(who)) .. " " .. verb .. string.rep(".", ((frame - 1) % 3) + 1)
end

-- The lines layout leaves wrapping to the window, except for a paragraph
-- with right-to-left text: each display line is reordered on its own, so
-- it is wrapped here to room cells, and its lines are set flush right
-- within the paragraph's block. lead is the media tag, for the first
-- paragraph.
local function plain_rows(body, lead, room)
  local out = {}
  for para in (body .. "\n"):gmatch("(.-)\n") do
    if room and bidi.enabled and bidi.has_rtl(para) then
      local wrapped, dirs = wrap(para, room, lead and (room - dw(lead) - 1))
      local rows, block = {}, 0
      for i, l in ipairs(wrapped) do
        rows[i] = { lead = i == 1 and lead or "", text = l, rtl = dirs[i] == "R" }
        block = math.max(block, dw((row_text(rows[i]))))
      end
      for _, r in ipairs(rows) do
        out[#out + 1] = (aligned(r, block):gsub("%s+$", ""))
      end
    elseif lead then
      out[#out + 1] = para ~= "" and (lead .. " " .. para) or lead
    else
      out[#out + 1] = para
    end
    lead = nil
  end
  return out
end

-- Conversation: returns lines, a message per line (nil for separators), and
-- highlight spans {line, col_start, col_end, group}. width, the pane's,
-- lets right-to-left paragraphs wrap before they are reordered.
function M.conversation(messages, is_group, width)
  local lines, owners, spans = {}, {}, {}
  local last_day = nil
  local function add(text, owner)
    lines[#lines + 1] = text
    owners[#lines] = owner
    return #lines
  end
  for _, m in ipairs(messages) do
    local day = day_of(m.ts)
    if day ~= last_day then
      local n = add("── " .. os.date("%a %d %b %Y", m.ts) .. " ──", nil)
      spans[#spans + 1] = { n - 1, 0, -1, "WhatsAppSeparator" }
      last_day = day
    end
    local q = M.quote(m)
    if q then
      local n = add("      ↳ " .. q, m)
      spans[#spans + 1] = { n - 1, 0, -1, "WhatsAppQuote" }
    end
    local time = os.date("%H:%M", m.ts)
    local who = m.from_me and "me" or (m.sender_name ~= "" and m.sender_name or m.sender)
    if not is_group and not m.from_me then
      who = m.sender_name ~= "" and m.sender_name or who
    end
    who = label(text.name(who))
    local prefix = time .. " " .. who .. ": "
    local tag = media_tag(m)
    local room = width and math.max(8, width - dw(prefix))
    local first, last = true, nil
    for _, part in ipairs(plain_rows(m.text or "", tag, room)) do
      if first then
        local n = add(prefix .. part, m)
        spans[#spans + 1] = { n - 1, 0, #time, "WhatsAppTime" }
        spans[#spans + 1] = { n - 1, #time + 1, #time + 1 + #who + 1, m.from_me and "WhatsAppMe" or "WhatsAppSender" }
        if tag then
          spans[#spans + 1] = { n - 1, #prefix, #prefix + #tag, "WhatsAppMedia" }
        end
        first = false
        last = n
      else
        last = add(string.rep(" ", dw(prefix)) .. part, m)
      end
    end
    if m.edited then
      local from = #lines[last] + 1
      lines[last] = lines[last] .. " edited"
      spans[#spans + 1] = { last - 1, from, -1, "WhatsAppTime" }
    end
    local badge = M.reaction_badge(m)
    if badge then
      local from = #lines[last] + 2
      lines[last] = lines[last] .. "  " .. badge
      spans[#spans + 1] = { last - 1, from, from + #badge, "WhatsAppReaction" }
    end
  end
  return lines, owners, spans
end

-- Web links in message text. Punctuation that ends the sentence stays out,
-- as the phone does, and so does a closing bracket the link never opened.
function M.urls(text)
  local out = {}
  for u in (text or ""):gmatch("https?://[^%s<>\"]+") do
    while true do
      local last = u:sub(-1)
      local _, opens = u:gsub("%(", "")
      local _, closes = u:gsub("%)", "")
      if last:match("[%.,;:!?'\"]") or (last == ")" and closes > opens) then
        u = u:sub(1, -2)
      else
        break
      end
    end
    if #u > #"https://" then
      out[#out + 1] = u
    end
  end
  return out
end

-- Where each link sits in the rendered lines, as { row, start, end, url }
-- with 0-based rows and byte columns. Wrapping cuts a long link into pieces
-- on consecutive rows; every piece carries the whole URL, so any of them
-- opens it.
function M.link_spans(lines, owners)
  local rows_of, order = {}, {}
  for i, m in pairs(owners) do
    if not rows_of[m] then
      rows_of[m] = {}
      order[#order + 1] = m
    end
    table.insert(rows_of[m], i)
  end
  local out = {}
  for _, m in ipairs(order) do
    local rows = rows_of[m]
    table.sort(rows)
    local idx, col = 1, 1
    for _, u in ipairs(M.urls(m.text)) do
      local pos, prev = 1, nil
      local from_idx, from_col = idx, col
      while idx <= #rows and pos <= #u do
        local r = rows[idx]
        local line = lines[r] or ""
        -- A piece after the first can only be the start of the next row.
        if prev and r ~= prev + 1 then
          break
        end
        local want = u:sub(pos, pos + math.min(#u - pos, prev and 7 or 11))
        local s = line:find(want, prev and 1 or col, true)
        if s then
          local k = 0
          while pos + k <= #u and line:byte(s + k) == u:byte(pos + k) do
            k = k + 1
          end
          out[#out + 1] = { r - 1, s - 1, s - 1 + k, u }
          pos, prev, col = pos + k, r, s + k
          if pos > #u then
            break
          end
        elseif prev then
          break
        end
        idx, col = idx + 1, 1
      end
      -- Not drawn (cut from a quote, say): the next link starts where this
      -- one would have.
      if not prev then
        idx, col = from_idx, from_col
      end
    end
  end
  return out
end

return M
