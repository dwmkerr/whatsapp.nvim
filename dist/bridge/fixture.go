package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/jpeg"
	"math"
	"os"
	"strings"
	"time"

	"go.mau.fi/whatsmeow/proto/waAdv"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

// A fixture is a synthetic account: invented people, chats and a timeline of
// the events the WhatsApp servers would send. Replaying it through
// handleEvent exercises the real bridge code without a phone, so a bug in
// how the bridge reads those events shows up the same way it does live.
type fixture struct {
	Me       fixtureMe       `json:"me"`
	Contacts []fixtureName   `json:"contacts"`
	Groups   []fixtureName   `json:"groups"`
	Events   []fixtureEvent  `json:"events"`
	clock    time.Time       // "at" offsets are relative to this
	ids      map[string]bool // generated and declared message ids, to catch clashes
}

type fixtureMe struct {
	Phone string `json:"phone"`
	Name  string `json:"name"`
}

type fixtureName struct {
	JID  string `json:"jid"`
	Name string `json:"name"`
	// LID is the contact's linked-device id. Groups mention people by it,
	// and the store maps it back to the phone number, as the server's
	// mapping does.
	LID string `json:"lid,omitempty"`
}

// fixtureEvent is one entry in the timeline. Type picks which fields apply:
//
//	history          progress, conversations
//	message          chat, from, id, text, media, caption, reply_to, quoted_text, quoted_from, push_name, at;
//	                 react_to and reaction make it a reaction ("" takes one back)
//	mark_read        chat, read, full_sync, at
//	archive          chat, archived, full_sync, at
//	read_receipt     chat, ids, at
//	offline_preview  messages
//	offline_done     messages
//	group_info       chat, name, members, joined_only: the server answers group
//	                 info requests for chat from here on; before it, they fail,
//	                 as they can live. members: participant JIDs, "me" for us;
//	                 a group without a subject has members and no name.
//	                 joined_only: only the joined-groups list names it, the
//	                 per-group request keeps failing
//	group_change     chat, from, subject, join, leave: someone changed a group
//	                 we are in. subject is the new one, "" when removed.
//	joined_group     chat, from, name, members: we were added to a new group
//	typing           chat, from, state, media: someone starts or stops typing
//	                 (state composing or paused; media audio while recording)
type fixtureEvent struct {
	Type    string `json:"type"`
	Note    string `json:"note,omitempty"`     // why the event is in the dataset, e.g. the issue it reproduces
	DelayMS int    `json:"delay_ms,omitempty"` // pause before this event, so recordings show progress

	Progress      int           `json:"progress,omitempty"`
	Conversations []fixtureConv `json:"conversations,omitempty"`

	Chat string `json:"chat,omitempty"`
	fixtureMsg

	Read       *bool    `json:"read,omitempty"`
	Archived   *bool    `json:"archived,omitempty"`
	FullSync   bool     `json:"full_sync,omitempty"`
	IDs        []string `json:"ids,omitempty"`
	Name       string   `json:"name,omitempty"`
	Members    []string `json:"members,omitempty"`
	JoinedOnly bool     `json:"joined_only,omitempty"`
	State      string   `json:"state,omitempty"`
	// Subject is a pointer because removing a group's subject sends an
	// empty one, which must not read as "unchanged".
	Subject  *string  `json:"subject,omitempty"`
	Join     []string `json:"join,omitempty"`
	Leave    []string `json:"leave,omitempty"`
	Messages int      `json:"messages,omitempty"`
}

type fixtureConv struct {
	JID          string       `json:"jid"`
	Name         string       `json:"name,omitempty"`
	Unread       int          `json:"unread,omitempty"`
	MarkedUnread bool         `json:"marked_unread,omitempty"`
	Archived     bool         `json:"archived,omitempty"`
	Messages     []fixtureMsg `json:"messages"`
}

