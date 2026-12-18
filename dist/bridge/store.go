package main

import (
	"database/sql"
	"fmt"
	"os"
	"strings"
	"time"

	_ "github.com/mattn/go-sqlite3"
)

// Chat is one row of the chat list as the editor sees it.
type Chat struct {
	JID      string `json:"jid"`
	Name     string `json:"name"`
	IsGroup  bool   `json:"is_group"`
	LastTS   int64  `json:"last_ts"`
	Unread   int    `json:"unread"`
	Archived bool   `json:"archived,omitempty"`
	LastText string `json:"last_text,omitempty"`

	membersName string // a group without a subject, named after its members; see displayName
}

// Message is one row of a conversation as the editor sees it.
type Message struct {
	ID         string `json:"id"`
	ChatJID    string `json:"chat_jid"`
	Sender     string `json:"sender"`
	SenderName string `json:"sender_name"`
	Text       string `json:"text"`
	TS         int64  `json:"ts"`
	FromMe     bool   `json:"from_me"`
	MediaType  string `json:"media_type,omitempty"`
	Filename   string `json:"filename,omitempty"`
	QuotedID   string `json:"quoted_id,omitempty"`
	QuotedText string `json:"quoted_text,omitempty"`
	// What the quote needs when the quoted message has no text: who sent it
	// ("me" for our own) and its media, so the editor can show a tag.
	QuotedSender   string `json:"quoted_sender,omitempty"`
	QuotedMedia    string `json:"quoted_media_type,omitempty"`
	QuotedFilename string `json:"quoted_filename,omitempty"`
	Seconds        int    `json:"seconds,omitempty"`
	Waveform       []int  `json:"waveform,omitempty"`
	// Thumb is the path of a video's embedded thumbnail, written next to
	// the media cache; the video itself may never be downloaded.
	Thumb  string `json:"thumb,omitempty"`
	Gif    bool   `json:"gif,omitempty"`
	Cached bool   `json:"cached,omitempty"`
	Edited bool   `json:"edited,omitempty"`
	// Reactions groups the emoji people put on the message, most used first.
	Reactions []Reaction `json:"reactions,omitempty"`
	raw       []byte
}

type Store struct {
	db *sql.DB
	// ArchiveUnknown is set when the chats already stored may not know which
	// of them are archived: the store predates the archived column, or the
	// bridge that filled it dropped the archive snapshot sent after pairing.
	ArchiveUnknown bool
}

const schema = `
CREATE TABLE IF NOT EXISTS chats (
	jid TEXT PRIMARY KEY,
	name TEXT NOT NULL DEFAULT '',
	is_group INTEGER NOT NULL DEFAULT 0,
	last_ts INTEGER NOT NULL DEFAULT 0,
	unread INTEGER NOT NULL DEFAULT 0,
	archived INTEGER NOT NULL DEFAULT 0,
	members_name TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS messages (
	id TEXT NOT NULL,
	chat_jid TEXT NOT NULL,
	sender TEXT NOT NULL DEFAULT '',
	sender_name TEXT NOT NULL DEFAULT '',
	text TEXT NOT NULL DEFAULT '',
	ts INTEGER NOT NULL,
	from_me INTEGER NOT NULL DEFAULT 0,
	media_type TEXT NOT NULL DEFAULT '',
	filename TEXT NOT NULL DEFAULT '',
	quoted_id TEXT NOT NULL DEFAULT '',
	raw BLOB,
	edited INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (id, chat_jid)
);
CREATE INDEX IF NOT EXISTS messages_chat_ts ON messages(chat_jid, ts);
-- One reaction per person per message, as on the phone. A removed reaction
-- keeps its row with an empty emoji, so a late copy of an older reaction
-- cannot bring it back.
CREATE TABLE IF NOT EXISTS reactions (
	chat_jid TEXT NOT NULL,
	msg_id TEXT NOT NULL,
	sender TEXT NOT NULL,
	emoji TEXT NOT NULL DEFAULT '',
	ts_ms INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (chat_jid, msg_id, sender)
);
`

