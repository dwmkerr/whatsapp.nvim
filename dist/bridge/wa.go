package main

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/mdp/qrterminal/v3"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"
)

// WA owns the whatsmeow client and translates its events into editor events.
type WA struct {
	cli           *whatsmeow.Client
	store         *Store
	out           *Writer
	dir           string
	log           waLog.Logger
	pairing       sync.Mutex
	names         sync.Map // jid string -> display name, avoids repeated contact lookups
	syncDone      bool
	fixture       bool     // replaying a synthetic account, see fixture.go
	groupInfos    sync.Map // fixture only: group jid -> groupMeta, see groupInfo
	joinedInfos   sync.Map // fixture only: the joined-groups list, see joinedGroups
	offline       offlineProgress
	available     bool // editor asked to stay "online", see SetPresence
	downloads     chan struct{}
	appStateMu    sync.Mutex
	appStateStage map[appstate.WAPatchName]int // how far recovery has gone, see resyncAppState
	repairOnce    sync.Once
}

func NewWA(ctx context.Context, dir string, out *Writer) (*WA, error) {
	// The store holds the device keys and full message history; keep it
	// private even if a plugin manager or shell created the directory first.
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		return nil, err
	}
	log := stderrLogger{module: "wa"}
	container, err := sqlstore.New(ctx, "sqlite3", "file:"+filepath.Join(dir, "session.db")+"?_foreign_keys=on", log.Sub("db"))
	if err != nil {
		return nil, fmt.Errorf("open session store: %w", err)
	}
	restrictFile(filepath.Join(dir, "session.db"))
	device, err := container.GetFirstDevice(ctx)
	if err != nil {
		if !errors.Is(err, sql.ErrNoRows) {
			return nil, fmt.Errorf("get device: %w", err)
		}
		device = container.NewDevice()
	}
	st, err := OpenStore(filepath.Join(dir, "messages.db"))
	if err != nil {
		return nil, fmt.Errorf("open message store: %w", err)
	}
	if err := st.CapUnreadAtOwnReply(); err != nil {
		log.Warnf("cap unread counts: %v", err)
	}
	w := &WA{cli: whatsmeow.NewClient(device, log.Sub("client")), store: st, out: out, dir: dir, log: log,
		downloads: make(chan struct{}, 2)}
	// Archive and unread marks set on the phone before pairing only arrive in
	// the app state snapshot, which whatsmeow otherwise keeps to its own store.
	w.cli.EmitAppStateEventsOnFullSync = true
	w.cli.AddEventHandler(w.handleEvent)
	return w, nil
}

func (w *WA) Paired() bool { return w.cli.Store.ID != nil }

func (w *WA) Status() map[string]interface{} {
	return map[string]interface{}{
		"paired":    w.Paired(),
		"connected": w.cli.IsConnected() || w.fixture,
		"logged_in": w.cli.IsLoggedIn(),
		"synced":    w.syncDone,
		"store":     w.dir,
	}
}

// Connect attaches an already-paired session. Unpaired sessions wait for
// pair.start so the editor controls when the QR code appears.
func (w *WA) Connect(ctx context.Context) error {
	if !w.Paired() {
		w.out.Emit("unpaired", nil)
		return nil
	}
	return w.cli.ConnectContext(ctx)
}

// Pair runs the QR flow in the background, emitting pair.qr with the code
// rendered as terminal half-blocks so the editor can show it in a buffer.
func (w *WA) Pair(ctx context.Context) error {
	if w.Paired() {
		return errors.New("already paired")
	}
	if !w.pairing.TryLock() {
		return errors.New("pairing already in progress")
	}
	qrChan, err := w.cli.GetQRChannel(ctx)
	if err != nil {
		w.pairing.Unlock()
		return fmt.Errorf("qr channel: %w", err)
	}
	if err := w.cli.ConnectContext(ctx); err != nil {
		w.pairing.Unlock()
		return fmt.Errorf("connect: %w", err)
	}
	go func() {
		defer w.pairing.Unlock()
		for item := range qrChan {
			switch item.Event {
			case "code":
				var buf bytes.Buffer
				// Quiet zone 1 instead of the default 4: phones scan it fine
				// and it saves three rows on small terminals.
				qrterminal.GenerateWithConfig(item.Code, qrterminal.Config{
					Level: qrterminal.L, Writer: &buf, HalfBlocks: true, QuietZone: 1,
					BlackChar: qrterminal.BLACK_BLACK, WhiteChar: qrterminal.WHITE_WHITE,
					BlackWhiteChar: qrterminal.BLACK_WHITE, WhiteBlackChar: qrterminal.WHITE_BLACK,
				})
				w.out.Emit("pair.qr", map[string]interface{}{
					"lines": strings.Split(strings.TrimRight(buf.String(), "\n"), "\n"),
					"code":  item.Code,
				})
			case "success":
				w.out.Emit("pair.ok", nil)
				return
			case "timeout":
				w.out.Emit("pair.timeout", nil)
				return
			default:
				if item.Error != nil {
					w.out.Emit("pair.error", map[string]string{"error": item.Error.Error()})
					return
				}
			}
		}
	}()
	return nil
}

func (w *WA) Disconnect() {
	w.cli.Disconnect()
	_ = w.store.Close()
}

// Logout unlinks this device on the phone and wipes the local session and
// cached messages. If the server request fails (offline, or the phone
// already removed us) the local wipe still happens so the next pair.start
// gets a fresh QR code.
func (w *WA) Logout(ctx context.Context) error {
	if !w.Paired() {
		return errors.New("not paired")
	}
	if w.fixture {
		_ = w.store.Reset()
		w.out.Emit("logged_out", map[string]string{"reason": "user"})
		return nil
	}
	remoteErr := w.cli.Logout(ctx)
	if remoteErr != nil {
		w.cli.Disconnect()
		if err := w.cli.Store.Delete(ctx); err != nil {
			return fmt.Errorf("logout: %v; delete session: %w", remoteErr, err)
		}
	}
	if err := w.store.Reset(); err != nil {
		return fmt.Errorf("clear messages: %w", err)
	}
	w.syncDone = false
	w.out.Emit("logged_out", map[string]string{"reason": "user"})
	if remoteErr != nil {
		return fmt.Errorf("session cleared locally, but the phone was not told: %w", remoteErr)
	}
	return nil
}