type fixtureMsg struct {
	ID       string `json:"id,omitempty"`
	From     string `json:"from,omitempty"` // "me", a contact jid, or empty for the other side of a direct chat
	Text     string `json:"text,omitempty"`
	Media    string `json:"media,omitempty"` // image, sticker, voice, video, document
	Caption  string `json:"caption,omitempty"`
	Filename string `json:"filename,omitempty"`
	ReplyTo  string `json:"reply_to,omitempty"`
	// QuotedText and QuotedFrom put a copy of the quoted message in the
	// reply, as the phone does, for replies to messages the store never saw.
	QuotedText string `json:"quoted_text,omitempty"`
	QuotedFrom string `json:"quoted_from,omitempty"`
	PushName   string `json:"push_name,omitempty"`
	At         string `json:"at,omitempty"` // Go duration from the replay start ("-26h"), or RFC 3339
	// EditOf makes this message an edit of an earlier one from the same
	// sender, carrying text as its new content. EditKind picks the form:
	// "secret" (the default) is encrypted with the original's secret, as
	// group edits arrive; "plain" is a protocol message.
	EditOf   string `json:"edit_of,omitempty"`
	EditKind string `json:"edit_kind,omitempty"`
	// HDOf makes this image or video the HD copy of an earlier one, which the
	// phone sends straight after the first.
	HDOf string `json:"hd_of,omitempty"`
	// Mentions are the JIDs a message mentions, as "@<user>" in its text.
	Mentions []string `json:"mentions,omitempty"`
	// Gif makes a video one the phone plays as a looping GIF.
	Gif bool `json:"gif,omitempty"`
	// Poll is a poll's question, sent in the newest poll format.
	Poll string `json:"poll,omitempty"`
	// Hidden makes this the stand-in linked devices receive for a message
	// only the phone may show, such as a business's one-time code.
	Hidden bool `json:"hidden,omitempty"`
	// HistoryNotice makes this the notice a member sends when they add
	// people to a group and share recent messages with them.
	HistoryNotice *fixtureHistory `json:"history_notice,omitempty"`
	// ReactTo and Reaction make this a reaction to an earlier message; an
	// empty reaction takes the sender's back. A pointer, so "" is not lost.
	ReactTo  string  `json:"react_to,omitempty"`
	Reaction *string `json:"reaction,omitempty"`
	// Reactions travel with a message in history, as the phone sends them.
	Reactions []fixtureReaction `json:"reactions,omitempty"`
}

type fixtureReaction struct {
	From  string `json:"from,omitempty"` // as in a message
	Emoji string `json:"emoji"`
}

type fixtureHistory struct {
	To    []string `json:"to"`    // JIDs of the people the history went to
	Since string   `json:"since"` // when the shared history starts, like "at"
}

func loadFixture(path string, clock time.Time) (*fixture, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var fx fixture
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&fx); err != nil {
		return nil, fmt.Errorf("fixture %s: %w", path, err)
	}
	if fx.Me.Phone == "" {
		return nil, fmt.Errorf("fixture %s: me.phone is required", path)
	}
	fx.clock = clock
	fx.ids = map[string]bool{}
	// Build every event up front so a typo fails at startup, not halfway
	// through a recording.
	for i, e := range fx.Events {
		if _, err := fx.build(e, i); err != nil {
			return nil, fmt.Errorf("fixture %s: event %d (%s): %w", path, i, e.Type, err)
		}
	}
	fx.ids = map[string]bool{}
	return &fx, nil
}

func (fx *fixture) meJID() types.JID {
	return types.NewJID(fx.Me.Phone, types.DefaultUserServer)
}

func (fx *fixture) at(s string) (time.Time, error) {
	if s == "" {
		return fx.clock, nil
	}
	if d, err := time.ParseDuration(s); err == nil {
		return fx.clock.Add(d), nil
	}
	return time.Parse(time.RFC3339, s)
}

func (fx *fixture) id(declared string, n int) string {
	if declared != "" {
		return declared
	}
	return fmt.Sprintf("FX%04d", n)
}

func parseFixtureJID(s string) (types.JID, error) {
	if s == "" {
		return types.EmptyJID, fmt.Errorf("missing jid")
	}
	return types.ParseJID(s)
}

