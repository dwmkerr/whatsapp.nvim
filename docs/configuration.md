# Configuration

All keys are optional. These are the defaults.

```lua
require("whatsapp").setup({
  bin = nil,                                     -- bridge binary, default <plugin>/bin/wa-bridge
  store = vim.fn.stdpath("data") .. "/whatsapp", -- session, messages and media cache
  list_width = 32,
  unread_count = true,                           -- unread message count in place of the dot, up to 99+
  compose_height = 3,
  persist_drafts = true,                         -- unsent drafts survive a restart, in <store>/drafts.json
  page_size = 100,                               -- messages per page, K loads more
  notify = true,                                 -- vim.notify for chats you are not viewing
  mark_read_on_view = true,                      -- read receipts for the open chat while the terminal has focus
  default_reaction = "👍",
  layout = "bubbles",                            -- or "lines", L toggles
  open = "tab",                                  -- where :WhatsApp opens: a new "tab" or the current "window"
  bidi = true,                                   -- put right-to-left text in display order
  images = {
    mode = "auto",                               -- "auto", "tag" or "kitty"
    max_width = 60,                              -- cells
    max_height = 20,                             -- rows, at most half the pane
    crop = true,                                 -- crop tall pictures rather than shrink them
    auto_download = true,                        -- fetch pictures and stickers as they show
  },
})
```

## Images

`kitty` draws pictures inside their bubble and needs a Kitty graphics terminal (Ghostty, kitty, WezTerm, Konsole) plus ImageMagick or macOS `sips`; `tag` shows the `[image ✓]` line and `gx` opens the file. `auto` picks `kitty` when both are found. Stickers draw too, smaller than photos. Videos show the thumbnail the phone embeds in them, with the duration under it; the video itself is only fetched when you open it.

`auto_download` fetches the pictures and stickers in the chat you open, newest first, one at a time, as the phone does. It works in any terminal, so a chat read in tag mode already has its pictures when you come back in a Kitty graphics terminal. Video, voice notes and documents stay manual. Set it to `false` on a metered connection. Inside tmux the plugin sets `allow-passthrough all` for its pane (`on` before tmux 3.4), so pictures that arrive while the pane is in a hidden window still reach the terminal.

### Remote and tmux

Pictures work over SSH. Run Neovim and the plugin on the remote machine; the picture data travels through the terminal connection, so your local terminal only needs to speak the Kitty graphics protocol. ImageMagick or `sips` must be installed on the remote machine, because conversion happens where Neovim runs.

kitty sends `TERM=xterm-kitty` over SSH, so `auto` finds it. Ghostty and WezTerm identify themselves through variables SSH does not forward; set `images = { mode = "kitty" }` on the remote machine.

tmux must run on the same machine as Neovim. With tmux on your local machine and SSH inside it, the plugin cannot tell tmux is there and pictures stay blank; set `images = { mode = "tag" }` for that setup.

## Right-to-left text

Neovim draws every row left to right, and so do most terminals (Ghostty, kitty, Alacritty, WezTerm by default, tmux), so Hebrew and Arabic would read backwards. With `bidi = true` the plugin puts each line of a message, name and quote in display order itself, with the Unicode bidi algorithm. A paragraph takes its direction from its first letter, as on the phone, and a right-to-left paragraph sits flush right. Explicit direction overrides, embeddings and isolates in a message are dropped rather than honoured, so they cannot disguise its text.

The conversation and the chat list hold the reordered text, so:

- `/` and `?` with right-to-left text search for it as written: the plugin rewrites the search to the text as drawn, as a literal string without regex items, just before it runs. Matches show while you type. `n`, `N` and `*` work as usual.
- `Y` in the conversation copies the message under the cursor as it was written. A plain yank copies the reordered text.

A draft that starts with a right-to-left letter turns on Vim's `'rightleft'` in the compose pane, and a draft that starts with a left-to-right letter turns it off. Vim mirrors the whole line, so English words and numbers in a Hebrew draft show reversed while you type. The message is sent as written either way.

Some terminals reorder text themselves (Konsole, mlterm, GNOME Terminal and other VTE terminals with bidi turned on). There the plugin's reordering would be undone, so set `bidi = false`, and also `:set termbidi`, so that Neovim leaves Arabic letter shaping to the terminal as well.

## Read receipts

With `mark_read_on_view`, opening a chat reads it, and so does a message that arrives in the open chat while the terminal has focus. A message that arrives while you are in another terminal, tmux window or tab stays unread until you come back, as it would on the phone with WhatsApp in the background. This relies on the terminal reporting focus; inside tmux that needs `set -g focus-events on`. Without focus reports, the plugin treats the terminal as always focused.

## Highlight groups

`WhatsAppUnread`, `WhatsAppFilter`, `WhatsAppCurrent`, `WhatsAppTime`, `WhatsAppSender`, `WhatsAppMe`, `WhatsAppMedia`, `WhatsAppSeparator`, `WhatsAppQuote`, `WhatsAppReaction`, `WhatsAppBubble`, `WhatsAppBubbleMe`. Override them after `setup()`.