func (w *WA) handleEvent(evt interface{}) {
	switch v := evt.(type) {
	case *events.Connected:
		// Before the editor lists anything, so rows older bridges stored as
		// unsupported never show.
		w.repairOnce.Do(func() { w.RepairUnsupported(context.Background()) })
		w.out.Emit("connected", nil)
		// The editor may have asked to be online before the socket was up.
		if w.available {
			_ = w.SetPresence(context.Background(), true)
		}
		// The phone only answers a recovery request while WhatsApp is open
		// on it, so every reconnect asks again until one arrives.
		for _, name := range w.appStateWaiting() {
			w.requestAppStateRecovery(name)
		}
		// Cleared here rather than after the fetch, so a reconnect while
		// it runs does not start a second one.
		if w.store.ArchiveUnknown && !w.fixture {
			w.store.ArchiveUnknown = false
			go w.learnArchive()
		}
	case *events.AppStateSyncError:
		w.resyncAppState(v)
	case *events.Disconnected:
		w.out.Emit("disconnected", nil)
	case *events.StreamReplaced:
		// Another client connected with this session, so the server closed
		// ours. whatsmeow expects this disconnect and neither reports it nor
		// reconnects, so without this the editor keeps showing "connected".
		w.out.Emit("disconnected", map[string]string{"reason": "replaced"})
	case *events.LoggedOut:
		w.out.Emit("logged_out", map[string]string{"reason": v.Reason.String()})
	case *events.ChatPresence:
		ctx := context.Background()
		chat := w.canonical(ctx, v.Chat, v.RecipientAlt)
		sender := w.canonical(ctx, v.Sender, v.SenderAlt)
		w.log.Infof("chat presence %s in %s: %s %s", sender, chat, v.State, v.Media)
		w.out.Emit("typing", map[string]interface{}{
			"chat":        chat.String(),
			"sender":      sender.String(),
			"sender_name": w.senderName(ctx, sender, "", false),
			"state":       string(v.State),
			"media":       string(v.Media),
		})
	case *events.OfflineSyncPreview:
		w.offline.start(v.Messages)
		if v.Messages > 0 {
			w.out.Emit("sync.progress", map[string]int{"percent": 0})
		}
	case *events.Message:
		if p, ok := w.offline.step(); ok {
			w.out.Emit("sync.progress", map[string]int{"percent": p})
		}
		w.handleMessage(v, true)
	case *events.HistorySync:
		w.handleHistorySync(v)
	case *events.Receipt:
		w.handleReceipt(v)
	case *events.OfflineSyncCompleted:
		w.offline.start(0)
		w.syncDone = true
		w.out.Emit("sync.done", map[string]int{"count": v.Count})
		w.RefreshNames(context.Background())
	case *events.AppStateSyncComplete:
		if v.Recovery {
			w.log.Infof("app state %s recovered from the phone at v%d", v.Name, v.Version)
		}
		if w.appStateRepaired(v.Name) {
			w.out.Emit("appstate.synced", map[string]string{"name": string(v.Name)})
		}
		// Contact names arrive here, usually after history has already been
		// stored under bare phone numbers.
		w.RefreshNames(context.Background())
	case *events.MarkChatAsRead:
		// Toggled from the phone or another linked device. A full sync is a
		// snapshot of the latest mark per chat, sent after pairing and when
		// app state is recovered. Its "read" can be days old, with messages
		// since that the history sync counted, so only its "unread" applies.
		read := v.Action.GetRead()
		if v.FromFullSync && read {
			return
		}
		jid := v.JID.ToNonAD().String()
		if read {
			_ = w.store.ClearUnread(jid)
		} else {
			_ = w.store.MarkUnread(jid)
		}
		w.out.Emit("chats.changed", nil)
	case *events.Archive:
		// Unlike read marks, a full sync is the useful case here: it is a
		// snapshot of which chats are archived now, and history sync only
		// covers the chats it sends.
		chat := w.canonical(context.Background(), v.JID, types.EmptyJID).String()
		_ = w.store.SetArchived(chat, v.Action.GetArchived())
		w.out.Emit("chats.changed", nil)
	case *events.GroupInfo:
		w.handleGroupInfo(context.Background(), v)
	case *events.JoinedGroup:
		w.handleJoinedGroup(context.Background(), v)
	case *events.Contact:
		jid := v.JID.ToNonAD().String()
		name := v.Action.GetFullName()
		if name == "" {
			name = v.Action.GetFirstName()
		}
		if name != "" {
			w.names.Store(jid, name)
			_ = w.store.RenameChat(jid, name)
			w.out.Emit("chats.changed", nil)
		}
	case *events.PushName:
		jid := v.JID.ToNonAD().String()
		if _, known := w.names.Load(jid); !known && v.NewPushName != "" {
			w.names.Store(jid, v.NewPushName)
			if numberName(w.store.ChatName(jid), v.JID.User) {
				_ = w.store.RenameChat(jid, v.NewPushName)
				w.out.Emit("chats.changed", nil)
			}
		}
	}
}

// handleGroupInfo applies a change someone made to a group while we are
// connected. Without it a rename only showed after reconnecting, and only
// for a group that had no name yet, since RefreshNames skips named chats.
func (w *WA) handleGroupInfo(ctx context.Context, v *events.GroupInfo) {
	jid := v.JID.ToNonAD().String()
	changed := false
	if v.Name != nil {
		if v.Name.Name != "" {
			w.names.Store(jid, v.Name.Name)
			changed = w.store.RenameChat(jid, v.Name.Name) == nil
		} else {
			// A removed subject leaves the group named after its members,
			// which the refetch below fills in.
			w.names.Delete(jid)
			changed = w.store.ClearChatName(jid) == nil
		}
	}
	// Membership only shows in the name of a group without a subject, so
	// only those cost a request. A removed subject needs one too.
	subjectless := w.store.ChatName(jid) == "" || w.store.ChatName(jid) == groupPlaceholder(v.JID.User)
	if subjectless && (v.Name != nil || len(v.Join) > 0 || len(v.Leave) > 0) {
		if g, err := w.groupInfo(ctx, v.JID); err != nil {
			w.log.Warnf("group %s changed but its info failed: %v", jid, err)
		} else if g.Name != "" {
			// We had no subject stored for it, but it has one.
			w.names.Store(jid, g.Name)
			changed = w.store.RenameChat(jid, g.Name) == nil
		} else if fresh, _ := w.store.SetMembersName(jid, w.membersName(ctx, g.Members)); fresh {
			changed = true
		}
	}
	if changed {
		w.out.Emit("chats.changed", nil)
	}
}

// handleJoinedGroup names a group we were just added to, so its first
// message never waits on a group info request that can fail.
func (w *WA) handleJoinedGroup(ctx context.Context, v *events.JoinedGroup) {
	jid := v.JID.ToNonAD().String()
	if v.Name != "" {
		w.names.Store(jid, v.Name)
		_ = w.store.RenameChat(jid, v.Name)
	} else {
		_, _ = w.store.SetMembersName(jid, w.membersName(ctx, v.Participants))
	}
	w.out.Emit("chats.changed", nil)
}

// numberName reports whether name is only user's phone number, in full or
// with the middle digits hidden behind maskDigit. The phone sends both for
// some saved contacts in history, and they must never hide the contact's name.
func numberName(name, user string) bool {
	if name == user || name == "+"+user {
		return true
	}
	digits := []rune(strings.TrimPrefix(name, "+"))
	if len(digits) != len(user) || !strings.ContainsRune(name, maskDigit) {
		return false
	}
	for i, r := range digits {
		if r != maskDigit && r != rune(user[i]) {
			return false
		}
	}
	return true
}

// maskDigit stands in for each hidden digit of a masked phone number.
const maskDigit = '\u2219'

// RefreshNames replaces bare phone numbers with contact or group names now
// that the contact store has caught up. Returns how many chats changed.
func (w *WA) RefreshNames(ctx context.Context) int {
	chats, err := w.store.UnnamedChats()
	if err != nil {
		return 0
	}
	changed := 0
	// Fetched at most once per pass, and only when a group's own lookup
	// fails: some groups never answer it but still appear in this list.
	var joined map[string]groupMeta
	for _, c := range chats {
		jid, err := types.ParseJID(c.JID)
		if err != nil {
			continue
		}
		var name string
		if c.IsGroup {
			g, err := w.groupInfo(ctx, jid)
			if err != nil {
				if joined == nil {
					var jerr error
					if joined, jerr = w.joinedGroups(ctx); jerr != nil {
						w.log.Warnf("joined groups: %v", jerr)
					}
				}
				g = joined[c.JID]
				if g.Name == "" && len(g.Members) == 0 {
					w.log.Warnf("group %s has no name yet: %v", c.JID, err)
				}
			}
			name = g.Name
			// A group without a subject is named after its members, kept
			// apart from the name so a subject set later still replaces it.
			if name == "" {
				if fresh, _ := w.store.SetMembersName(c.JID, w.membersName(ctx, g.Members)); fresh {
					changed++
				}
			}
		} else {
			name = w.contactName(ctx, jid)
		}
		if name != "" && !numberName(name, jid.User) {
			w.names.Store(c.JID, name)
			if w.store.RenameChat(c.JID, name) == nil {
				changed++
			}
		}
	}
	if changed > 0 {
		w.out.Emit("chats.changed", nil)
	}
	return changed
}