// message turns a fixture message into the protobuf the phone would send.
// Media carries no downloadable payload, only enough for the bubble and tag.
// message builds the content of m. key is m's own key, which an edit
// points back through.
func (fx *fixture) message(m fixtureMsg, key *waCommon.MessageKey) *waE2E.Message {
	if m.ReactTo != "" {
		return &waE2E.Message{ReactionMessage: &waE2E.ReactionMessage{
			Key:  &waCommon.MessageKey{RemoteJID: key.RemoteJID, ID: proto.String(m.ReactTo)},
			Text: proto.String(*m.Reaction),
		}}
	}
	if m.EditOf != "" {
		target := proto.Clone(key).(*waCommon.MessageKey)
		target.ID = proto.String(m.EditOf)
		content := &waE2E.Message{Conversation: proto.String(m.Text)}
		if m.EditKind == "plain" {
			return &waE2E.Message{ProtocolMessage: &waE2E.ProtocolMessage{
				Type: waE2E.ProtocolMessage_MESSAGE_EDIT.Enum(), Key: target, EditedMessage: content,
			}}
		}
		payload, _ := proto.Marshal(content)
		return &waE2E.Message{SecretEncryptedMessage: &waE2E.SecretEncryptedMessage{
			TargetMessageKey: target, EncPayload: payload, EncIV: make([]byte, 12),
			SecretEncType: waE2E.SecretEncryptedMessage_MESSAGE_EDIT.Enum(),
		}}
	}
	if m.HDOf != "" {
		child := &waE2E.Message{ImageMessage: &waE2E.ImageMessage{Caption: strOrNil(m.Caption), Mimetype: proto.String("image/jpeg")}}
		assoc := waE2E.MessageAssociation_HD_IMAGE_DUAL_UPLOAD
		if m.Media == "video" {
			child = &waE2E.Message{VideoMessage: &waE2E.VideoMessage{Caption: strOrNil(m.Caption), Mimetype: proto.String("video/mp4")}}
			assoc = waE2E.MessageAssociation_HD_VIDEO_DUAL_UPLOAD
		}
		return &waE2E.Message{
			AssociatedChildMessage: &waE2E.FutureProofMessage{Message: child},
			MessageContextInfo: &waE2E.MessageContextInfo{MessageAssociation: &waE2E.MessageAssociation{
				AssociationType:  assoc.Enum(),
				ParentMessageKey: &waCommon.MessageKey{RemoteJID: key.RemoteJID, FromMe: key.FromMe, Participant: key.Participant, ID: proto.String(m.HDOf)},
			}},
		}
	}
	if h := m.HistoryNotice; h != nil {
		md := &waE2E.MessageHistoryMetadata{HistoryReceivers: h.To}
		if since, err := fx.at(h.Since); err == nil && h.Since != "" {
			md.OldestMessageTimestampInWindow = proto.Int64(since.Unix())
		}
		return &waE2E.Message{MessageHistoryNotice: &waE2E.MessageHistoryNotice{MessageHistoryMetadata: md}}
	}
	if m.Hidden {
		return &waE2E.Message{
			PlaceholderMessage: &waE2E.PlaceholderMessage{Type: waE2E.PlaceholderMessage_MASK_LINKED_DEVICES.Enum()},
			MessageContextInfo: &waE2E.MessageContextInfo{},
		}
	}
	if m.Poll != "" {
		return &waE2E.Message{PollCreationMessageV6: &waE2E.PollCreationMessage{Name: proto.String(m.Poll)}}
	}
	var ctxInfo *waE2E.ContextInfo
	if m.ReplyTo != "" {
		ctxInfo = &waE2E.ContextInfo{StanzaID: proto.String(m.ReplyTo)}
		if m.QuotedText != "" {
			ctxInfo.QuotedMessage = &waE2E.Message{Conversation: proto.String(m.QuotedText)}
		}
		if m.QuotedFrom != "" {
			ctxInfo.Participant = proto.String(m.QuotedFrom)
		}
	}
	if len(m.Mentions) > 0 {
		if ctxInfo == nil {
			ctxInfo = &waE2E.ContextInfo{}
		}
		ctxInfo.MentionedJID = m.Mentions
	}
	switch m.Media {
	case "image":
		return &waE2E.Message{ImageMessage: &waE2E.ImageMessage{Caption: strOrNil(m.Caption), Mimetype: proto.String("image/jpeg"), ContextInfo: ctxInfo}}
	case "sticker":
		return &waE2E.Message{StickerMessage: &waE2E.StickerMessage{Mimetype: proto.String("image/webp")}}
	case "voice":
		return &waE2E.Message{AudioMessage: &waE2E.AudioMessage{PTT: proto.Bool(true), Seconds: proto.Uint32(7), Mimetype: proto.String("audio/ogg; codecs=opus")}}
	case "video":
		v := &waE2E.VideoMessage{Caption: strOrNil(m.Caption), Seconds: proto.Uint32(12), Mimetype: proto.String("video/mp4"),
			JPEGThumbnail: fixtureThumb(m.ID), ContextInfo: ctxInfo}
		if m.Gif {
			v.GifPlayback = proto.Bool(true)
			v.Seconds = proto.Uint32(3)
		}
		return &waE2E.Message{VideoMessage: v}
	case "document":
		return &waE2E.Message{DocumentMessage: &waE2E.DocumentMessage{FileName: strOrNil(m.Filename), Caption: strOrNil(m.Caption), Mimetype: proto.String("application/pdf"), ContextInfo: ctxInfo}}
	}
	if ctxInfo != nil {
		return &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: proto.String(m.Text), ContextInfo: ctxInfo}}
	}
	return &waE2E.Message{Conversation: proto.String(m.Text)}
}

