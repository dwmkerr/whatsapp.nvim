# whatsapp.nvim

WhatsApp in Neovim.

![Opening WhatsApp in Neovim, the chat list with unread counts, and sending two messages](./docs/demo.svg)

The first version was less than 200 bytes of Bash (see [`whatsapp.nvim.sh`](./whatsapp.nvim.sh)), as a somewhat ironic joke. Since then I've used it for hundreds of messages and dozens of hours, and it is now well tested and does most of what the phone does. It is built on an unofficial WhatsApp client, so do read [Other notes](#other-notes) before you link your account.

## Quickstart

Paste this into your coding agent:

```
Install dwmkerr/whatsapp.nvim
```

Or add it to your plugin manager yourself, see [Installation](#installation). Then run `:WhatsApp login` to pair with your phone.

## Features

### Welcome

<img src="./docs/splash.svg" align="left" width="66%" alt="The splash screen with the main shortcuts">

`:WhatsApp` opens the chat list, with the main shortcuts on the right.

`nvim +WhatsApp` starts Neovim straight into it.

<br clear="left">

### Login

<img src="./docs/qr.svg" align="left" width="66%" alt="The pairing QR code in the chat pane">

`:WhatsApp login` shows a QR code. On your phone go to Settings > Linked Devices > Link a Device and scan it.

`:WhatsApp logout` unlinks the device and forgets the local session.

<br clear="left">

### Chats and messages

<img src="./docs/chat.svg" align="left" width="66%" alt="A chat with replies, an edit and your own message">

Unread chats show their count on the left. `<CR>` opens a chat, `i` opens it and starts composing, and `:w` sends.

Read state, typing and presence follow the phone. `g?` shows every key, or see the [keyboard shortcuts](./dist/README.md#use).

<br clear="left">

### Find

<img src="./docs/find.svg" align="left" width="66%" alt="Searching for a contact with g/, writing to them, and the draft at the top of the list">

`g/` searches your chats and contacts from any pane, filtering the list as you type. Contacts you have no chat with yet show as `new`; `<CR>` opens one and you can start writing.

A chat with an unsent message says `draft` and stays at the top of the list, even after a restart.

<br clear="left">

### Attachments

<img src="./docs/media.svg" align="left" width="66%" alt="A group chat with a voice note and the keys for attachments">

Attachments show as a tag: `⇣` is not downloaded yet, `✓` is in the local cache. `[m` and `]m` move between them, and `gx` downloads and opens one.

Links open whole even when they wrap, with a click or `gx`.

<br clear="left">

Please be careful. If someone has sent something malicious, opening it could in the worst case lead to code execution. There are some best-effort protections[^1], and every open asks for confirmation.

### Images

<img src="./docs/images.png" align="left" width="66%" alt="A picture inside its bubble in Ghostty">

In a terminal that speaks the Kitty graphics protocol, such as Ghostty or kitty, pictures show inside their bubble. Elsewhere you get the tag and `gx` opens the file.

See [Configuration](./docs/configuration.md#images) for the options, and for [SSH and tmux](./docs/configuration.md#remote-and-tmux).

<br clear="left">

### Videos

<img src="./docs/videos.png" align="left" width="66%" alt="A video's thumbnail inside its bubble, with the duration under it">

Videos show the thumbnail the phone embeds, with the duration under it, in the same terminals as pictures. `gx` downloads and opens the video.

<br clear="left">

### Other bits and pieces

- New messages in other chats show through `vim.notify`. `notify = false` turns this off.
- While a chat is open and the terminal has focus, contacts see you as online and you see them typing, as on the phone.
- WhatsApp switches like a single buffer: open a file from any pane and it takes the whole view, then `<C-^>` or `:b WhatsApp` brings it back as you left it.
- Reactions show on their message and update live; `r` reacts, shows who reacted, and takes yours back.
- Hebrew, Arabic and other right-to-left text reads right to left, and you can search it. See [Configuration](./docs/configuration.md#right-to-left-text).

## Configuration

There are various options available to customise WhatsApp, controlling how images are rendered, keyboard shortcuts, and more. Check the [Configuration](./docs/configuration.md) documentation for details.

## Installation

Install with your plugin manager. The build step compiles the bridge, so it needs Go and a C compiler.

```vim
" vim-plug
Plug 'dwmkerr/whatsapp.nvim', { 'rtp': 'dist', 'do': 'make build' }
```

```lua
-- lazy.nvim
{
  "dwmkerr/whatsapp.nvim",
  build = "make build",
  config = function(plugin)
    -- lazy.nvim only sources plugin/ from the repository root, so source
    -- the one in dist/ that defines :WhatsApp.
    vim.opt.rtp:append(plugin.dir .. "/dist")
    vim.cmd.source(plugin.dir .. "/dist/plugin/whatsapp.lua")
    require("whatsapp").setup()
  end,
}
```

## Building from source

Check [`whatsapp.nvim.sh`](./whatsapp.nvim.sh) to build from source. For convenience, the pre-compiled version is in the [`./dist/`](./dist) folder.

## Developer guide

Run from a local clone:

```sh
git clone https://github.com/dwmkerr/whatsapp.nvim.git
cd whatsapp.nvim
# Compile the plugin (needs Go and a C compiler).
make build

# Don't forget to change vimrc/nvim config to:
# Plug '~/repos/whatsapp.nvim', { 'rtp': 'dist', 'do': 'make build' }
```

`make test` runs the Go and Lua tests, and `make demo` opens the plugin against an invented account with no phone needed (see [`docs/development.md`](./docs/development.md)). Plugin layout, bridge protocol and options are in [`dist/README.md`](./dist/README.md).

I have found that when working live in WhatsApp, the best flow is:

```sh
# Close vim, rebuild, run:
make -C ~/repos/whatsapp.nvim/dist build && nvim +WhatsApp
```

## Other notes

This is built on the unofficial client [whatsmeow](https://github.com/tulir/whatsmeow). As that repository notes, using it may violate the WhatsApp terms of service. The plugin comes with no warranty.

[^1]: Downloads stream to a temporary file and are verified before entering the cache, each attachment is limited to 25 MiB, file extensions come from a short list of recognised MIME types (anything else becomes `.bin`), and nothing is ever opened without a confirmation prompt.

## Contributing

Thank you to everyone who has contributed:

<a href="https://github.com/dwmkerr/whatsapp.nvim/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=dwmkerr/whatsapp.nvim" alt="Avatars of the people who have contributed to whatsapp.nvim">
</a>