func (w *WA) contactName(ctx context.Context, jid types.JID) string {
	c, err := w.cli.Store.Contacts.GetContact(ctx, jid)
	if err != nil {
		return ""
	}
	switch {
	case c.FullName != "":
		return c.FullName
	case c.PushName != "":
		return c.PushName
	case c.BusinessName != "":
		return c.BusinessName
	}
	return ""
}

// handleMessage stores a message and, for live traffic, emits it. History
// replay goes through the same path with live=false so names and dedup
// behave identically.
func (w *WA) handleMessage(evt *events.Message, live bool) {
	// Status posts and other broadcasts are not conversations.
	if evt.Info.Chat.Server == types.BroadcastServer {
		return
	}
	ctx := context.Background()
	if rm := evt.Message.GetReactionMessage(); rm != nil {
		ts := rm.GetSenderTimestampMS()
		if ts <= 0 {
			ts = evt.Info.Timestamp.UnixMilli()
		}
		sender := w.canonical(ctx, evt.Info.Sender, evt.Info.SenderAlt)
		if evt.Info.IsFromMe {
			sender = w.cli.Store.ID.ToNonAD()
		}
		w.applyReaction(w.canonical(ctx, evt.Info.Chat, evt.Info.RecipientAlt), rm.GetKey().GetID(), sender, rm.GetText(), ts, live)
		return
	}
	if target, content, ok := w.edit(ctx, evt); ok {
		w.applyEdit(w.canonical(ctx, evt.Info.Chat, evt.Info.RecipientAlt), target, content, live)
		return
	}
	e := extract(evt.Message)
	if e.Skip {
		return
	}
	w.describe(ctx, &e)
	chat := w.canonical(ctx, evt.Info.Chat, evt.Info.RecipientAlt)
	sender := w.canonical(ctx, evt.Info.Sender, evt.Info.SenderAlt)
	if evt.Info.IsFromMe {
		sender = w.cli.Store.ID.ToNonAD()
	}
	raw, _ := proto.Marshal(evt.Message)
	m := Message{
		ID:         evt.Info.ID,
		ChatJID:    chat.String(),
		Sender:     sender.String(),
		SenderName: w.senderName(ctx, sender, evt.Info.PushName, evt.Info.IsFromMe),
		Text:       e.Text,
		TS:         evt.Info.Timestamp.Unix(),
		FromMe:     evt.Info.IsFromMe,
		MediaType:  e.MediaType,
		Filename:   e.Filename,
		QuotedID:   e.QuotedID,
		Seconds:    e.Seconds,
		Waveform:   e.Waveform,
		raw:        raw,
	}
	name := w.chatName(ctx, chat, evt.Info.PushName, evt.Info.IsGroup)
	if err := w.store.UpsertChat(chat.String(), name, evt.Info.IsGroup, m.TS); err != nil {
		w.log.Warnf("upsert chat: %v", err)
	}
	fresh, err := w.store.InsertMessage(m)
	if err != nil {
		w.log.Warnf("insert message: %v", err)
		return
	}
	if !fresh || !live {
		return
	}
	if m.FromMe {
		// Sending in a chat reads it on the phone, wherever it was sent from.
		_ = w.store.ClearUnread(chat.String())
	} else {
		_ = w.store.IncrementUnread(chat.String())
	}
	w.decorate(&m)
	w.quote(ctx, &m)
	w.mentions(ctx, &m)
	if name == "" {
		name = groupPlaceholder(chat.User)
		if c, err := w.store.GetChat(chat.String()); err == nil {
			name = c.Name
		}
	}
	w.out.Emit("message", map[string]interface{}{"chat_name": name, "message": m})
}

// handleReceipt follows reads made on the phone or another linked device.
// Those devices tell the others through our own read receipts, type read
// or, with read receipts turned off, read-self; the app state mark-read
// patch only covers the explicit "Mark as read" toggle.
func (w *WA) handleReceipt(evt *events.Receipt) {
	if !evt.IsFromMe || (evt.Type != types.ReceiptTypeRead && evt.Type != types.ReceiptTypeReadSelf) {
		return
	}
	chat := w.canonical(context.Background(), evt.Chat, evt.RecipientAlt).String()
	var newest int64
	for _, id := range evt.MessageIDs {
		if m, err := w.store.GetMessage(chat, id); err == nil && m.TS > newest {
			newest = m.TS
		}
	}
	// A receipt for messages this store never saw still means the phone
	// is caught up past everything stored before it.
	if newest == 0 {
		newest = evt.Timestamp.Unix()
	}
	if err := w.store.ReadUpTo(chat, newest); err != nil {
		w.log.Warnf("read receipt for %s: %v", chat, err)
		return
	}
	w.out.Emit("chats.changed", nil)
}

func (w *WA) handleHistorySync(evt *events.HistorySync) {
	count, unread := 0, 0
	for _, conv := range evt.Data.GetConversations() {
		jid, err := types.ParseJID(conv.GetID())
		if err != nil {
			continue
		}
		for _, n := range []string{conv.GetDisplayName(), conv.GetName()} {
			if n != "" && !numberName(n, jid.User) {
				w.names.Store(jid.String(), n)
				break
			}
		}
		for _, hm := range conv.GetMessages() {
			parsed, err := w.cli.ParseWebMessage(jid, hm.GetMessage())
			if err != nil {
				continue
			}
			w.handleMessage(parsed, false)
			count++
			// The phone sends the reactions on a message along with it.
			chat := w.canonical(context.Background(), jid, types.EmptyJID)
			for _, r := range hm.GetMessage().GetReactions() {
				if who, ok := w.reactor(jid, r.GetKey()); ok {
					w.applyReaction(chat, parsed.Info.ID, who, r.GetText(), r.GetSenderTimestampMS(), false)
				}
			}
		}
		if conv.GetArchived() {
			_ = w.store.SetArchived(w.canonical(context.Background(), jid, types.EmptyJID).String(), true)
		}
		// The phone's unread state only arrives with the sync; without it
		// every chat looks read until a new message lands.
		if n := int(conv.GetUnreadCount()); n > 0 || conv.GetMarkedAsUnread() {
			if n == 0 {
				n = 1
			}
			_ = w.store.SetUnread(w.canonical(context.Background(), jid, types.EmptyJID).String(), n)
			unread++
		}
	}
	w.log.Infof("history sync %s: %d conversations, %d messages, %d unread", evt.Data.GetSyncType(), len(evt.Data.GetConversations()), count, unread)
	progress := map[string]int{"messages": count}
	if p := evt.Data.GetProgress(); p > 0 {
		progress["percent"] = int(min(p, 100))
	}
	w.out.Emit("sync.progress", progress)
	w.out.Emit("chats.changed", nil)
}

// canonical prefers the phone-number form of a JID so one contact never
// splits into a @lid chat and a @s.whatsapp.net chat.
func (w *WA) canonical(ctx context.Context, jid, alt types.JID) types.JID {
	jid = jid.ToNonAD()
	if jid.Server != types.HiddenUserServer {
		return jid
	}
	if !alt.IsEmpty() && alt.Server == types.DefaultUserServer {
		return alt.ToNonAD()
	}
	if pn, err := w.cli.Store.LIDs.GetPNForLID(ctx, jid); err == nil && !pn.IsEmpty() {
		return pn.ToNonAD()
	}
	return jid
}