// fixtureThumb draws a small landscape thumbnail, as the phone embeds in
// a video message: a dusk gradient with a hill, its colours picked by the
// message id so neighbouring videos look different.
func fixtureThumb(id string) []byte {
	const w, h = 160, 90
	seed := 0
	for _, c := range id {
		seed = seed*31 + int(c)
	}
	hue := uint8(seed % 120)
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			hill := float64(h)*0.62 - 14*math.Sin(float64(x)/float64(w)*math.Pi*1.6+float64(seed%7))
			c := color.RGBA{uint8(60 + y), uint8(40 + hue/2 + uint8(y/2)), uint8(140 - y/2), 255}
			if float64(y) > hill {
				c = color.RGBA{uint8(30 + hue/3), uint8(70 + hue/4), 50, 255}
			}
			img.Set(x, y, c)
		}
	}
	var buf bytes.Buffer
	_ = jpeg.Encode(&buf, img, &jpeg.Options{Quality: 70})
	return buf.Bytes()
}

func strOrNil(s string) *string {
	if s == "" {
		return nil
	}
	return proto.String(s)
}

func (fx *fixture) checkMsg(chat types.JID, m fixtureMsg, id string) error {
	if fx.ids[chat.String()+"/"+id] {
		return fmt.Errorf("duplicate message id %s in %s", id, chat)
	}
	fx.ids[chat.String()+"/"+id] = true
	switch m.Media {
	case "", "image", "sticker", "voice", "video", "document":
	default:
		return fmt.Errorf("unknown media %q", m.Media)
	}
	if chat.Server == types.GroupServer && m.From == "" {
		return fmt.Errorf("group message %s needs from", id)
	}
	switch m.EditKind {
	case "", "secret", "plain":
	default:
		return fmt.Errorf("unknown edit_kind %q", m.EditKind)
	}
	if m.Gif && m.Media != "video" {
		return fmt.Errorf("message %s has gif but is not a video", id)
	}
	if m.EditKind != "" && m.EditOf == "" {
		return fmt.Errorf("message %s has edit_kind but no edit_of", id)
	}
	if (m.ReactTo == "") != (m.Reaction == nil) {
		return fmt.Errorf("message %s: react_to and reaction go together", id)
	}
	for _, r := range m.Reactions {
		if chat.Server == types.GroupServer && r.From == "" {
			return fmt.Errorf("message %s: a reaction in a group needs from", id)
		}
		if _, _, err := fx.sender(chat, r.From); err != nil {
			return fmt.Errorf("message %s: reaction from %q: %w", id, r.From, err)
		}
	}
	if m.HDOf != "" && m.Media != "image" && m.Media != "video" {
		return fmt.Errorf("message %s: hd_of needs media image or video", id)
	}
	if h := m.HistoryNotice; h != nil {
		if len(h.To) == 0 {
			return fmt.Errorf("message %s: history_notice needs to", id)
		}
		for _, j := range h.To {
			if _, err := parseFixtureJID(j); err != nil {
				return fmt.Errorf("message %s: history_notice to %q: %w", id, j, err)
			}
		}
		if _, err := fx.at(h.Since); h.Since != "" && err != nil {
			return fmt.Errorf("message %s: history_notice since: %w", id, err)
		}
	}
	return nil
}