func OpenStore(path string) (*Store, error) {
	db, err := sql.Open("sqlite3", "file:"+path+"?_journal_mode=WAL&_busy_timeout=5000")
	if err != nil {
		return nil, err
	}
	if _, err := db.Exec(schema); err != nil {
		db.Close()
		return nil, fmt.Errorf("init schema: %w", err)
	}
	added, err := addColumn(db, "chats", "archived", "INTEGER NOT NULL DEFAULT 0")
	if err != nil {
		db.Close()
		return nil, fmt.Errorf("migrate chats: %w", err)
	}
	if _, err := addColumn(db, "chats", "members_name", "TEXT NOT NULL DEFAULT ''"); err != nil {
		db.Close()
		return nil, fmt.Errorf("migrate chats: %w", err)
	}
	if _, err := addColumn(db, "messages", "edited", "INTEGER NOT NULL DEFAULT 0"); err != nil {
		db.Close()
		return nil, fmt.Errorf("migrate messages: %w", err)
	}
	stale, err := archiveStale(db)
	if err != nil {
		db.Close()
		return nil, fmt.Errorf("migrate chats: %w", err)
	}
	restrictFile(path)
	return &Store{db: db, ArchiveUnknown: added || stale}, nil
}

// archiveVersion marks a store filled by a bridge that kept every archive
// flag. Before 1, flags that arrived before their chat were lost; before 2,
// whatsmeow never passed the archive snapshot to the bridge at all.
const archiveVersion = 2

// archiveStale reports whether a store with chats in it was filled before
// archiveVersion, and stamps the store so it only asks once.
func archiveStale(db *sql.DB) (bool, error) {
	var version, chats int
	if err := db.QueryRow(`PRAGMA user_version`).Scan(&version); err != nil {
		return false, err
	}
	if version >= archiveVersion {
		return false, nil
	}
	if err := db.QueryRow(`SELECT COUNT(*) FROM chats`).Scan(&chats); err != nil {
		return false, err
	}
	if _, err := db.Exec(fmt.Sprintf(`PRAGMA user_version = %d`, archiveVersion)); err != nil {
		return false, err
	}
	return chats > 0, nil
}

// addColumn brings a store created by an older bridge up to the current
// schema. CREATE TABLE IF NOT EXISTS leaves an existing table as it was.
func addColumn(db *sql.DB, table, column, def string) (bool, error) {
	rows, err := db.Query(`SELECT name FROM pragma_table_info(?)`, table)
	if err != nil {
		return false, err
	}
	defer rows.Close()
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			return false, err
		}
		if name == column {
			return false, nil
		}
	}
	if err := rows.Err(); err != nil {
		return false, err
	}
	rows.Close()
	_, err = db.Exec(`ALTER TABLE ` + table + ` ADD COLUMN ` + column + ` ` + def)
	return err == nil, err
}

func (s *Store) Close() error { return s.db.Close() }

// UpsertChat keeps the newest timestamp and never overwrites a known name
// with an empty one.
func (s *Store) UpsertChat(jid, name string, isGroup bool, ts int64) error {
	_, err := s.db.Exec(`
		INSERT INTO chats (jid, name, is_group, last_ts) VALUES (?, ?, ?, ?)
		ON CONFLICT(jid) DO UPDATE SET
			name = CASE WHEN excluded.name <> '' THEN excluded.name ELSE chats.name END,
			is_group = excluded.is_group,
			last_ts = MAX(chats.last_ts, excluded.last_ts)`,
		jid, name, boolInt(isGroup), ts)
	return err
}