// chatName returns "" for a group whose name is not known yet, rather than
// a placeholder: a stored placeholder looked like a real name, so nothing
// ever asked again. The editor shows groupPlaceholder in the meantime.
func (w *WA) chatName(ctx context.Context, jid types.JID, pushName string, isGroup bool) string {
	if n := w.store.ChatName(jid.String()); n != "" && n != groupPlaceholder(jid.User) {
		return n
	}
	if n, ok := w.names.Load(jid.String()); ok {
		return n.(string)
	}
	if isGroup {
		// Asked again on connect by RefreshNames; asking on every message
		// would cost a request per message in a group without a subject.
		if w.store.MembersName(jid.String()) != "" {
			return ""
		}
		g, err := w.groupInfo(ctx, jid)
		if err != nil {
			return ""
		}
		if g.Name != "" {
			w.names.Store(jid.String(), g.Name)
			return g.Name
		}
		_, _ = w.store.SetMembersName(jid.String(), w.membersName(ctx, g.Members))
		return ""
	}
	return w.senderName(ctx, jid, pushName, false)
}

func (w *WA) senderName(ctx context.Context, jid types.JID, pushName string, fromMe bool) string {
	if fromMe {
		return "me"
	}
	if n, ok := w.names.Load(jid.String()); ok {
		return n.(string)
	}
	if n := w.contactName(ctx, jid); n != "" {
		w.names.Store(jid.String(), n)
		return n
	}
	if pushName != "" {
		return pushName
	}
	return jid.User
}

// SendText sends text, as a reply when replyTo is set. Each JID in mentions
// must appear in text as "@<user>": that is what the phone replaces with the
// name, and what makes WhatsApp notify the person mentioned.
func (w *WA) SendText(ctx context.Context, chatJID, text, replyTo string, mentions []string) (Message, error) {
	chat, err := types.ParseJID(chatJID)
	if err != nil {
		return Message{}, fmt.Errorf("bad jid: %w", err)
	}
	if !w.cli.IsConnected() && !w.fixture {
		return Message{}, errors.New("not connected")
	}
	msg := &waE2E.Message{}
	if replyTo == "" && len(mentions) == 0 {
		msg.Conversation = proto.String(text)
	} else {
		ctxInfo := &waE2E.ContextInfo{MentionedJID: mentions}
		if replyTo != "" {
			ctxInfo.StanzaID = proto.String(replyTo)
			if q, err := w.store.GetMessage(chatJID, replyTo); err == nil {
				ctxInfo.Participant = proto.String(q.Sender)
				if q.raw != nil {
					var qm waE2E.Message
					if proto.Unmarshal(q.raw, &qm) == nil {
						ctxInfo.QuotedMessage = &qm
					}
				}
			}
		}
		msg.ExtendedTextMessage = &waE2E.ExtendedTextMessage{Text: proto.String(text), ContextInfo: ctxInfo}
	}
	var resp whatsmeow.SendResponse
	if w.fixture {
		resp = whatsmeow.SendResponse{ID: w.cli.GenerateMessageID(), Timestamp: time.Now()}
	} else if resp, err = w.cli.SendMessage(ctx, chat, msg); err != nil {
		return Message{}, err
	}
	// whatsmeow does not echo our own sends as events, so persist here.
	raw, _ := proto.Marshal(msg)
	m := Message{
		ID: resp.ID, ChatJID: chatJID, Sender: w.cli.Store.ID.ToNonAD().String(), SenderName: "me",
		Text: text, TS: resp.Timestamp.Unix(), FromMe: true, QuotedID: replyTo, raw: raw,
	}
	_ = w.store.UpsertChat(chatJID, "", chat.Server == types.GroupServer, m.TS)
	_, _ = w.store.InsertMessage(m)
	w.quote(ctx, &m)
	w.mentions(ctx, &m)
	return m, nil
}

// quote fills in what a reply quotes, so the editor can always show it: the
// stored original when there is one, otherwise the copy the reply carries,
// since the original can be older than the stored history.
func (w *WA) quote(ctx context.Context, m *Message) {
	if m.QuotedID == "" {
		return
	}
	if q, err := w.store.GetMessage(m.ChatJID, m.QuotedID); err == nil {
		m.QuotedText, m.QuotedMedia, m.QuotedFilename = q.Text, q.MediaType, q.Filename
		m.QuotedText = w.mentionNames(ctx, m.QuotedText, mentioned(q.raw))
		m.QuotedSender = q.SenderName
		if q.FromMe {
			m.QuotedSender = "me"
		}
		return
	}
	var pm waE2E.Message
	if m.raw == nil || proto.Unmarshal(m.raw, &pm) != nil {
		return
	}
	ci := contextInfo(&pm)
	if ci.GetQuotedMessage() == nil {
		return
	}
	e := extract(ci.GetQuotedMessage())
	m.QuotedText, m.QuotedMedia, m.QuotedFilename = e.Text, e.MediaType, e.Filename
	m.QuotedText = w.mentionNames(ctx, m.QuotedText, contextInfo(ci.GetQuotedMessage()).GetMentionedJID())
	if p, err := types.ParseJID(ci.GetParticipant()); err == nil && !p.IsEmpty() {
		from := w.canonical(ctx, p, types.EmptyJID)
		if w.cli.Store.ID != nil && from.User == w.cli.Store.ID.User {
			m.QuotedSender = "me"
		} else {
			m.QuotedSender = w.senderName(ctx, from, "", false)
		}
	}
}

// mentions shows "@Name" where WhatsApp put "@<number>" for each person the
// message mentions. Group mentions carry the LID, which means nothing to a
// reader. Done when the message goes to the editor, not when it is stored, so
// names that arrive later still apply.
func (w *WA) mentions(ctx context.Context, m *Message) {
	m.Text = w.mentionNames(ctx, m.Text, mentioned(m.raw))
}

// mentioned returns the JIDs a stored message mentions.
func mentioned(raw []byte) []string {
	var pm waE2E.Message
	if raw == nil || proto.Unmarshal(raw, &pm) != nil {
		return nil
	}
	return contextInfo(&pm).GetMentionedJID()
}

func (w *WA) mentionNames(ctx context.Context, text string, jids []string) string {
	for _, s := range jids {
		j, err := types.ParseJID(s)
		if err != nil || j.User == "" {
			continue
		}
		// Names are chosen by their owners; a line break in one would put a
		// line in the message that the sender never wrote.
		name := strings.Join(strings.Fields(w.mentionName(ctx, j)), " ")
		if name == "" {
			continue
		}
		// \b so the user part of one JID never matches inside a longer one.
		re := regexp.MustCompile("@" + regexp.QuoteMeta(j.User) + `\b`)
		text = re.ReplaceAllLiteralString(text, "@"+name)
	}
	return text
}

// mentionName is the contact name, then the phone number when the LID maps
// to one, or "" to leave the mention as it is.
func (w *WA) mentionName(ctx context.Context, j types.JID) string {
	j = j.ToNonAD()
	if st := w.cli.Store; (st.ID != nil && j.User == st.ID.User) || (!st.LID.IsEmpty() && j.User == st.LID.User) {
		return "me"
	}
	pn := w.canonical(ctx, j, types.EmptyJID)
	for _, c := range []types.JID{pn, j} {
		if n, ok := w.names.Load(c.String()); ok {
			return n.(string)
		}
		if n := w.contactName(ctx, c); n != "" {
			return n
		}
	}
	if pn.Server == types.DefaultUserServer {
		return "+" + pn.User
	}
	return ""
}

