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

The dataset is meant to grow. When a bug comes from a real account, add the smallest set of events that reproduces it, with invented people, and say why in the event's `note`. Keep existing chats stable so earlier recordings stay comparable; add new people and chats rather than rewriting old ones. Then add a row to the edge case table in the [README](../README.md#synthetic-account).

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
| `message` | `chat`, `from`, `id`, `text`, `media`, `caption`, `filename`, `reply_to`, `quoted_text`, `quoted_from`, `edit_of`, `edit_kind`, `hd_of`, `poll`, `history_notice`, `hidden`, `push_name`, `at` | `events.Message`, live or replayed from offline |
| `mark_read` | `chat`, `read`, `full_sync`, `at` | `events.MarkChatAsRead`, the phone's mark read or unread |
| `archive` | `chat`, `archived`, `full_sync`, `at` | `events.Archive` |
| `read_receipt` | `chat`, `ids`, `at` | `events.Receipt` of type read from our own phone |
| `offline_preview` | `messages` | `events.OfflineSyncPreview` |
| `offline_done` | `messages` | `events.OfflineSyncCompleted` |
| `group_info` | `chat`, `name`, `members`, `joined_only` | Not an event: group info requests for `chat` succeed from here on, and fail before it. `members` lists participant JIDs, `"me"` for you; a group without a subject has `members` and no `name`. With `joined_only`, only the joined-groups list names it |
| `group_change` | `chat`, `from`, `subject`, `join`, `leave`, `at` | `events.GroupInfo`: someone renamed the group (`subject`, `""` when removed) or changed its members. Later group info answers follow the change |
| `joined_group` | `chat`, `from`, `name`, `members` | `events.JoinedGroup`: you were added to a new group. Group info answers for `chat` succeed from here on |
| `typing` | `chat`, `from`, `state`, `media` | `events.ChatPresence`: someone starts typing (`state` `composing`, the default) or stops (`paused`). `media` `audio` means recording a voice note |

In messages, `from` is `"me"`, a contact's JID, or empty for the other person in a direct chat; group messages need it. `media` is one of `image`, `sticker`, `voice`, `video` or `document`. Media shows as a tag and has nothing to download.

`edit_of` makes a message an edit of an earlier one from the same sender, with `text` as the new content. `edit_kind` is `secret` (the default), encrypted with the original's secret as group edits arrive, or `plain`, a protocol message. The fixture stores the secret form's content unencrypted, because it has no keys. `hd_of` makes an image the HD copy of an earlier image. `poll` is a poll's question, sent in the newest poll format. `hidden` makes the message the stand-in linked devices get for one only the phone may show, such as a business's one-time code. `history_notice` makes the message the notice a member sends when they add people to a group and share recent history with them: `{ "to": [JIDs], "since": "-3h" }`, where `since` is when the shared history starts.

The bridge checks the whole file at startup and refuses unknown fields, event types and media, duplicate message ids and group messages without a sender. `TestSyntheticFixtureReplaysThroughTheBridge` replays the dataset on every `make test`.

## README demo

`docs/demo.svg` is recorded from the real plugin, not drawn. `make demo-svg` runs bash and Neovim in a pseudo-terminal against [`docs/demo/fixture.json`](./demo/fixture.json), plays the beats in [`docs/demo/script.json`](./demo/script.json) and saves each screen with its colours. [`render.py`](./demo/render.py) turns those screens into an SVG that animates with CSS alone, so it plays inside an `<img>` on GitHub and stays sharp at any size. With `prefers-reduced-motion` it shows the last frame.

Re-record after a UI change. It needs `pip install pyte` and takes about 45 seconds, most of it waiting off camera for the fixture's replies.

- **Beats**: `type` types text at `cps` characters a second, `keys` sends keys as they are, `until` waits off camera for text on screen and `hold` pauses. `watch` waits on camera in real time, so the typing dots animate at their own speed. Every other time in the SVG comes from the beats, not the clock, so a slow machine records the same film.
- **Config**: `"config": "user"` runs your own Neovim, which must load the plugin from this checkout, with the fixture and a throwaway store set after your config. The committed demo uses the maintainer's config (airline, onedark). Use `"config": "clean"` for plain Neovim.
- **Theme**: `theme` gives the terminal's colours and font, for cells that keep the terminal default: the shell, and anything a colourscheme leaves to the terminal.
- **Camera**: each entry in `camera` eases in on a region of cells (`cols`, `rows`) at `at` seconds, holds for `hold` and eases out. The current demo has none.
- **Chats**: the names and messages copy the original README video. The unread counts are invented. The clock is set to the afternoon whenever it is recorded, so times read like a working day.