// InsertMessage returns true when the row is new. Duplicates (history sync
// replaying a live message) are ignored.
func (s *Store) InsertMessage(m Message) (bool, error) {
	res, err := s.db.Exec(`
		INSERT OR IGNORE INTO messages
			(id, chat_jid, sender, sender_name, text, ts, from_me, media_type, filename, quoted_id, raw)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		m.ID, m.ChatJID, m.Sender, m.SenderName, m.Text, m.TS, boolInt(m.FromMe),
		m.MediaType, m.Filename, m.QuotedID, m.raw)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

// RenameChat sets a display name and fixes sender names on stored messages
// from that contact, so history rendered before contacts synced catches up.
func (s *Store) RenameChat(jid, name string) error {
	if name == "" {
		return nil
	}
	if _, err := s.db.Exec(`UPDATE chats SET name = ? WHERE jid = ?`, name, jid); err != nil {
		return err
	}
	_, err := s.db.Exec(`UPDATE messages SET sender_name = ? WHERE sender = ? AND from_me = 0`, name, jid)
	return err
}

// ClearChatName forgets a group's subject after it was removed, so the
// group shows its members' names again.
func (s *Store) ClearChatName(jid string) error {
	_, err := s.db.Exec(`UPDATE chats SET name = '' WHERE jid = ?`, jid)
	return err
}

// SetMembersName records the name built from a group's members, and reports
// whether it changed. It can arrive before the group's first message.
func (s *Store) SetMembersName(jid, name string) (bool, error) {
	if name == "" {
		return false, nil
	}
	res, err := s.db.Exec(`
		INSERT INTO chats (jid, is_group, members_name) VALUES (?, 1, ?)
		ON CONFLICT(jid) DO UPDATE SET members_name = excluded.members_name
		WHERE chats.members_name <> excluded.members_name`, jid, name)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

func (s *Store) MembersName(jid string) string {
	var name string
	_ = s.db.QueryRow(`SELECT members_name FROM chats WHERE jid = ?`, jid).Scan(&name)
	return name
}

// UnnamedChats lists chats whose name is still a phone number, in full or
// masked, or empty.
func (s *Store) UnnamedChats() ([]Chat, error) {
	// 'Group <id>' rows were stored as names by older bridges when a group
	// lookup failed; retrying them is how those stores recover.
	rows, err := s.db.Query(`SELECT jid, name, is_group FROM chats WHERE name = ''
		OR name = substr(jid, 1, instr(jid, '@') - 1)
		OR name = '+' || substr(jid, 1, instr(jid, '@') - 1)
		OR (name LIKE '+%' AND instr(name, '∙') > 0)
		OR (is_group = 1 AND name = 'Group ' || substr(jid, 1, instr(jid, '@') - 1))`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Chat
	for rows.Next() {
		var c Chat
		var isGroup int
		if err := rows.Scan(&c.JID, &c.Name, &isGroup); err != nil {
			return nil, err
		}
		c.IsGroup = isGroup == 1
		out = append(out, c)
	}
	return out, rows.Err()
}

// Reset drops cached chats and messages, used on logout so a later pair
// starts from the new account's history sync.
func (s *Store) Reset() error {
	_, err := s.db.Exec(`DELETE FROM messages; DELETE FROM chats;`)
	return err
}

func (s *Store) IncrementUnread(jid string) error {
	_, err := s.db.Exec(`UPDATE chats SET unread = unread + 1 WHERE jid = ?`, jid)
	return err
}

func (s *Store) ClearUnread(jid string) error {
	_, err := s.db.Exec(`UPDATE chats SET unread = 0 WHERE jid = ?`, jid)
	return err
}

// SetArchived creates the row when the chat is not stored yet. Right after
// pairing the archive snapshot lands minutes before history stores the
// chats it names, and an update alone would drop the flag for good. The row
// stays out of the list until a message gives it a timestamp.
func (s *Store) SetArchived(jid string, archived bool) error {
	_, err := s.db.Exec(`
		INSERT INTO chats (jid, is_group, archived) VALUES (?, ?, ?)
		ON CONFLICT(jid) DO UPDATE SET archived = excluded.archived`,
		jid, boolInt(strings.HasSuffix(jid, "@g.us")), boolInt(archived))
	return err
}

func (s *Store) SetUnread(jid string, n int) error {
	_, err := s.db.Exec(`UPDATE chats SET unread = ? WHERE jid = ?`, n, jid)
	return err
}

// MarkUnread flags a chat unread the way the phone does: at least one
// unread, keeping a real count that is already higher.
func (s *Store) MarkUnread(jid string) error {
	_, err := s.db.Exec(`UPDATE chats SET unread = MAX(unread, 1) WHERE jid = ?`, jid)
	return err
}

// ReadUpTo lowers a chat's unread count to the incoming messages newer than
// ts, the time of the newest message read on another device. It never
// raises the count: a receipt only ever says that something was read.
func (s *Store) ReadUpTo(jid string, ts int64) error {
	_, err := s.db.Exec(`
		UPDATE chats SET unread = MIN(unread, (
			SELECT COUNT(*) FROM messages WHERE chat_jid = ? AND from_me = 0 AND ts > ?
		)) WHERE jid = ?`, jid, ts, jid)
	return err
}

// CapUnreadAtOwnReply applies the phone's rule that sending in a chat reads
// it, so no chat counts more unread messages than arrived after the last
// one sent from this account. It repairs counts left behind by read
// receipts this store never saw.
func (s *Store) CapUnreadAtOwnReply() error {
	_, err := s.db.Exec(`
		UPDATE chats SET unread = MIN(unread, (
			SELECT COUNT(*) FROM messages m WHERE m.chat_jid = chats.jid AND m.from_me = 0
			AND m.ts > (SELECT MAX(o.ts) FROM messages o WHERE o.chat_jid = chats.jid AND o.from_me = 1)
		)) WHERE unread > 0
		AND EXISTS (SELECT 1 FROM messages o WHERE o.chat_jid = chats.jid AND o.from_me = 1)`)
	return err
}

func (s *Store) ChatName(jid string) string {
	var name string
	_ = s.db.QueryRow(`SELECT name FROM chats WHERE jid = ?`, jid).Scan(&name)
	return name
}

func (s *Store) GetChat(jid string) (Chat, error) {
	var c Chat
	var isGroup, archived int
	err := s.db.QueryRow(`SELECT jid, name, is_group, last_ts, unread, archived, members_name FROM chats WHERE jid = ?`, jid).
		Scan(&c.JID, &c.Name, &isGroup, &c.LastTS, &c.Unread, &archived, &c.membersName)
	c.IsGroup = isGroup == 1
	c.Archived = archived == 1
	c.Name = displayName(c)
	return c, err
}

// groupPlaceholder names a group until its real name arrives.
func groupPlaceholder(user string) string {
	return "Group " + user
}

// displayName fills in a name for a group without one: its members' names
// for a group created without a subject, or a placeholder while the bridge
// cannot name it yet. Only the editor sees either; the store keeps the name
// empty so the next RefreshNames asks again.
func displayName(c Chat) string {
	if !c.IsGroup {
		return c.Name
	}
	user, _, _ := strings.Cut(c.JID, "@")
	// Older bridges stored the placeholder as the name.
	if c.Name != "" && c.Name != groupPlaceholder(user) {
		return c.Name
	}
	if c.membersName != "" {
		return c.membersName
	}
	return groupPlaceholder(user)
}

func (s *Store) ListChats() ([]Chat, error) {
	rows, err := s.db.Query(`
		SELECT c.jid, c.name, c.is_group, c.last_ts, c.unread, c.archived, c.members_name,
			COALESCE((SELECT text FROM messages m WHERE m.chat_jid = c.jid ORDER BY ts DESC LIMIT 1), '')
		FROM chats c
		WHERE c.last_ts > 0
		ORDER BY c.last_ts DESC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Chat{}
	for rows.Next() {
		var c Chat
		var isGroup, archived int
		if err := rows.Scan(&c.JID, &c.Name, &isGroup, &c.LastTS, &c.Unread, &archived, &c.membersName, &c.LastText); err != nil {
			return nil, err
		}
		c.IsGroup = isGroup == 1
		c.Archived = archived == 1
		c.Name = displayName(c)
		out = append(out, c)
	}
	return out, rows.Err()
}

// ListMessages returns up to limit messages before beforeTS (0 = newest),
// oldest first so the editor can append in order.
func (s *Store) ListMessages(jid string, limit int, beforeTS int64) ([]Message, error) {
	if limit <= 0 {
		limit = 100
	}
	if beforeTS <= 0 {
		beforeTS = time.Now().Unix() + 86400
	}
	rows, err := s.db.Query(`
		SELECT m.id, m.chat_jid, m.sender, m.sender_name, m.text, m.ts, m.from_me, m.media_type, m.filename, m.quoted_id,
			COALESCE((SELECT q.text FROM messages q WHERE q.id = m.quoted_id AND q.chat_jid = m.chat_jid), ''), m.raw, m.edited
		FROM messages m
		WHERE m.chat_jid = ? AND m.ts < ?
		ORDER BY m.ts DESC LIMIT ?`, jid, beforeTS, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Message
	for rows.Next() {
		var m Message
		var fromMe, edited int
		if err := rows.Scan(&m.ID, &m.ChatJID, &m.Sender, &m.SenderName, &m.Text, &m.TS, &fromMe,
			&m.MediaType, &m.Filename, &m.QuotedID, &m.QuotedText, &m.raw, &edited); err != nil {
			return nil, err
		}
		m.FromMe = fromMe == 1
		m.Edited = edited == 1
		out = append(out, m)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for i, j := 0, len(out)-1; i < j; i, j = i+1, j-1 {
		out[i], out[j] = out[j], out[i]
	}
	if out == nil {
		out = []Message{}
	}
	return out, nil
}

func (s *Store) GetMessage(jid, id string) (Message, error) {
	var m Message
	var fromMe, edited int
	err := s.db.QueryRow(`
		SELECT id, chat_jid, sender, sender_name, text, ts, from_me, media_type, filename, quoted_id, raw, edited
		FROM messages WHERE chat_jid = ? AND id = ?`, jid, id).
		Scan(&m.ID, &m.ChatJID, &m.Sender, &m.SenderName, &m.Text, &m.TS, &fromMe,
			&m.MediaType, &m.Filename, &m.QuotedID, &m.raw, &edited)
	m.FromMe = fromMe == 1
	m.Edited = edited == 1
	return m, err
}

// Reaction is one emoji on a message and who chose it, in the order they
// reacted. Mine says whether we are among them.
type Reaction struct {
	Emoji string   `json:"emoji"`
	Count int      `json:"count"`
	Mine  bool     `json:"mine,omitempty"`
	Who   []string `json:"who"`
	first int64
}

// SetReaction records sender's reaction to a message, replacing their
// previous one; an empty emoji takes it back. A reaction older than the one
// stored is ignored, since copies arrive out of order between history and
// live traffic. Reports whether anything changed.
func (s *Store) SetReaction(chat, msgID, sender, emoji string, tsMS int64) (bool, error) {
	res, err := s.db.Exec(`
		INSERT INTO reactions (chat_jid, msg_id, sender, emoji, ts_ms) VALUES (?, ?, ?, ?, ?)
		ON CONFLICT (chat_jid, msg_id, sender) DO UPDATE SET emoji = excluded.emoji, ts_ms = excluded.ts_ms
		WHERE excluded.ts_ms >= reactions.ts_ms AND excluded.emoji != reactions.emoji`,
		chat, msgID, sender, emoji, tsMS)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

// ReactionRow is one person's current reaction.
type ReactionRow struct {
	MsgID, Sender, Emoji string
	TS                   int64
}

// Reactions returns the current reactions to the given messages, oldest
// first.
func (s *Store) Reactions(chat string, ids []string) ([]ReactionRow, error) {
	if len(ids) == 0 {
		return nil, nil
	}
	args := []interface{}{chat}
	marks := make([]string, len(ids))
	for i, id := range ids {
		marks[i] = "?"
		args = append(args, id)
	}
	rows, err := s.db.Query(`SELECT msg_id, sender, emoji, ts_ms FROM reactions
		WHERE chat_jid = ? AND emoji != '' AND msg_id IN (`+strings.Join(marks, ",")+`)
		ORDER BY ts_ms, sender`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []ReactionRow
	for rows.Next() {
		var r ReactionRow
		if err := rows.Scan(&r.MsgID, &r.Sender, &r.Emoji, &r.TS); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// EditMessage replaces a message's text after its sender edited it, and
// reports whether the message was stored.
func (s *Store) EditMessage(jid, id, text string) (bool, error) {
	res, err := s.db.Exec(`UPDATE messages SET text = ?, edited = 1 WHERE chat_jid = ? AND id = ?`, text, jid, id)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

// UnsupportedMessages lists rows stored as unsupported, for RepairUnsupported
// to read again with a newer extract.
func (s *Store) UnsupportedMessages() ([]Message, error) {
	rows, err := s.db.Query(`SELECT id, chat_jid, sender, ts, from_me, raw FROM messages WHERE text = ? AND raw IS NOT NULL`, unsupportedText)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Message
	for rows.Next() {
		var m Message
		var fromMe int
		if err := rows.Scan(&m.ID, &m.ChatJID, &m.Sender, &m.TS, &fromMe, &m.raw); err != nil {
			return nil, err
		}
		m.FromMe = fromMe == 1
		out = append(out, m)
	}
	return out, rows.Err()
}

func (s *Store) SetMessageContent(jid, id, text, mediaType, filename string) error {
	_, err := s.db.Exec(`UPDATE messages SET text = ?, media_type = ?, filename = ? WHERE chat_jid = ? AND id = ?`,
		text, mediaType, filename, jid, id)
	return err
}

func (s *Store) DeleteMessage(jid, id string) error {
	_, err := s.db.Exec(`DELETE FROM messages WHERE chat_jid = ? AND id = ?`, jid, id)
	return err
}

// RecentUnreadIDs lists incoming message ids newer than the last outgoing
// one, which is what WhatsApp expects in a read receipt.
func (s *Store) RecentIncoming(jid string, limit int) ([]Message, error) {
	rows, err := s.db.Query(`
		SELECT id, sender FROM messages
		WHERE chat_jid = ? AND from_me = 0
		ORDER BY ts DESC LIMIT ?`, jid, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Message
	for rows.Next() {
		var m Message
		if err := rows.Scan(&m.ID, &m.Sender); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

func boolInt(b bool) int {
	if b {
		return 1
	}
	return 0
}

// restrictFile makes a database and its WAL/SHM side files owner-only.
// SQLite creates them with the process umask, which is usually 022.
func restrictFile(path string) {
	for _, p := range []string{path, path + "-wal", path + "-shm"} {
		_ = os.Chmod(p, 0o600)
	}
}