// React puts emoji on a message, or takes our reaction back with "", and
// returns the message's reactions afterwards. The server does not echo our
// own reaction to this device, so it is stored here once sent.
func (w *WA) React(ctx context.Context, chatJID, msgID, emoji string) ([]Reaction, error) {
	chat, err := types.ParseJID(chatJID)
	if err != nil {
		return nil, err
	}
	target, err := w.store.GetMessage(chatJID, msgID)
	if err != nil {
		return nil, fmt.Errorf("unknown message %s", msgID)
	}
	if w.cli.Store.ID == nil {
		return nil, errors.New("not paired")
	}
	ts := time.Now().UnixMilli()
	if !w.fixture {
		sender, _ := types.ParseJID(target.Sender)
		msg := w.cli.BuildReaction(chat, sender, types.MessageID(msgID), emoji)
		ts = msg.ReactionMessage.GetSenderTimestampMS()
		if _, err := w.cli.SendMessage(ctx, chat, msg); err != nil {
			return nil, err
		}
	}
	if _, err := w.store.SetReaction(chatJID, msgID, w.cli.Store.ID.ToNonAD().String(), emoji, ts); err != nil {
		return nil, err
	}
	return w.reactions(chatJID, msgID), nil
}

// MarkRead clears the local counter and sends read receipts for recent
// incoming messages so the phone stops showing them as unread too.
func (w *WA) MarkRead(ctx context.Context, chatJID string) error {
	if err := w.store.ClearUnread(chatJID); err != nil {
		return err
	}
	chat, err := types.ParseJID(chatJID)
	if err != nil || !w.cli.IsConnected() {
		return nil
	}
	recent, err := w.store.RecentIncoming(chatJID, 20)
	if err != nil || len(recent) == 0 {
		return nil
	}
	bySender := map[string][]types.MessageID{}
	for _, m := range recent {
		bySender[m.Sender] = append(bySender[m.Sender], types.MessageID(m.ID))
	}
	w.withPresence(ctx, func() {
		for s, ids := range bySender {
			sender := types.EmptyJID
			if chat.Server == types.GroupServer {
				sender, _ = types.ParseJID(s)
			}
			if err := w.cli.MarkRead(ctx, ids, time.Now(), chat, sender); err != nil {
				w.log.Warnf("mark read: %v", err)
			}
		}
		// Receipts do not clear a chat the phone flagged as unread; the app
		// state patch does.
		w.sendReadState(ctx, chatJID, true)
	})
	return nil
}

// SetPresence marks this device online or offline. Typing notifications
// only arrive while online, so the editor turns this on while a chat is
// open and focused, which also shows contacts the user as online.
func (w *WA) SetPresence(ctx context.Context, available bool) error {
	w.available = available
	if !w.cli.IsConnected() {
		return nil
	}
	state := types.PresenceUnavailable
	if available {
		state = types.PresenceAvailable
	}
	w.log.Infof("presence %s", state)
	return w.cli.SendPresence(ctx, state)
}

// withPresence runs fn between an "available" and an "unavailable" presence.
// WhatsApp only forwards read receipts and app state patches from a linked
// device to the phone while that device is marked available, so without
// the blip the phone keeps showing chats unread.
func (w *WA) withPresence(ctx context.Context, fn func()) {
	if w.fixture {
		fn()
		return
	}
	if err := w.cli.SendPresence(ctx, types.PresenceAvailable); err != nil {
		w.log.Warnf("presence available: %v", err)
	}
	fn()
	if w.available {
		return
	}
	if err := w.cli.SendPresence(ctx, types.PresenceUnavailable); err != nil {
		w.log.Warnf("presence unavailable: %v", err)
	}
}

// MarkUnread flags a chat unread locally and on the phone, the same as
// "Mark as unread" in the app.
func (w *WA) MarkUnread(ctx context.Context, chatJID string) error {
	if err := w.store.SetUnread(chatJID, 1); err != nil {
		return err
	}
	w.withPresence(ctx, func() { w.sendReadState(ctx, chatJID, false) })
	return nil
}

func (w *WA) sendReadState(ctx context.Context, chatJID string, read bool) {
	chat, err := types.ParseJID(chatJID)
	if err != nil || !w.cli.IsConnected() {
		return
	}
	last, err := w.store.ListMessages(chatJID, 1, 0)
	if err != nil || len(last) == 0 {
		return
	}
	m := last[0]
	key := &waCommon.MessageKey{
		RemoteJID: proto.String(chatJID),
		FromMe:    proto.Bool(m.FromMe),
		ID:        proto.String(m.ID),
	}
	patch := appstate.BuildMarkChatAsRead(chat, read, time.Unix(m.TS, 0), key)
	if err := w.cli.SendAppState(ctx, patch); err != nil {
		w.log.Warnf("mark chat read=%v: %v", read, err)
	}
}

// Download fetches media into <store>/media/<chat>/<id>-<filename> and
// returns the path. Cached files are returned without a network call.
func (w *WA) Download(ctx context.Context, chatJID, msgID string) (string, error) {
	select {
	case w.downloads <- struct{}{}:
		defer func() { <-w.downloads }()
	default:
		return "", errors.New("two downloads already in progress; try again when one finishes")
	}
	m, err := w.store.GetMessage(chatJID, msgID)
	if err != nil {
		return "", fmt.Errorf("unknown message %s", msgID)
	}
	if m.MediaType == "" || m.raw == nil {
		return "", errors.New("not a media message")
	}
	if w.fixture {
		return "", errors.New("fixture media has nothing to download")
	}
	var pm waE2E.Message
	if err := proto.Unmarshal(m.raw, &pm); err != nil {
		return "", err
	}
	media, err := downloadable(&pm)
	if err != nil {
		return "", err
	}
	if media.GetFileLength() > maxMediaBytes {
		return "", errMediaTooLarge
	}
	// Recompute the filename so messages cached before MIME validation was
	// introduced cannot retain a misleading extension.
	path, err := mediaPath(filepath.Join(w.dir, "media"), chatJID, msgID, extract(&pm).Filename)
	if err != nil {
		return "", err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return "", err
	}
	if info, err := os.Lstat(path); err == nil {
		if !info.Mode().IsRegular() {
			return "", errors.New("cached media is not a regular file")
		}
		if info.Size() > maxMediaBytes {
			return "", errMediaTooLarge
		}
		return path, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", err
	}
	if err := saveMedia(ctx, path, media, w.cli.DownloadToFile); err != nil {
		return "", err
	}
	return path, nil
}

func (w *WA) SearchContacts(ctx context.Context, q string) ([]map[string]string, error) {
	all, err := w.cli.Store.Contacts.GetAllContacts(ctx)
	if err != nil {
		return nil, err
	}
	q = strings.ToLower(q)
	out := []map[string]string{}
	for jid, c := range all {
		name := c.FullName
		if name == "" {
			name = c.PushName
		}
		if q != "" && !strings.Contains(strings.ToLower(name), q) && !strings.Contains(jid.User, q) {
			continue
		}
		out = append(out, map[string]string{"jid": jid.ToNonAD().String(), "name": name, "phone": jid.User})
	}
	return out, nil
}

// stderrLogger keeps whatsmeow chatter off stdout, which carries the protocol.
type stderrLogger struct{ module string }

func (l stderrLogger) logf(level, msg string, args ...interface{}) {
	fmt.Fprintf(os.Stderr, "%s [%s] %s\n", level, l.module, fmt.Sprintf(msg, args...))
}
func (l stderrLogger) Warnf(msg string, args ...interface{})  { l.logf("WARN", msg, args...) }
func (l stderrLogger) Errorf(msg string, args ...interface{}) { l.logf("ERROR", msg, args...) }
func (l stderrLogger) Infof(msg string, args ...interface{})  { l.logf("INFO", msg, args...) }
func (l stderrLogger) Debugf(msg string, args ...interface{}) {}
func (l stderrLogger) Sub(module string) waLog.Logger {
	return stderrLogger{module: l.module + "/" + module}
}