// members resolves participant JIDs, with "me" for us.
func (fx *fixture) members(list []string) ([]types.JID, error) {
	out := make([]types.JID, 0, len(list))
	for _, m := range list {
		if m == "me" {
			out = append(out, fx.meJID())
			continue
		}
		j, err := parseFixtureJID(m)
		if err != nil {
			return nil, fmt.Errorf("member %q: %w", m, err)
		}
		out = append(out, j)
	}
	return out, nil
}

// sender resolves "from" to whether the message is ours and who sent it.
func (fx *fixture) sender(chat types.JID, from string) (types.JID, bool, error) {
	switch from {
	case "me":
		return fx.meJID(), true, nil
	case "":
		return chat, false, nil
	}
	j, err := types.ParseJID(from)
	return j, false, err
}

func (fx *fixture) webMessage(chat types.JID, m fixtureMsg, n int) (*waWeb.WebMessageInfo, error) {
	id := fx.id(m.ID, n)
	if err := fx.checkMsg(chat, m, id); err != nil {
		return nil, err
	}
	ts, err := fx.at(m.At)
	if err != nil {
		return nil, err
	}
	sender, fromMe, err := fx.sender(chat, m.From)
	if err != nil {
		return nil, err
	}
	key := &waCommon.MessageKey{RemoteJID: proto.String(chat.String()), FromMe: proto.Bool(fromMe), ID: proto.String(id)}
	if chat.Server == types.GroupServer && !fromMe {
		key.Participant = proto.String(sender.String())
	}
	var reactions []*waWeb.Reaction
	for i, r := range m.Reactions {
		from, mine, _ := fx.sender(chat, r.From)
		rk := &waCommon.MessageKey{RemoteJID: proto.String(chat.String()), FromMe: proto.Bool(mine), ID: proto.String(fmt.Sprintf("%s-R%d", id, i))}
		if chat.Server == types.GroupServer && !mine {
			rk.Participant = proto.String(from.String())
		}
		reactions = append(reactions, &waWeb.Reaction{
			Key: rk, Text: proto.String(r.Emoji), SenderTimestampMS: proto.Int64(ts.UnixMilli() + int64(i+1)*60000),
		})
	}
	return &waWeb.WebMessageInfo{
		Key:              key,
		Message:          fx.message(m, key),
		MessageTimestamp: proto.Uint64(uint64(ts.Unix())),
		PushName:         strOrNil(m.PushName),
		Reactions:        reactions,
	}, nil
}

