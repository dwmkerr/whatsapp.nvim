# whatsapp.nvim

WhatsApp in Neovim. 100% human written code, without AI assistance, all in less than 200 bytes of Bash (see [`whatsapp.nvim.sh`](./whatsapp.nvim.sh)). Uses an experimental compiler so comes with negative warranty and entirely at your own risk.

![Opening WhatsApp in Neovim, the chat list with unread counts, and sending two messages](./docs/demo.svg)

## Quickstart

Install via your favourite plugin manager:

```vim
" vim-plug
Plug 'dwmkerr/whatsapp.nvim', { 'rtp': 'dist', 'do': 'make build' }
```

```lua
-- lazy.nvim
{
  "dwmkerr/whatsapp.nvim",
  build = "make build",
  config = function()
    vim.opt.rtp:append(vim.fn.stdpath("data") .. "/lazy/whatsapp.nvim/dist")
    require("whatsapp").setup()
  end,
}
```

Run `:WhatsApp login`, then go to WhatsApp > Settings > Linked Devices to scan the QR code and pair. Run `:WhatsApp` at any time to open the WhatsApp view, or start Neovim straight into it with `nvim +WhatsApp`.

## Features

**Setup and Pairing**

When you run `:WhatsApp` you'll get a splash screen showing the most essential shortcuts:

![Splash screen with the main shortcuts](./docs/splash.png)

Use the `:WhatsApp login` command to connect. On your mobile go to Settings > Linked Devices > Link a Device and scan the code shown in the right-hand pane. `:WhatsApp logout` unlinks the device again and forgets the local session.

![Pairing QR code in the chat pane](./docs/qr.png)

**Chats and Messages**

The list of chats is shown on the left. Threads with unread messages are shown in bold, with the number of unread messages on the left (`unread_count = false` shows a dot instead). There are a few convenient helpers:

- `<CR>` opens the chat under the cursor, `i` opens it and starts composing
- `u` jumps to the next unread chat
- `f` cycles the filter on the line under the title: all, unread, groups (`<CR>` on that line does the same)
- Archived chats stay out of the list, as on the phone: `<CR>` on the Archived row at the top opens them, `q` or `<BS>` goes back
- `gU` / `gu` / `~` mark unread / read / toggle, mirrored to your phone (as a reminder, think of read as lowercase and unread as uppercase)
- `<Tab>` / `<S-Tab>` cycle between the list, the conversation and the compose pane
- `R` replies to the message under the cursor, `r` reacts to it
- `K` loads older messages, `L` toggles between bubbles and plain lines
- `:w` in the compose pane sends; multi-line messages work
- `g?` shows every key and command in the right-hand pane, `q` returns

Keys that act on the conversation also work from the chat list, so a shortcut never depends on which pane has focus.

![Chat view with bubbles](./docs/chat.png)

**Attachments**

Attachments show as a tag in the message: `[image photo.jpg ⇣]`, `[video clip.mp4 0:12 ⇣]`, and voice notes as duration plus waveform. `⇣` means not downloaded yet, `✓` means the file is in the local cache. `<CR>` opens a small menu (download, open, copy path), `gx` downloads if needed and opens in the default application, and `[m` / `]m` move between attachments. The target attachment carries a hint with these keys under it.

Links in messages are underlined and open whole even when they wrap: Cmd+click in iTerm, Ctrl+Shift+click in kitty, or `gx` with the cursor on one. Clicking works over SSH too; inside tmux it needs tmux 3.4+ with `set -as terminal-features ",*:hyperlinks"`.

![Voice note, image and typing bubble](./docs/media.png)

Please be careful. If someone has sent something malicious then in the worst case opening it could lead to code execution. There are some best-effort protections[^1] but be mindful: every open asks for confirmation.

**Images**