var (
	unsafePathChars = regexp.MustCompile(`[^A-Za-z0-9._-]+|\.{2,}`)
	// Recognised document/media extensions, not a guarantee of safe content.
	// Unknown types are stored as .bin. Every open requires confirmation.
	openableExt = map[string]bool{
		"jpg": true, "jpeg": true, "png": true, "gif": true, "webp": true, "heic": true,
		"mp4": true, "mov": true, "webm": true, "mkv": true, "3gp": true,
		"mp3": true, "ogg": true, "opus": true, "m4a": true, "aac": true, "wav": true,
		"pdf": true, "txt": true, "md": true, "csv": true, "json": true,
		"doc": true, "docx": true, "xls": true, "xlsx": true, "ppt": true, "pptx": true,
		"odt": true, "ods": true, "odp": true, "zip": true, "vcf": true, "ics": true,
	}
)

// mediaPath builds <root>/<chat>/<id>-<name> from remote-controlled parts.
// The chat JID, message ID and filename all come from the sender, so each is
// reduced to a safe character set and the result must stay under root.
// ListMessages fills in the media details the editor renders but the
// store does not index: duration, waveform, and whether the file is already
// in the cache. Decoded from the stored protobuf so old rows need no migration.
func (w *WA) ListMessages(jid string, limit int, before int64) ([]Message, error) {
	msgs, err := w.store.ListMessages(jid, limit, before)
	if err != nil {
		return nil, err
	}
	kept := msgs[:0]
	for i := range msgs {
		if nowSkipped(&msgs[i]) {
			continue
		}
		w.decorate(&msgs[i])
		w.quote(context.Background(), &msgs[i])
		w.mentions(context.Background(), &msgs[i])
		kept = append(kept, msgs[i])
	}
	w.attachReactions(jid, kept)
	return kept, nil
}

// edit reports whether evt changes an earlier message, and returns that
// message's id and its new content. The content is nil when the edit can't
// be read; it is still an edit, so it is dropped rather than shown as a
// message of its own.
func (w *WA) edit(ctx context.Context, evt *events.Message) (string, *waE2E.Message, bool) {
	m := evt.Message
	if pm := m.GetProtocolMessage(); pm.GetType() == waE2E.ProtocolMessage_MESSAGE_EDIT {
		return pm.GetKey().GetID(), pm.GetEditedMessage(), true
	}
	if se := m.GetSecretEncryptedMessage(); se.GetSecretEncType() == waE2E.SecretEncryptedMessage_MESSAGE_EDIT {
		target := se.GetTargetMessageKey().GetID()
		content, err := w.decryptEdit(ctx, evt)
		if err != nil {
			w.log.Warnf("edit of %s in %s: %v", target, evt.Info.Chat, err)
			return target, nil, true
		}
		if pm := content.GetProtocolMessage(); pm.GetType() == waE2E.ProtocolMessage_MESSAGE_EDIT {
			content = pm.GetEditedMessage()
		}
		return target, content, true
	}
	// History sync hands over an edit already unwrapped, under the id of
	// the message it changes.
	if evt.IsEdit {
		return evt.Info.ID, m, true
	}
	return "", nil, false
}

// decryptEdit opens an edit encrypted with the original message's secret,
// the form group edits arrive in. A fixture stores the new content in the
// clear, since it has no keys.
func (w *WA) decryptEdit(ctx context.Context, evt *events.Message) (*waE2E.Message, error) {
	if w.fixture {
		var m waE2E.Message
		err := proto.Unmarshal(evt.Message.GetSecretEncryptedMessage().GetEncPayload(), &m)
		return &m, err
	}
	m, err := w.cli.DecryptSecretEncryptedMessage(ctx, evt)
	if err == nil || evt.Info.Sender.Server != types.DefaultUserServer {
		return m, err
	}
	// Rows stored by older bridges keep the sender's phone number, but in
	// groups that address members by LID the key was made with the LID.
	lid, lerr := w.cli.Store.LIDs.GetLIDForPN(ctx, evt.Info.Sender)
	if lerr != nil || lid.IsEmpty() {
		return m, err
	}
	retry := *evt
	retry.Info.Sender = lid
	return w.cli.DecryptSecretEncryptedMessage(ctx, &retry)
}

// applyEdit puts an edit's new text on the message it changes. An edit to a
// message the store never saw has nothing to change.
func (w *WA) applyEdit(chat types.JID, target string, content *waE2E.Message, live bool) {
	if content == nil {
		return
	}
	e := extract(content)
	if e.Skip {
		return
	}
	found, err := w.store.EditMessage(chat.String(), target, e.Text)
	if err != nil {
		w.log.Warnf("edit message: %v", err)
		return
	}
	if !found || !live {
		return
	}
	w.out.Emit("message.edited", map[string]string{"chat_jid": chat.String(), "id": target, "text": e.Text})
	w.out.Emit("chats.changed", nil)
}

// reactor is who sent a reaction, from the reaction's own key: ourselves,
// the member named in a group, or the other side of a direct chat.
func (w *WA) reactor(chat types.JID, key *waCommon.MessageKey) (types.JID, bool) {
	if key.GetFromMe() {
		return w.cli.Store.ID.ToNonAD(), true
	}
	from := chat
	if p := key.GetParticipant(); p != "" {
		j, err := types.ParseJID(p)
		if err != nil {
			return types.EmptyJID, false
		}
		from = j
	}
	return w.canonical(context.Background(), from, types.EmptyJID), true
}

// applyReaction stores a reaction and, live, tells the editor the message's
// reactions now.
func (w *WA) applyReaction(chat types.JID, target string, sender types.JID, emoji string, tsMS int64, live bool) {
	if target == "" {
		return
	}
	changed, err := w.store.SetReaction(chat.String(), target, sender.String(), emoji, tsMS)
	if err != nil {
		w.log.Warnf("reaction to %s: %v", target, err)
		return
	}
	if !changed || !live {
		return
	}
	w.out.Emit("message.reacted", map[string]interface{}{
		"chat_jid": chat.String(), "id": target, "reactions": w.reactions(chat.String(), target),
	})
}

// attachReactions fills in each message's reactions, in one query.
func (w *WA) attachReactions(chat string, msgs []Message) {
	ids := make([]string, len(msgs))
	for i := range msgs {
		ids[i] = msgs[i].ID
	}
	rows, err := w.store.Reactions(chat, ids)
	if err != nil {
		w.log.Warnf("reactions in %s: %v", chat, err)
		return
	}
	by := map[string][]ReactionRow{}
	for _, r := range rows {
		by[r.MsgID] = append(by[r.MsgID], r)
	}
	for i := range msgs {
		msgs[i].Reactions = w.group(by[msgs[i].ID])
	}
}

func (w *WA) reactions(chat, id string) []Reaction {
	rows, err := w.store.Reactions(chat, []string{id})
	if err != nil {
		w.log.Warnf("reactions to %s: %v", id, err)
	}
	if out := w.group(rows); out != nil {
		return out
	}
	return []Reaction{}
}