// build makes the whatsmeow event for one timeline entry. n numbers
// generated message ids so they stay stable between runs.
func (fx *fixture) build(e fixtureEvent, n int) (interface{}, error) {
	switch e.Type {
	case "history":
		hs := &waHistorySync.HistorySync{
			SyncType: waHistorySync.HistorySync_INITIAL_BOOTSTRAP.Enum(),
			Progress: proto.Uint32(uint32(e.Progress)),
		}
		for ci, c := range e.Conversations {
			chat, err := parseFixtureJID(c.JID)
			if err != nil {
				return nil, err
			}
			conv := &waHistorySync.Conversation{
				ID:             proto.String(chat.String()),
				UnreadCount:    proto.Uint32(uint32(c.Unread)),
				MarkedAsUnread: proto.Bool(c.MarkedUnread),
				Archived:       proto.Bool(c.Archived),
				DisplayName:    strOrNil(c.Name),
			}
			// The phone sends history newest first.
			for mi := len(c.Messages) - 1; mi >= 0; mi-- {
				wm, err := fx.webMessage(chat, c.Messages[mi], n*10000+ci*100+mi)
				if err != nil {
					return nil, err
				}
				conv.Messages = append(conv.Messages, &waHistorySync.HistorySyncMsg{Message: wm})
			}
			hs.Conversations = append(hs.Conversations, conv)
		}
		return &events.HistorySync{Data: hs}, nil
	case "message":
		chat, err := parseFixtureJID(e.Chat)
		if err != nil {
			return nil, err
		}
		id := fx.id(e.ID, n*10000)
		if err := fx.checkMsg(chat, e.fixtureMsg, id); err != nil {
			return nil, err
		}
		ts, err := fx.at(e.At)
		if err != nil {
			return nil, err
		}
		sender, fromMe, err := fx.sender(chat, e.From)
		if err != nil {
			return nil, err
		}
		key := &waCommon.MessageKey{RemoteJID: proto.String(chat.String()), FromMe: proto.Bool(fromMe), ID: proto.String(id)}
		if chat.Server == types.GroupServer && !fromMe {
			key.Participant = proto.String(sender.String())
		}
		return &events.Message{
			Info: types.MessageInfo{
				MessageSource: types.MessageSource{Chat: chat, Sender: sender, IsFromMe: fromMe, IsGroup: chat.Server == types.GroupServer},
				ID:            id,
				PushName:      e.PushName,
				Timestamp:     ts,
			},
			Message: fx.message(e.fixtureMsg, key),
		}, nil
	case "mark_read":
		chat, err := parseFixtureJID(e.Chat)
		if err != nil {
			return nil, err
		}
		if e.Read == nil {
			return nil, fmt.Errorf("mark_read needs read")
		}
		ts, err := fx.at(e.At)
		if err != nil {
			return nil, err
		}
		return &events.MarkChatAsRead{JID: chat, Timestamp: ts, FromFullSync: e.FullSync,
			Action: &waSyncAction.MarkChatAsReadAction{Read: proto.Bool(*e.Read)}}, nil
	case "archive":
		chat, err := parseFixtureJID(e.Chat)
		if err != nil {
			return nil, err
		}
		if e.Archived == nil {
			return nil, fmt.Errorf("archive needs archived")
		}
		ts, err := fx.at(e.At)
		if err != nil {
			return nil, err
		}
		return &events.Archive{JID: chat, Timestamp: ts, FromFullSync: e.FullSync,
			Action: &waSyncAction.ArchiveChatAction{Archived: proto.Bool(*e.Archived)}}, nil
	case "read_receipt":
		chat, err := parseFixtureJID(e.Chat)
		if err != nil {
			return nil, err
		}
		ts, err := fx.at(e.At)
		if err != nil {
			return nil, err
		}
		ids := make([]types.MessageID, len(e.IDs))
		for i, id := range e.IDs {
			ids[i] = types.MessageID(id)
		}
		return &events.Receipt{
			MessageSource: types.MessageSource{Chat: chat, Sender: fx.meJID(), IsFromMe: true, IsGroup: chat.Server == types.GroupServer},
			MessageIDs:    ids,
			Timestamp:     ts,
			Type:          types.ReceiptTypeRead,
		}, nil
	case "typing":
		chat, err := parseFixtureJID(e.Chat)
		if err != nil {
			return nil, err
		}
		sender, fromMe, err := fx.sender(chat, e.From)
		if err != nil {
			return nil, err
		}
		if fromMe {
			return nil, fmt.Errorf("typing comes from someone else")
		}
		state := types.ChatPresence(e.State)
		if state == "" {
			state = types.ChatPresenceComposing
		}
		if state != types.ChatPresenceComposing && state != types.ChatPresencePaused {
			return nil, fmt.Errorf("typing state %q is not composing or paused", e.State)
		}
		if e.Media != "" && e.Media != string(types.ChatPresenceMediaAudio) {
			return nil, fmt.Errorf("typing media %q is not audio", e.Media)
		}
		return &events.ChatPresence{
			MessageSource: types.MessageSource{Chat: chat, Sender: sender, IsGroup: chat.Server == types.GroupServer},
			State:         state,
			Media:         types.ChatPresenceMedia(e.Media),
		}, nil
	case "offline_preview":
		return &events.OfflineSyncPreview{Messages: e.Messages, Total: e.Messages}, nil
	case "offline_done":
		return &events.OfflineSyncCompleted{Count: e.Messages}, nil
	case "group_info":
		chat, err := parseFixtureJID(e.Chat)
		if err != nil {
			return nil, err
		}
		if chat.Server != types.GroupServer || (e.Name == "" && len(e.Members) == 0) {
			return nil, fmt.Errorf("group_info needs a group chat and a name or members")
		}
		members, err := fx.members(e.Members)
		if err != nil {
			return nil, err
		}
		return &fixtureGroupInfo{JID: chat, Name: e.Name, Members: members, JoinedOnly: e.JoinedOnly}, nil
	case "group_change":
		chat, err := parseFixtureJID(e.Chat)
		if err != nil {
			return nil, err
		}
		if chat.Server != types.GroupServer || (e.Subject == nil && len(e.Join) == 0 && len(e.Leave) == 0) {
			return nil, fmt.Errorf("group_change needs a group chat and a subject, join or leave")
		}
		ts, err := fx.at(e.At)
		if err != nil {
			return nil, err
		}
		gi := &events.GroupInfo{JID: chat, Timestamp: ts}
		if e.From != "" {
			sender, _, err := fx.sender(chat, e.From)
			if err != nil {
				return nil, err
			}
			gi.Sender = &sender
		}
		if e.Subject != nil {
			gi.Name = &types.GroupName{Name: *e.Subject, NameSetAt: ts}
		}
		if gi.Join, err = fx.members(e.Join); err != nil {
			return nil, err
		}
		if gi.Leave, err = fx.members(e.Leave); err != nil {
			return nil, err
		}
		return gi, nil
	case "joined_group":
		chat, err := parseFixtureJID(e.Chat)
		if err != nil {
			return nil, err
		}
		if chat.Server != types.GroupServer || (e.Name == "" && len(e.Members) == 0) {
			return nil, fmt.Errorf("joined_group needs a group chat and a name or members")
		}
		members, err := fx.members(e.Members)
		if err != nil {
			return nil, err
		}
		jg := &events.JoinedGroup{Type: "new", GroupInfo: types.GroupInfo{JID: chat, GroupName: types.GroupName{Name: e.Name}}}
		for _, m := range members {
			jg.Participants = append(jg.Participants, types.GroupParticipant{JID: m, PhoneNumber: m})
		}
		if e.From != "" {
			sender, _, err := fx.sender(chat, e.From)
			if err != nil {
				return nil, err
			}
			jg.Sender = &sender
		}
		return jg, nil
	}
	return nil, fmt.Errorf("unknown event type %q", e.Type)
}

