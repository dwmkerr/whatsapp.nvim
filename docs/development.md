# Development

```bash
make build   # build the Go bridge into dist/bin/wa-bridge
make test    # Go and Lua tests
make dev     # open Neovim with your real account
make demo    # open Neovim with a synthetic account, no phone needed
```

## Synthetic account

`make demo` starts a clean Neovim (no user config) with the plugin from this checkout. The bridge runs with `-fixture`: instead of connecting to WhatsApp it replays a timeline of events from [`dist/test/fixtures/synthetic.json`](../dist/test/fixtures/synthetic.json) through the same handlers that process live traffic. A bug in how the bridge reads history, read state or archive events shows up in the demo the same way it does on a real account.

Use it for screenshots, recordings and reproducing bugs. Everything in it is invented: names, messages, and phone numbers from the UK drama range (`+44 7700 900xxx`). The store is a temporary directory that is deleted on exit; `-store` is ignored.

Point at another file with `make demo FIXTURE=path/to/file.json`, or set `fixture = "path"` in `setup()`.

### Growing the dataset

The dataset is meant to grow. When a bug comes from a real account, add the smallest set of events that reproduces it, with invented people, and say why in the event's `note`. Keep existing chats stable so earlier recordings stay comparable; add new people and chats rather than rewriting old ones. Then add a row to the table below.

It covers these edge cases:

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
| Right-to-left text: Hebrew and Arabic mixed with English, times, prices, brackets, a link, a caption, a reply and a paragraph that wraps; names in Hebrew | נועה שחר, ועד הבית | |
| Reactions: several on one message, one on my message, in history; added, changed and taken back while open | Supper Club | |

### Format

```json
{
  "me": { "phone": "447700900000", "name": "Sam" },
  "contacts": [{ "jid": "447700900101@s.whatsapp.net", "name": "Ada Fenwick" }],
  "groups": [{ "jid": "120363400000000001@g.us", "name": "Boulder Wednesdays" }],
  "events": [
    { "type": "history", "progress": 50, "conversations": [
      { "jid": "447700900101@s.whatsapp.net", "unread": 1, "archived": false, "marked_unread": false,
        "messages": [{ "id": "ADA01", "text": "Saturday?", "at": "-26h" }] }
    ] },
    { "type": "message", "chat": "447700900101@s.whatsapp.net", "text": "Café at 10", "at": "-5m", "delay_ms": 400 }
  ]
}
```

Every event takes an optional `note` and `delay_ms`, a pause before the event so recordings show progress. `make demo PACE=4` stretches every pause four times, for screen captures too slow to catch a state that lasts under a second. Message times (`at`) are Go durations from when the replay starts, such as `-26h`, or RFC 3339 timestamps.

| `type` | Fields | Replays as |
| --- | --- | --- |
| `history` | `progress`, `conversations` | `events.HistorySync`, one chunk of the sync after pairing |
| `message` | `chat`, `from`, `id`, `text`, `media`, `caption`, `filename`, `reply_to`, `quoted_text`, `quoted_from`, `edit_of`, `edit_kind`, `hd_of`, `gif`, `mentions`, `poll`, `history_notice`, `hidden`, `react_to`, `reaction`, `reactions`, `push_name`, `at` | `events.Message`, live or replayed from offline |
| `mark_read` | `chat`, `read`, `full_sync`, `at` | `events.MarkChatAsRead`, the phone's mark read or unread |
| `archive` | `chat`, `archived`, `full_sync`, `at` | `events.Archive` |
| `read_receipt` | `chat`, `ids`, `at` | `events.Receipt` of type read from our own phone |
| `offline_preview` | `messages` | `events.OfflineSyncPreview` |
| `offline_done` | `messages` | `events.OfflineSyncCompleted` |
| `group_info` | `chat`, `name`, `members`, `joined_only` | Not an event: group info requests for `chat` succeed from here on, and fail before it. `members` lists participant JIDs, `"me"` for you; a group without a subject has `members` and no `name`. With `joined_only`, only the joined-groups list names it |
| `group_change` | `chat`, `from`, `subject`, `join`, `leave`, `at` | `events.GroupInfo`: someone renamed the group (`subject`, `""` when removed) or changed its members. Later group info answers follow the change |
| `joined_group` | `chat`, `from`, `name`, `members` | `events.JoinedGroup`: you were added to a new group. Group info answers for `chat` succeed from here on |
| `typing` | `chat`, `from`, `state`, `media` | `events.ChatPresence`: someone starts typing (`state` `composing`, the default) or stops (`paused`). `media` `audio` means recording a voice note |