// group turns reactions into one entry per emoji, most used first, ties
// by who reacted first, with who reacted by name: "me" for us.
func (w *WA) group(rows []ReactionRow) []Reaction {
	if len(rows) == 0 {
		return nil
	}
	me := ""
	if w.cli.Store.ID != nil {
		me = w.cli.Store.ID.ToNonAD().String()
	}
	ctx := context.Background()
	var out []Reaction
	index := map[string]int{}
	for _, r := range rows {
		i, ok := index[r.Emoji]
		if !ok {
			i = len(out)
			index[r.Emoji] = i
			out = append(out, Reaction{Emoji: r.Emoji, first: r.TS})
		}
		mine := r.Sender == me
		jid, _ := types.ParseJID(r.Sender)
		out[i].Count++
		out[i].Mine = out[i].Mine || mine
		out[i].Who = append(out[i].Who, w.senderName(ctx, jid, "", mine))
	}
	sort.SliceStable(out, func(a, b int) bool {
		if out[a].Count != out[b].Count {
			return out[a].Count > out[b].Count
		}
		return out[a].first < out[b].first
	})
	return out
}

// RepairUnsupported reads rows that older bridges stored as unsupported
// again with the current extract. Edits are applied to the message they
// change, types now skipped are dropped, and types now understood get their
// text. Returns how many rows changed.
func (w *WA) RepairUnsupported(ctx context.Context) int {
	rows, err := w.store.UnsupportedMessages()
	if err != nil {
		w.log.Warnf("unsupported messages: %v", err)
		return 0
	}
	changed := 0
	for _, r := range rows {
		var pm waE2E.Message
		if proto.Unmarshal(r.raw, &pm) != nil {
			continue
		}
		chat, err := types.ParseJID(r.ChatJID)
		if err != nil {
			continue
		}
		sender, _ := types.ParseJID(r.Sender)
		evt := &events.Message{
			Info: types.MessageInfo{
				MessageSource: types.MessageSource{Chat: chat, Sender: sender, IsFromMe: r.FromMe, IsGroup: chat.Server == types.GroupServer},
				ID:            r.ID,
				Timestamp:     time.Unix(r.TS, 0),
			},
			Message: &pm,
		}
		if target, content, ok := w.edit(ctx, evt); ok {
			// Kept, and hidden by nowSkipped, when it can't be read: the
			// original's secret may still arrive with history.
			if content == nil {
				continue
			}
			w.applyEdit(chat, target, content, false)
			_ = w.store.DeleteMessage(r.ChatJID, r.ID)
			changed++
			continue
		}
		e := extract(&pm)
		w.describe(ctx, &e)
		switch {
		case e.Skip:
			_ = w.store.DeleteMessage(r.ChatJID, r.ID)
			changed++
		case e.Text != unsupportedText:
			_ = w.store.SetMessageContent(r.ChatJID, r.ID, e.Text, e.MediaType, e.Filename)
			changed++
		}
	}
	if changed > 0 {
		w.log.Infof("repaired %d messages stored as unsupported", changed)
		w.out.Emit("chats.changed", nil)
	}
	return changed
}

// nowSkipped reports a row stored as unsupported whose type extract has
// since learned to skip, such as album headers saved by older bridges.
// Hiding them here keeps old stores clean without a migration.
func nowSkipped(m *Message) bool {
	if m.Text != unsupportedText || m.raw == nil {
		return false
	}
	var pm waE2E.Message
	if proto.Unmarshal(m.raw, &pm) != nil {
		return false
	}
	return extract(&pm).Skip
}

func (w *WA) decorate(m *Message) {
	if m.MediaType == "" || m.raw == nil {
		return
	}
	var pm waE2E.Message
	if proto.Unmarshal(m.raw, &pm) != nil {
		return
	}
	e := extract(&pm)
	m.Seconds = e.Seconds
	m.Waveform = e.Waveform
	m.Gif = e.Gif
	root := filepath.Join(w.dir, "media")
	if thumb, err := saveThumb(root, m.ChatJID, m.ID, e.Thumb); err == nil {
		m.Thumb = thumb
	} else if len(e.Thumb) > 0 {
		w.log.Warnf("video thumbnail %s: %v", m.ID, err)
	}
	path, err := mediaPath(root, m.ChatJID, m.ID, e.Filename)
	if err != nil {
		return
	}
	if info, err := os.Lstat(path); err == nil && info.Mode().IsRegular() {
		m.Cached = true
	}
}

func mediaPath(root, chatJID, msgID, filename string) (string, error) {
	chat := unsafePathChars.ReplaceAllString(chatJID, "_")
	id := unsafePathChars.ReplaceAllString(msgID, "_")
	base := filepath.Base(filename)
	ext := strings.ToLower(strings.TrimPrefix(filepath.Ext(base), "."))
	stem := strings.TrimSuffix(base, filepath.Ext(base))
	stem = strings.Trim(unsafePathChars.ReplaceAllString(stem, "_"), "._")
	if stem == "" {
		stem = "file"
	}
	if !openableExt[ext] {
		ext = "bin"
	}
	if len(stem) > 80 {
		stem = stem[:80]
	}
	if chat == "" || id == "" || strings.Trim(chat, ".") == "" || strings.Trim(id, ".") == "" {
		return "", errors.New("invalid media reference")
	}
	path := filepath.Join(root, chat, id+"-"+stem+"."+ext)
	if !strings.HasPrefix(filepath.Clean(path), filepath.Clean(root)+string(os.PathSeparator)) {
		return "", errors.New("invalid media path")
	}
	return path, nil
}

// Recovery of an app state collection goes one step further on each failure
// and never repeats a step, so a fault nothing here can cure cannot loop.
// Only a completed sync of the collection starts it over.
const (
	appStateFresh = iota
	appStateFetched
	appStateRecovering
)

// appStateStep decides what resyncAppState does for a failed sync: pull a
// fresh snapshot first, and when that snapshot does not verify either, ask
// the phone for its copy. Anything but a hash mismatch is left to whatsmeow.
func (w *WA) appStateStep(evt *events.AppStateSyncError) string {
	if !errors.Is(evt.Error, appstate.ErrMismatchingLTHash) {
		return ""
	}
	w.appStateMu.Lock()
	defer w.appStateMu.Unlock()
	if w.appStateStage == nil {
		w.appStateStage = map[appstate.WAPatchName]int{}
	}
	stage := w.appStateStage[evt.Name]
	switch {
	case stage == appStateFresh && !evt.FullSync:
		w.appStateStage[evt.Name] = appStateFetched
		return "fetch"
	case stage <= appStateFetched:
		w.appStateStage[evt.Name] = appStateRecovering
		return "recover"
	}
	return ""
}

// appStateWaiting lists collections waiting on the phone's copy.
func (w *WA) appStateWaiting() []appstate.WAPatchName {
	w.appStateMu.Lock()
	defer w.appStateMu.Unlock()
	var out []appstate.WAPatchName
	for name, stage := range w.appStateStage {
		if stage == appStateRecovering {
			out = append(out, name)
		}
	}
	return out
}

// appStateRepaired starts a collection's recovery over after a sync that
// verified, and reports whether the collection had been out of sync.
func (w *WA) appStateRepaired(name appstate.WAPatchName) bool {
	w.appStateMu.Lock()
	defer w.appStateMu.Unlock()
	stage := w.appStateStage[name]
	delete(w.appStateStage, name)
	return stage != appStateFresh
}