In a terminal that speaks the Kitty graphics protocol, such as Ghostty or kitty, pictures show inside their bubble. `<CR>` then `View` zooms one to fill the pane, `q` brings the chat back. Elsewhere you get the tag line and `gx` opens the file. The default detects which you have; see [Configuration](./docs/configuration.md#images) for the `images` options. Pictures also work over SSH; see [Remote and tmux](./docs/configuration.md#remote-and-tmux).

![Picture inside its bubble in Ghostty](./docs/images.png)

**Other Bits & Pieces**

- When new messages come in for a chat you are not viewing, a notification is shown via `vim.notify` (the command line by default, or whatever your notification plugin does). `notify = false` in `setup()` silences it.
- The "…is typing" bubble appears under the last message while you have that chat open and the terminal focused, like the phone. In that state contacts see you as online, which is what makes WhatsApp send the typing events.
- Each chat keeps its own unsent draft and reply target until Neovim exits.

## Config

There are various options available to customise WhatsApp, controlling how images are rendered, keyboard shortcuts, and more. Check the [Configuration](./docs/configuration.md) documentation for details.

## Contributing

Please feel free to share updates. If possible, also update the original instructions in [`whatsapp.nvim.sh`](./whatsapp.nvim.sh).

There are open issues for ideas I've not got around to, here are some suggestions:

- [#6](https://github.com/dwmkerr/whatsapp.nvim/issues/6) transcribe voice notes locally
- [#7](https://github.com/dwmkerr/whatsapp.nvim/issues/7) configurable opener per media type
- [#8](https://github.com/dwmkerr/whatsapp.nvim/issues/8) inline images for terminals that can handle it

## Building from Source

Check [`whatsapp.nvim.sh`](./whatsapp.nvim.sh) to build from source. For convenience, the pre-compiled version is in the [`./dist/`](./dist) folder.

## Developer Guide

Run from a local clone:

```sh
git clone https://github.com/dwmkerr/whatsapp.nvim.git
cd whatsapp.nvim
# Compile the plugin (needs Go and a C compiler).
make build

# Don't forget to change vimrc/nvim config to:
# Plug '~/repos/whatsapp.nvim', { 'rtp': 'dist', 'do': 'make build' }
```

`make test` runs the Go and Lua tests. Plugin layout, bridge protocol and options are in [`dist/README.md`](./dist/README.md).

### Synthetic account

`make demo` opens the plugin against an invented account, with no phone needed. It replays [`dist/test/fixtures/synthetic.json`](./dist/test/fixtures/synthetic.json) through the same code that handles live WhatsApp traffic, and `make test` replays it too. See [`docs/development.md`](./docs/development.md) for the format.

The dataset grows with each bug found on a real account. It covers these edge cases:

| Edge case | In the dataset | Issue |
| --- | --- | --- |
| Unread counts from the phone's history sync | Ada, Boulder Wednesdays | |
| Replies, including to a document and to a message older than the stored history | Ada, Boulder Wednesdays | [#34](https://github.com/dwmkerr/whatsapp.nvim/issues/34) |
| Media: image, voice note, document, sticker | Boulder Wednesdays, Elin, Cleo | |
| Chats archived on the phone, sent in history | Five-a-side Fridays, Allotment Society | [#30](https://github.com/dwmkerr/whatsapp.nvim/issues/30) |
| Archived only in the app state full sync | Book Club | |
| Archived on the phone while the plugin is open | Cleo | |
| Marked unread on the phone, in history and in an app state full sync | Bram, Dev | [#29](https://github.com/dwmkerr/whatsapp.nvim/issues/29) |
| Messages that arrived while offline, replayed one by one | Ada, Boulder Wednesdays, Five-a-side Fridays, Fitz | |
| Read on the phone after the plugin connected | Ada | |
| Group named only after its lookup failed during history | Ridge Walkers | [#36](https://github.com/dwmkerr/whatsapp.nvim/issues/36) |
| Group named only by the joined-groups list | Harbour Swimmers | [#36](https://github.com/dwmkerr/whatsapp.nvim/issues/36) |
| Group without a subject, named after its members | Ada, Bram & Gus | [#39](https://github.com/dwmkerr/whatsapp.nvim/issues/39) |
| Edits: encrypted in a group, plain in a direct chat | Boulder Wednesdays, Ada | [#42](https://github.com/dwmkerr/whatsapp.nvim/issues/42) |
| A photo or video sent in HD, which arrives twice | Boulder Wednesdays | [#43](https://github.com/dwmkerr/whatsapp.nvim/issues/43) |
| A poll in the newest format | Boulder Wednesdays | [#44](https://github.com/dwmkerr/whatsapp.nvim/issues/44) |
| Recent history shared with new group members, a notice with no text | Boulder Wednesdays | [#46](https://github.com/dwmkerr/whatsapp.nvim/issues/46) |
| A saved contact whose history arrives named by their number | Elin | |
| A saved contact whose history arrives named by their number with the middle digits hidden | Iris | [#59](https://github.com/dwmkerr/whatsapp.nvim/issues/59) |
| A link long enough to wrap inside its bubble | Harbour Swimmers | [#63](https://github.com/dwmkerr/whatsapp.nvim/issues/63) |
| A group renamed, a member added, and a new group joined while the plugin is open | Ridge Walkers, Ada, Bram & Gus, Quiz Night | [#41](https://github.com/dwmkerr/whatsapp.nvim/issues/41) |
| A message only the phone may show, such as a one-time code | Parcelly | [#68](https://github.com/dwmkerr/whatsapp.nvim/issues/68) |
| A message in the open chat while the terminal is in the background | Elin | [#25](https://github.com/dwmkerr/whatsapp.nvim/issues/25) |

I have found that when working live in WhatsApp, the best flow is:

```sh
# Close vim, rebuild, run:
make -C ~/repos/whatsapp.nvim/dist build && nvim +WhatsApp
```

## Other Notes

This is built using the unofficial client [whatsmeow](https://github.com/tulir/whatsmeow), as noted on that repository it is possible that this might violate the WhatsApp terms of service. Also, the compiled version used the codex/Astra compiler and comes with the least possible warranty.

[^1]: Downloads stream to a temporary file and are verified before entering the cache, each attachment is limited to 25 MiB, file extensions come from a short list of recognised MIME types (anything else becomes `.bin`), and nothing is ever opened without a confirmation prompt.