In messages, `from` is `"me"`, a contact's JID, or empty for the other person in a direct chat; group messages need it. `media` is one of `image`, `sticker`, `voice`, `video` or `document`. Media shows as a tag and has nothing to download. Every video carries a small generated thumbnail, as the phone embeds one, and `gif` makes a video one the phone plays on a loop.

`edit_of` makes a message an edit of an earlier one from the same sender, with `text` as the new content. `edit_kind` is `secret` (the default), encrypted with the original's secret as group edits arrive, or `plain`, a protocol message. The fixture stores the secret form's content unencrypted, because it has no keys. `hd_of` makes an image the HD copy of an earlier image. `poll` is a poll's question, sent in the newest poll format. `mentions` lists the JIDs a message mentions, which its text names as `@<user>`; groups mention people by their linked-device id (`…@lid`), and a contact's optional `lid` maps that id to the contact, as the server does. `react_to` with `reaction` makes the message a reaction to an earlier one, and an empty `reaction` takes the sender's back. `reactions` is a list of `{ "from", "emoji" }` that a message carries in history, as the phone sends them. `hidden` makes the message the stand-in linked devices get for one only the phone may show, such as a business's one-time code. `history_notice` makes the message the notice a member sends when they add people to a group and share recent history with them: `{ "to": [JIDs], "since": "-3h" }`, where `since` is when the shared history starts.

The bridge checks the whole file at startup and refuses unknown fields, event types and media, duplicate message ids and group messages without a sender. `TestSyntheticFixtureReplaysThroughTheBridge` replays the dataset on every `make test`.

## README demo and screenshots

`docs/demo.svg` and the screenshots in the README (`docs/splash.svg`, `docs/qr.svg`, `docs/chat.svg`, `docs/find.svg`, `docs/media.svg`) are recorded from the real plugin, not drawn. `make demo-svg` runs bash and Neovim in a pseudo-terminal for each script in [`docs/demo/`](./demo/), plays its beats against its fixture and saves each screen with its colours. [`render.py`](./demo/render.py) turns those screens into an SVG that animates with CSS alone, so it plays inside an `<img>` on GitHub and stays sharp at any size. With `prefers-reduced-motion` it shows the last frame. A script with `"still": true` keeps only its last screen, for a screenshot. The QR screenshot shows a stand-in from [`qr-code.json`](./demo/qr-code.json), drawn the way the bridge draws a code but linking to this repository, because a real pairing code is a secret while it is valid.

Re-record after a UI change. It needs `pip install pyte` and takes about a minute, most of it waiting off camera for the fixture's replies. `docs/images.png` shows pictures through the Kitty graphics protocol, which the recorder can't capture, so it is still a Ghostty screenshot.

- **Beats**: `type` types text at `cps` characters a second, `keys` sends keys as they are, `until` waits off camera for text on screen and `hold` pauses. `watch` waits on camera in real time, so the typing dots animate at their own speed. Every other time in the SVG comes from the beats, not the clock, so a slow machine records the same film.
- **Config**: `"config": "user"` runs your own Neovim, which must load the plugin from this checkout, with the fixture and a throwaway store set after your config. The committed recordings use the maintainer's config (airline, onedark). Use `"config": "clean"` for plain Neovim.
- **Theme**: `theme` gives the terminal's colours and font, for cells that keep the terminal default: the shell, and anything a colourscheme leaves to the terminal.
- **Camera**: each entry in `camera` eases in on a region of cells (`cols`, `rows`) at `at` seconds, holds for `hold` and eases out. None of the current scripts use it.
- **Chats**: the demo's names and messages copy the original README video, with invented unread counts. The screenshots use the synthetic account. The clock is set to the afternoon whenever they are recorded, so times read like a working day.