// useFixture turns this bridge into a replay of fx: the device looks paired
// as fx.Me, contacts and groups have names, and nothing touches the network.
func (w *WA) useFixture(ctx context.Context, fx *fixture) error {
	me := fx.meJID()
	w.cli.Store.ID = &me
	w.cli.Store.PushName = fx.Me.Name
	// Saving the device wires up its contact and LID stores. The store is
	// the throwaway one main made, so these placeholder keys go nowhere.
	if w.cli.Store.Account == nil {
		w.cli.Store.Account = &waAdv.ADVSignedDeviceIdentity{
			Details: []byte{}, AccountSignature: make([]byte, 64), AccountSignatureKey: make([]byte, 32), DeviceSignature: make([]byte, 64),
		}
	}
	if err := w.cli.Store.Save(ctx); err != nil {
		return fmt.Errorf("fixture device: %w", err)
	}
	w.fixture = true
	for _, c := range fx.Contacts {
		j, err := parseFixtureJID(c.JID)
		if err != nil {
			return fmt.Errorf("contact %q: %w", c.JID, err)
		}
		w.names.Store(j.String(), c.Name)
		if err := w.cli.Store.Contacts.PutContactName(ctx, j, strings.Fields(c.Name)[0], c.Name); err != nil {
			return err
		}
		if c.LID != "" {
			lid, err := parseFixtureJID(c.LID)
			if err != nil {
				return fmt.Errorf("contact %q lid: %w", c.JID, err)
			}
			if err := w.cli.Store.LIDs.PutLIDMapping(ctx, lid, j); err != nil {
				return err
			}
		}
	}
	for _, g := range fx.Groups {
		j, err := parseFixtureJID(g.JID)
		if err != nil {
			return fmt.Errorf("group %q: %w", g.JID, err)
		}
		w.names.Store(j.String(), g.Name)
	}
	return nil
}

