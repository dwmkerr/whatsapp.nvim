-- Right-to-left text in a grid that is drawn left to right. Neovim stores
-- and draws every row in logical order, and most terminals do not reorder
-- it, so Hebrew and Arabic read backwards. This puts one display line into
-- visual order with the core of the Unicode Bidirectional Algorithm
-- (UAX #9): weak and neutral types are resolved, runs are reversed by
-- level and brackets inside right-to-left runs are mirrored.
--
-- In a line it reorders, explicit embeddings, overrides and isolates
-- (U+202A-202E, U+2066-2069) are dropped, not honoured, so a message cannot
-- use them to disguise its text. Elsewhere Neovim shows them as <202e>. The marks LRM, RLM and ALM count as the strong letters they stand
-- for and are not drawn: Neovim would show them as <200f>.
--
-- Pure Lua with no editor calls, so it is easy to test.
local M = {}

-- Off for terminals that reorder text themselves, which would reverse it a
-- second time. Set from setup({ bidi = ... }).
M.enabled = true

local ascii = {}
do
  local function set(from, to, class)
    for c = from, to do
      ascii[c] = class
    end
  end
  set(0x00, 0x7f, "ON")
  set(0x00, 0x08, "BN")
  set(0x0e, 0x1b, "BN")
  ascii[0x7f] = "BN"
  ascii[0x09], ascii[0x0b], ascii[0x1f] = "S", "S", "S"
  ascii[0x0a], ascii[0x0d] = "B", "B"
  set(0x1c, 0x1e, "B")
  ascii[0x0c], ascii[0x20] = "WS", "WS"
  set(0x23, 0x25, "ET") -- # $ %
  ascii[0x2b], ascii[0x2d] = "ES", "ES" -- + -
  ascii[0x2c], ascii[0x2e], ascii[0x2f], ascii[0x3a] = "CS", "CS", "CS", "CS" -- , . / :
  set(0x30, 0x39, "EN")
  set(0x41, 0x5a, "L")
  set(0x61, 0x7a, "L")
end

-- Bidi classes outside ASCII, sorted. Anything not listed is L. Close
-- enough for chat text: every Hebrew and Arabic letter, digit and mark is
-- here, and the symbols people type are neutral.
local ranges = {
  { 0x0080, 0x0084, "BN" }, { 0x0085, 0x0085, "B" }, { 0x0086, 0x009F, "BN" },
  { 0x00A0, 0x00A0, "CS" }, { 0x00A1, 0x00A1, "ON" }, { 0x00A2, 0x00A5, "ET" },
  { 0x00A6, 0x00A9, "ON" }, { 0x00AB, 0x00AC, "ON" }, { 0x00AD, 0x00AD, "BN" },
  { 0x00AE, 0x00AF, "ON" }, { 0x00B0, 0x00B1, "ET" }, { 0x00B2, 0x00B3, "EN" },
  { 0x00B4, 0x00B4, "ON" }, { 0x00B6, 0x00B8, "ON" }, { 0x00B9, 0x00B9, "EN" },
  { 0x00BB, 0x00BF, "ON" }, { 0x00D7, 0x00D7, "ON" }, { 0x00F7, 0x00F7, "ON" },
  { 0x0300, 0x036F, "NSM" },
  { 0x0590, 0x05FF, "R" },
  { 0x0600, 0x0605, "AN" }, { 0x0606, 0x0607, "ON" }, { 0x0608, 0x0608, "AL" },
  { 0x0609, 0x060A, "ET" }, { 0x060B, 0x060B, "AL" }, { 0x060C, 0x060C, "CS" },
  { 0x060D, 0x060D, "AL" }, { 0x060E, 0x060F, "ON" }, { 0x0610, 0x061A, "NSM" },
  { 0x061B, 0x061B, "AL" }, { 0x061C, 0x061C, "ALM" }, { 0x061D, 0x064A, "AL" },
  { 0x064B, 0x065F, "NSM" }, { 0x0660, 0x0669, "AN" }, { 0x066A, 0x066A, "ET" },
  { 0x066B, 0x066C, "AN" }, { 0x066D, 0x066F, "AL" }, { 0x0670, 0x0670, "NSM" },
  { 0x0671, 0x06D5, "AL" }, { 0x06D6, 0x06DC, "NSM" }, { 0x06DD, 0x06DD, "AN" },
  { 0x06DE, 0x06DE, "ON" }, { 0x06DF, 0x06E4, "NSM" }, { 0x06E5, 0x06E6, "AL" },
  { 0x06E7, 0x06E8, "NSM" }, { 0x06E9, 0x06E9, "ON" }, { 0x06EA, 0x06ED, "NSM" },
  { 0x06EE, 0x06EF, "AL" }, { 0x06F0, 0x06F9, "EN" }, { 0x06FA, 0x07BF, "AL" },
  { 0x07C0, 0x085F, "R" }, { 0x0860, 0x08FF, "AL" },
  { 0x2000, 0x200A, "WS" }, { 0x200B, 0x200D, "BN" }, { 0x200E, 0x200E, "LRM" },
  { 0x200F, 0x200F, "RLM" }, { 0x2010, 0x2027, "ON" }, { 0x2028, 0x2028, "WS" },
  { 0x2029, 0x2029, "B" }, { 0x202A, 0x202E, "X" }, { 0x202F, 0x202F, "CS" },
  { 0x2030, 0x2034, "ET" }, { 0x2035, 0x2043, "ON" }, { 0x2044, 0x2044, "CS" },
  { 0x2045, 0x205E, "ON" }, { 0x205F, 0x205F, "WS" }, { 0x2060, 0x2065, "BN" },
  { 0x2066, 0x2069, "X" }, { 0x206A, 0x206F, "BN" }, { 0x2070, 0x2070, "EN" },
  { 0x2074, 0x2079, "EN" }, { 0x207A, 0x207B, "ES" }, { 0x207C, 0x207E, "ON" },
  { 0x2080, 0x2089, "EN" }, { 0x208A, 0x208B, "ES" }, { 0x208C, 0x208E, "ON" },
  { 0x20A0, 0x20CF, "ET" }, { 0x20D0, 0x20FF, "NSM" },
  { 0x2100, 0x2101, "ON" }, { 0x2103, 0x2106, "ON" }, { 0x2108, 0x2109, "ON" },
  { 0x2114, 0x2114, "ON" }, { 0x2116, 0x2118, "ON" }, { 0x211E, 0x2123, "ON" },
  { 0x2125, 0x2125, "ON" }, { 0x2127, 0x2127, "ON" }, { 0x2129, 0x2129, "ON" },
  { 0x212E, 0x212E, "ET" }, { 0x213A, 0x213B, "ON" }, { 0x2140, 0x2144, "ON" },
  { 0x214A, 0x214D, "ON" }, { 0x2150, 0x215F, "ON" }, { 0x2189, 0x218B, "ON" },
  { 0x2190, 0x2211, "ON" }, { 0x2212, 0x2212, "ES" }, { 0x2213, 0x2213, "ET" },
  { 0x2214, 0x2335, "ON" }, { 0x237B, 0x2394, "ON" }, { 0x2396, 0x2426, "ON" },
  { 0x2440, 0x244A, "ON" }, { 0x2460, 0x2487, "ON" }, { 0x2488, 0x249B, "EN" },
  { 0x24EA, 0x26AB, "ON" }, { 0x26AD, 0x27FF, "ON" }, { 0x2900, 0x2B73, "ON" },
  { 0x2B76, 0x2BFF, "ON" }, { 0x2CE5, 0x2CEA, "ON" }, { 0x2E00, 0x2E5D, "ON" },
  { 0x2E80, 0x2FFB, "ON" }, { 0x3000, 0x3000, "WS" }, { 0x3001, 0x3004, "ON" },
  { 0x3008, 0x3020, "ON" }, { 0x3030, 0x3030, "ON" }, { 0x303D, 0x303F, "ON" },
  { 0xFB1D, 0xFB1D, "R" }, { 0xFB1E, 0xFB1E, "NSM" }, { 0xFB1F, 0xFB28, "R" },
  { 0xFB29, 0xFB29, "ES" }, { 0xFB2A, 0xFB4F, "R" }, { 0xFB50, 0xFD3D, "AL" },
  { 0xFD3E, 0xFD3F, "ON" }, { 0xFD40, 0xFDFF, "AL" }, { 0xFE00, 0xFE0F, "NSM" },
  { 0xFE10, 0xFE19, "ON" }, { 0xFE20, 0xFE2F, "NSM" }, { 0xFE30, 0xFE4F, "ON" },
  { 0xFE50, 0xFE50, "CS" }, { 0xFE51, 0xFE51, "ON" }, { 0xFE52, 0xFE52, "CS" },
  { 0xFE54, 0xFE54, "ON" }, { 0xFE55, 0xFE55, "CS" }, { 0xFE56, 0xFE5E, "ON" },
  { 0xFE5F, 0xFE5F, "ET" }, { 0xFE60, 0xFE61, "ON" }, { 0xFE62, 0xFE63, "ES" },
  { 0xFE64, 0xFE66, "ON" }, { 0xFE68, 0xFE68, "ON" }, { 0xFE69, 0xFE6A, "ET" },
  { 0xFE6B, 0xFE6B, "ON" }, { 0xFE70, 0xFEFE, "AL" }, { 0xFEFF, 0xFEFF, "BN" },
  { 0xFF01, 0xFF02, "ON" }, { 0xFF03, 0xFF05, "ET" }, { 0xFF06, 0xFF0A, "ON" },
  { 0xFF0B, 0xFF0B, "ES" }, { 0xFF0C, 0xFF0C, "CS" }, { 0xFF0D, 0xFF0D, "ES" },
  { 0xFF0E, 0xFF0F, "CS" }, { 0xFF10, 0xFF19, "EN" }, { 0xFF1A, 0xFF1A, "CS" },
  { 0xFF1B, 0xFF20, "ON" }, { 0xFF3B, 0xFF40, "ON" }, { 0xFF5B, 0xFF65, "ON" },
  { 0xFFE0, 0xFFE1, "ET" }, { 0xFFE2, 0xFFE4, "ON" }, { 0xFFE5, 0xFFE6, "ET" },
  { 0xFFE8, 0xFFEE, "ON" }, { 0xFFF9, 0xFFFD, "ON" },
  { 0x10800, 0x10FFF, "R" }, { 0x1E800, 0x1EDFF, "R" }, { 0x1EE00, 0x1EEFF, "AL" },
  { 0x1F000, 0x1F0FF, "ON" }, { 0x1F100, 0x1F10A, "EN" }, { 0x1F10B, 0x1F10F, "ON" },
  { 0x1F12F, 0x1F12F, "ON" }, { 0x1F16A, 0x1F16F, "ON" }, { 0x1F1AD, 0x1F1AD, "ON" },
  { 0x1F260, 0x1F265, "ON" }, { 0x1F300, 0x1FAFF, "ON" }, { 0x1FB00, 0x1FBEF, "ON" },
  { 0x1FBF0, 0x1FBF9, "EN" }, { 0xE0001, 0xE007F, "BN" }, { 0xE0100, 0xE01EF, "NSM" },
}

local function class(cp)
  if cp < 0x80 then
    return ascii[cp]
  end
  local lo, hi = 1, #ranges
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local r = ranges[mid]
    if cp < r[1] then
      hi = mid - 1
    elseif cp > r[2] then
      lo = mid + 1
    else
      return r[3]
    end
  end
  return "L"
end

-- Code points that belong to the character before them: combining marks
-- (Hebrew points, Arabic harakat), joiners, variation selectors, skin
-- tones and emoji tags. Reversing a run must keep these after their base,
-- or vowels land on the wrong letter and emoji fall apart.
local extend = {
  { 0x0300, 0x036F }, { 0x0483, 0x0489 }, { 0x0591, 0x05BD }, { 0x05BF, 0x05BF },
  { 0x05C1, 0x05C2 }, { 0x05C4, 0x05C5 }, { 0x05C7, 0x05C7 }, { 0x0610, 0x061A },
  { 0x064B, 0x065F }, { 0x0670, 0x0670 }, { 0x06D6, 0x06DC }, { 0x06DF, 0x06E4 },
  { 0x06E7, 0x06E8 }, { 0x06EA, 0x06ED }, { 0x0711, 0x0711 }, { 0x0730, 0x074A },
  { 0x07A6, 0x07B0 }, { 0x07EB, 0x07F3 }, { 0x0816, 0x082D }, { 0x0859, 0x085B },
  { 0x08D3, 0x08E1 }, { 0x08E3, 0x08FF }, { 0x1AB0, 0x1AFF }, { 0x1DC0, 0x1DFF },
  { 0x200B, 0x200D }, { 0x2060, 0x2064 }, { 0x20D0, 0x20FF }, { 0xFB1E, 0xFB1E },
  { 0xFE00, 0xFE0F }, { 0xFE20, 0xFE2F }, { 0xFEFF, 0xFEFF }, { 0x1F3FB, 0x1F3FF },
  { 0xE0020, 0xE007F }, { 0xE0100, 0xE01EF },
}

local function extends(cp)
  for _, r in ipairs(extend) do
    if cp < r[1] then
      return false
    elseif cp <= r[2] then
      return true
    end
  end
  return false
end

-- The code point starting at byte i, and the byte after it.
local function decode(s, i)
  local c = s:byte(i)
  local function cont(k)
    return (s:byte(i + k) or 0x80) % 64
  end
  if c >= 0xF0 and c < 0xF8 then
    return (c % 8) * 0x40000 + cont(1) * 0x1000 + cont(2) * 0x40 + cont(3), i + 4
  elseif c >= 0xE0 and c < 0xF0 then
    return (c % 16) * 0x1000 + cont(1) * 0x40 + cont(2), i + 3
  elseif c >= 0xC0 and c < 0xE0 then
    return (c % 32) * 0x40 + cont(1), i + 2
  end
  return c, i + 1
end

local strong = { L = "L", LRM = "L", R = "R", RLM = "R", AL = "R", ALM = "R" }

-- A cheap test that skips the work for plain left-to-right text: any
-- Hebrew, Arabic, Syriac, Thaana, NKo or presentation form, or an RLM.
-- It may say yes for nearby scripts; visual() then leaves them as they are.
function M.has_rtl(s)
  return s:find("[\214-\223]") ~= nil
    or s:find("\224[\160-\163]") ~= nil
    or s:find("\239\172[\157-\191]") ~= nil
    or s:find("\239[\173-\183]") ~= nil
    or s:find("\239\185[\176-\191]") ~= nil
    or s:find("\239[\186\187]") ~= nil
    or s:find("\240[\144\158][\160-\191]") ~= nil
    or s:find("\226\128\143") ~= nil
end

-- "R" or "L" from the first strong letter, as the phone decides how to
-- lay out a paragraph; nil when there is none.
function M.direction(s)
  local i = 1
  while i <= #s do
    local cp, nxt = decode(s, i)
    local d = strong[class(cp)]
    if d then
      return d
    end
    i = nxt
  end
  return nil
end

-- Characters as the terminal draws them, each with its bidi class.
local function units(s)
  local out = {}
  local i, joined, ri = 1, false, false
  while i <= #s do
    local cp, nxt = decode(s, i)
    local piece = s:sub(i, nxt - 1)
    local last = out[#out]
    local cls = class(cp)
    local is_ri = cp >= 0x1F1E6 and cp <= 0x1F1FF
    if cls == "X" then
      -- Dropped, see the top of the file.
      joined = false
    elseif last and (joined or extends(cp) or (is_ri and ri)) then
      last.text = last.text .. piece
      ri = false
      joined = cp == 0x200D
    else
      local u = { text = piece, cls = cls }
      if cls == "LRM" or cls == "RLM" or cls == "ALM" then
        u.text = ""
      elseif cls == "NSM" or cls == "BN" then
        -- A mark with nothing to sit on.
        u.cls = "ON"
      end
      out[#out + 1] = u
      ri = is_ri
      joined = cp == 0x200D
    end
    i = nxt
  end
  return out
end

local mirror = {
  ["("] = ")", [")"] = "(", ["["] = "]", ["]"] = "[", ["{"] = "}", ["}"] = "{",
  ["<"] = ">", [">"] = "<", ["«"] = "»", ["»"] = "«", ["‹"] = "›", ["›"] = "‹",
  ["⁅"] = "⁆", ["⁆"] = "⁅", ["⁽"] = "⁾", ["⁾"] = "⁽", ["₍"] = "₎", ["₎"] = "₍",
  ["≤"] = "≥", ["≥"] = "≤", ["≪"] = "≫", ["≫"] = "≪", ["〈"] = "〉", ["〉"] = "〈",
}

local neutral = { B = true, S = true, WS = true, ON = true }
local white = { B = true, S = true, WS = true, BN = true, LRM = true, RLM = true, ALM = true }

-- One display line in visual order. dir is the paragraph's direction, "R"
-- or "L"; without it the line's own first strong letter decides. Wrap the
-- paragraph first and call this per line, as the algorithm asks: lines are
-- broken in logical order and each is reordered on its own.
function M.visual(s, dir)
  if not M.enabled or not M.has_rtl(s) then
    return s
  end
  local u = units(s)
  local n = #u
  local e = (dir or M.direction(s)) == "R" and 1 or 0
  local sos = e == 1 and "R" or "L"
  local t = {}
  for i = 1, n do
    local c = u[i].cls
    t[i] = (c == "LRM" and "L") or (c == "RLM" and "R") or (c == "ALM" and "AL") or (c == "BN" and "ON") or c
  end
  -- W1-W3: marks take the type before them, European digits after Arabic
  -- letters are Arabic digits, and Arabic letters are R from here on.
  local prev, last_strong = sos, sos
  for i = 1, n do
    if t[i] == "NSM" then
      t[i] = prev
    end
    prev = t[i]
    if t[i] == "EN" and last_strong == "AL" then
      t[i] = "AN"
    elseif t[i] == "L" or t[i] == "R" or t[i] == "AL" then
      last_strong = t[i]
    end
  end
  for i = 1, n do
    if t[i] == "AL" then
      t[i] = "R"
    end
  end
  -- W4: one separator between two numbers joins them: 1,000 and 3-4.
  for i = 2, n - 1 do
    if t[i] == "ES" and t[i - 1] == "EN" and t[i + 1] == "EN" then
      t[i] = "EN"
    elseif t[i] == "CS" and t[i - 1] == t[i + 1] and (t[i - 1] == "EN" or t[i - 1] == "AN") then
      t[i] = t[i - 1]
    end
  end
  -- W5: currency and percent signs next to a number belong to it.
  local i = 1
  while i <= n do
    if t[i] == "ET" then
      local j = i
      while j < n and t[j + 1] == "ET" do
        j = j + 1
      end
      if (i > 1 and t[i - 1] == "EN") or (j < n and t[j + 1] == "EN") then
        for k = i, j do
          t[k] = "EN"
        end
      end
      i = j + 1
    else
      i = i + 1
    end
  end
  -- W6-W7: leftover separators are neutral; European digits in a
  -- left-to-right context are plain L.
  last_strong = sos
  for k = 1, n do
    if t[k] == "ES" or t[k] == "ET" or t[k] == "CS" then
      t[k] = "ON"
    elseif t[k] == "L" or t[k] == "R" then
      last_strong = t[k]
    elseif t[k] == "EN" and last_strong == "L" then
      t[k] = "L"
    end
  end
  -- N1-N2: neutrals between two runs of one direction take it; otherwise
  -- the paragraph's. Digits count as R here.
  local function side(c)
    return c == "L" and "L" or "R"
  end
  i = 1
  while i <= n do
    if neutral[t[i]] then
      local j = i
      while j < n and neutral[t[j + 1]] do
        j = j + 1
      end
      local before = i > 1 and side(t[i - 1]) or sos
      local after = j < n and side(t[j + 1]) or sos
      local d = before == after and before or sos
      for k = i, j do
        t[k] = d
      end
      i = j + 1
    else
      i = i + 1
    end
  end
  -- I1-I2: levels.
  local level, top = {}, e
  for k = 1, n do
    local c = t[k]
    if e == 0 then
      level[k] = (c == "R" and 1) or ((c == "AN" or c == "EN") and 2) or 0
    else
      level[k] = (c == "L" or c == "EN" or c == "AN") and 2 or 1
    end
    top = math.max(top, level[k])
  end
  -- L1: trailing whitespace goes back to the paragraph level.
  for k = n, 1, -1 do
    if not white[u[k].cls] then
      break
    end
    level[k] = e
  end
  -- L2: from the highest level down to the lowest odd one, reverse every
  -- run at that level or above.
  local order = {}
  for k = 1, n do
    order[k] = k
  end
  for lvl = top, 1, -1 do
    local k = 1
    while k <= n do
      if level[order[k]] >= lvl then
        local j = k
        while j < n and level[order[j + 1]] >= lvl do
          j = j + 1
        end
        local a, b = k, j
        while a < b do
          order[a], order[b] = order[b], order[a]
          a, b = a + 1, b - 1
        end
        k = j + 1
      else
        k = k + 1
      end
    end
  end
  -- L4: a bracket in a right-to-left run faces the other way.
  local out = {}
  for k = 1, n do
    local x = order[k]
    local piece = u[x].text
    if level[x] % 2 == 1 and mirror[piece] then
      piece = mirror[piece]
    end
    out[k] = piece
  end
  return table.concat(out)
end

-- A search typed in logical order, as the buffer of a reordered pane holds
-- it: the text as it would be drawn in a right-to-left paragraph, or else
-- in a left-to-right one. Taken literally (\V), since regex items do not
-- survive reordering. delim is the search command's delimiter, which must
-- be escaped; leave it out for matchadd().
function M.search_pattern(pat, delim)
  if not M.enabled or not M.has_rtl(pat) then
    return pat
  end
  local alts, seen = {}, {}
  for _, d in ipairs({ "R", "L" }) do
    local v = M.visual(pat, d)
    if not seen[v] then
      seen[v] = true
      v = v:gsub("\\", "\\\\")
      if delim == "/" then
        v = v:gsub("/", "\\/")
      elseif delim == "?" then
        v = v:gsub("%?", "\\?")
      end
      alts[#alts + 1] = v
    end
  end
  return "\\V" .. table.concat(alts, "\\|")
end

return M
