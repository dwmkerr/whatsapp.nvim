-- / and ? in the panes that hold right-to-left text in display order: the
-- conversation and the chat list. A search is typed in logical order, so
-- just before it runs it is rewritten to the text as drawn (see
-- bidi.search_pattern), and while it is typed its matches are highlighted
-- the same way, since 'incsearch' only knows the typed text. n, N and * then
-- work as usual. The compose pane holds the draft as written and needs none
-- of this.
local S = require("whatsapp.state")
local bidi = require("whatsapp.bidi")

local M = {}

local preview -- { win, id } of the match shown while typing

local function clear_preview()
  if preview and vim.api.nvim_win_is_valid(preview.win) then
    pcall(vim.fn.matchdelete, preview.id, preview.win)
  end
  preview = nil
end

local function rtl_search_here()
  local kind = vim.fn.getcmdtype()
  if not bidi.enabled or (kind ~= "/" and kind ~= "?") then
    return nil
  end
  local buf = vim.api.nvim_get_current_buf()
  if buf ~= S.bufs.chat and buf ~= S.bufs.list then
    return nil
  end
  local line = vim.fn.getcmdline()
  return bidi.has_rtl(line) and line or nil
end

function M.setup()
  local group = vim.api.nvim_create_augroup("WhatsAppSearch", { clear = true })
  -- No pattern: in an autocmd pattern ? matches any character, : included.
  vim.api.nvim_create_autocmd("CmdlineChanged", {
    group = group,
    callback = function()
      clear_preview()
      local line = rtl_search_here()
      if not line then
        return
      end
      local win = vim.api.nvim_get_current_win()
      local ok, id = pcall(vim.fn.matchadd, "IncSearch", bidi.search_pattern(line), 11, -1, { window = win })
      if ok then
        preview = { win = win, id = id }
        pcall(vim.cmd.redraw)
      end
    end,
  })
  vim.api.nvim_create_autocmd("CmdlineLeave", {
    group = group,
    callback = function()
      clear_preview()
      local line = rtl_search_here()
      if line and not vim.v.event.abort then
        vim.fn.setcmdline(bidi.search_pattern(line, vim.fn.getcmdtype()))
      end
    end,
  })
end

return M