// replay sends the timeline through handleEvent in order, as the servers
// would after connecting. A pace of 0 skips the delays, for tests; recordings
// raise it so slow screen captures still catch states that pass in a second.
// fixtureGroupInfo is not a whatsmeow event: replay keeps it as the answer
// groupInfo gives from then on.
type fixtureGroupInfo struct {
	JID        types.JID
	Name       string
	Members    []types.JID
	JoinedOnly bool
}

func (w *WA) replay(fx *fixture, pace float64) {
	w.handleEvent(&events.Connected{})
	for i, e := range fx.Events {
		if pace > 0 && e.DelayMS > 0 {
			time.Sleep(time.Duration(float64(e.DelayMS)*pace) * time.Millisecond)
		}
		evt, err := fx.build(e, i)
		if err != nil {
			w.log.Errorf("fixture event %d: %v", i, err)
			continue
		}
		if gi, ok := evt.(*fixtureGroupInfo); ok {
			g := groupMeta{Name: gi.Name}
			for _, m := range gi.Members {
				g.Members = append(g.Members, types.GroupParticipant{JID: m, PhoneNumber: m})
			}
			w.joinedInfos.Store(gi.JID.String(), g)
			if !gi.JoinedOnly {
				w.groupInfos.Store(gi.JID.String(), g)
			}
			continue
		}
		w.fixtureServerSees(evt)
		// whatsmeow keeps app state from a full sync away from event
		// handlers unless the client asks for it. Replaying it regardless
		// hid that the bridge never asked, so archive and unread marks from
		// pairing worked here and never on a phone.
		if fullSyncAppState(evt) && !w.cli.EmitAppStateEventsOnFullSync {
			continue
		}
		w.handleEvent(evt)
	}
}

func fullSyncAppState(evt interface{}) bool {
	switch v := evt.(type) {
	case *events.MarkChatAsRead:
		return v.FromFullSync
	case *events.Archive:
		return v.FromFullSync
	}
	return false
}

// fixtureServerSees keeps the fixture's group info answers in step with a
// group change, as the server's would be by the time the event arrives.
func (w *WA) fixtureServerSees(evt interface{}) {
	switch v := evt.(type) {
	case *events.GroupInfo:
		key := v.JID.String()
		var g groupMeta
		if old, ok := w.joinedInfos.Load(key); ok {
			g = old.(groupMeta)
		}
		if v.Name != nil {
			g.Name = v.Name.Name
		}
		left := map[string]bool{}
		for _, j := range v.Leave {
			left[j.User] = true
		}
		var members []types.GroupParticipant
		for _, p := range g.Members {
			if !left[p.JID.User] {
				members = append(members, p)
			}
		}
		for _, j := range v.Join {
			members = append(members, types.GroupParticipant{JID: j, PhoneNumber: j})
		}
		g.Members = members
		w.joinedInfos.Store(key, g)
		// A group whose own lookup fails keeps failing after a change.
		if _, ok := w.groupInfos.Load(key); ok {
			w.groupInfos.Store(key, g)
		}
	case *events.JoinedGroup:
		g := groupMeta{Name: v.Name, Members: v.Participants}
		w.joinedInfos.Store(v.JID.String(), g)
		w.groupInfos.Store(v.JID.String(), g)
	}
}