// resyncAppState repairs a collection whose local hash no longer matches the
// server's. whatsmeow only logs that mismatch, and from then on every
// incremental patch for the collection fails: for regular_low the phone's
// read marks stop arriving and ours are refused with a 409, so chats read
// here stay unread on the phone. A full fetch resets the hash when the
// snapshot verifies. On accounts the phone has moved to LID addressing the
// server's snapshot itself can fail to verify, so a fresh fetch, or pairing
// again, never helps; only the phone's own copy does (whatsmeow issues 858
// and 1301). The editor is told while that copy is outstanding, because
// read marks do not sync until it arrives.
func (w *WA) resyncAppState(evt *events.AppStateSyncError) {
	// The event is dispatched from inside the failing sync, which still
	// holds whatsmeow's app state lock, so both steps run after this
	// handler returns.
	switch w.appStateStep(evt) {
	case "fetch":
		w.log.Warnf("app state %s out of sync, pulling a fresh snapshot", evt.Name)
		go func() {
			if err := w.cli.FetchAppState(context.Background(), evt.Name, true, false); err != nil {
				w.log.Warnf("app state %s resync: %v", evt.Name, err)
			}
		}()
	case "recover":
		w.log.Warnf("app state %s snapshot does not verify either, asking the phone for its copy", evt.Name)
		w.out.Emit("appstate.waiting", map[string]string{"name": string(evt.Name)})
		w.requestAppStateRecovery(evt.Name)
	}
}

func (w *WA) requestAppStateRecovery(name appstate.WAPatchName) {
	go func() {
		if _, err := w.cli.SendPeerMessage(context.Background(), whatsmeow.BuildAppStateRecoveryRequest(name)); err != nil {
			w.log.Warnf("app state %s recovery request: %v", name, err)
		}
	}()
}

// offlineProgress turns the replay of messages missed while offline into a
// percentage. The server announces the count first (OfflineSyncPreview),
// then sends them one by one.
type offlineProgress struct {
	mu          sync.Mutex
	total, seen int
	last        int
}

func (o *offlineProgress) start(total int) {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.total, o.seen, o.last = total, 0, 0
}

// step counts one replayed message and returns the new percentage when it
// moved, so the editor hears at most a hundred updates however long the
// replay is.
func (o *offlineProgress) step() (int, bool) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.total <= 0 || o.seen >= o.total {
		return 0, false
	}
	o.seen++
	p := o.seen * 100 / o.total
	if p == o.last {
		return 0, false
	}
	o.last = p
	return p, true
}

// learnArchive fetches the archive snapshot once for a store that may have
// missed archive flags, so upgrading does not leave archived chats in the
// list until the next re-pair. Archive actions live in regular_low.
func (w *WA) learnArchive() {
	if err := w.cli.FetchAppState(context.Background(), appstate.WAPatchRegularLow, true, false); err != nil {
		w.log.Warnf("fetch archived chats: %v", err)
	}
}

// groupMeta is what naming a group needs from its info: the subject, and
// the members for a group created without one.
type groupMeta struct {
	Name    string
	Members []types.GroupParticipant
}

// groupInfo asks the server about a group. A fixture answers from its
// timeline instead, and fails until a group_info event, as the server can
// for a busy or restricted group.
func (w *WA) groupInfo(ctx context.Context, jid types.JID) (groupMeta, error) {
	if w.fixture {
		if g, ok := w.groupInfos.Load(jid.String()); ok {
			return g.(groupMeta), nil
		}
		return groupMeta{}, errors.New("no group info in the fixture yet")
	}
	gi, err := w.cli.GetGroupInfo(ctx, jid)
	if err != nil {
		return groupMeta{}, err
	}
	return groupMeta{Name: gi.Name, Members: gi.Participants}, nil
}

// joinedGroups lists every group the account is in, in one request. A
// fixture answers from its timeline.
func (w *WA) joinedGroups(ctx context.Context) (map[string]groupMeta, error) {
	out := map[string]groupMeta{}
	if w.fixture {
		w.joinedInfos.Range(func(k, v any) bool {
			out[k.(string)] = v.(groupMeta)
			return true
		})
		return out, nil
	}
	groups, err := w.cli.GetJoinedGroups(ctx)
	if err != nil {
		return out, err
	}
	for _, g := range groups {
		out[g.JID.String()] = groupMeta{Name: g.Name, Members: g.Participants}
	}
	return out, nil
}

// describe adds what extract can't know without the contact store: the
// names of the people a shared history notice went to.
func (w *WA) describe(ctx context.Context, e *extracted) {
	if e.History == nil {
		return
	}
	var names []string
	for _, r := range e.History.GetHistoryReceivers() {
		j, err := types.ParseJID(r)
		if err != nil {
			continue
		}
		p := types.GroupParticipant{JID: w.canonical(ctx, j, types.EmptyJID), LID: j}
		if w.isMe(p) {
			names = append(names, "you")
		} else if n := w.participantName(ctx, p); n != "" {
			names = append(names, n)
		}
	}
	var since time.Time
	if ts := e.History.GetOldestMessageTimestampInWindow(); ts > 0 {
		since = time.Unix(ts, 0)
	}
	e.Text = historyText(names, since)
}

// membersName names a group without a subject the way the phone does: the
// first names of everyone but us, "Ada, Bram & Gus".
func (w *WA) membersName(ctx context.Context, members []types.GroupParticipant) string {
	var names []string
	for _, p := range members {
		if w.isMe(p) {
			continue
		}
		if n := w.participantName(ctx, p); n != "" {
			names = append(names, strings.Fields(n)[0])
		}
	}
	// The server's order changes between requests; sorting keeps the name
	// from flickering in the list.
	sort.Strings(names)
	return joinNames(names)
}

func joinNames(names []string) string {
	switch len(names) {
	case 0:
		return ""
	case 1:
		return names[0]
	}
	return strings.Join(names[:len(names)-1], ", ") + " & " + names[len(names)-1]
}

// GroupMembers lists who can be mentioned in a group: everyone but us, by
// name. The JID is the one the group addresses them by, which is what a
// mention has to carry.
func (w *WA) GroupMembers(ctx context.Context, chatJID string) ([]map[string]string, error) {
	jid, err := types.ParseJID(chatJID)
	if err != nil {
		return nil, fmt.Errorf("bad jid: %w", err)
	}
	if jid.Server != types.GroupServer {
		return nil, errors.New("not a group")
	}
	g, err := w.groupInfo(ctx, jid)
	if err != nil {
		return nil, err
	}
	out := []map[string]string{}
	for _, p := range g.Members {
		if w.isMe(p) {
			continue
		}
		// The name goes into the compose text when picked; names are chosen
		// by their owners, and a line break would split the message.
		name := strings.Join(strings.Fields(w.participantName(ctx, p)), " ")
		if name == "" {
			name = p.JID.User
		}
		out = append(out, map[string]string{"jid": p.JID.ToNonAD().String(), "name": name})
	}
	sort.Slice(out, func(i, j int) bool { return strings.ToLower(out[i]["name"]) < strings.ToLower(out[j]["name"]) })
	return out, nil
}

func (w *WA) isMe(p types.GroupParticipant) bool {
	for _, own := range []*types.JID{w.cli.Store.ID, &w.cli.Store.LID} {
		if own == nil || own.User == "" {
			continue
		}
		if p.JID.User == own.User || p.PhoneNumber.User == own.User || p.LID.User == own.User {
			return true
		}
	}
	return false
}

// participantName prefers the phone number's contact, since groups that
// address members by LID still have contacts saved under the number. A
// stranger shows as their number, as on the phone.
func (w *WA) participantName(ctx context.Context, p types.GroupParticipant) string {
	for _, j := range []types.JID{p.PhoneNumber, p.JID, p.LID} {
		if j.IsEmpty() {
			continue
		}
		if n, ok := w.names.Load(j.ToNonAD().String()); ok {
			return n.(string)
		}
		if n := w.contactName(ctx, j.ToNonAD()); n != "" {
			return n
		}
	}
	for _, j := range []types.JID{p.PhoneNumber, p.JID} {
		if j.Server == types.DefaultUserServer {
			return "+" + j.User
		}
	}
	return ""
}
