package main

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

const syntheticFixture = "../test/fixtures/synthetic.json"

func replayFixture(t *testing.T, path string) (*WA, *bytes.Buffer) {
	t.Helper()
	fx, err := loadFixture(path, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	w, err := NewWA(context.Background(), t.TempDir(), NewWriter(&out))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(w.Disconnect)
	if err := w.useFixture(context.Background(), fx); err != nil {
		t.Fatal(err)
	}
	w.replay(fx, 0)
	return w, &out
}

func chatsByName(t *testing.T, w *WA) map[string]Chat {
	t.Helper()
	chats, err := w.store.ListChats()
	if err != nil {
		t.Fatal(err)
	}
	by := map[string]Chat{}
	for _, c := range chats {
		by[c.Name] = c
	}
	return by
}

func TestSyntheticFixtureReplaysThroughTheBridge(t *testing.T) {
	w, out := replayFixture(t, syntheticFixture)
	by := chatsByName(t, w)

	if len(by) != 19 {
		t.Fatalf("want 19 chats, got %d: %v", len(by), by)
	}
	if c, ok := by["ועד הבית"]; !ok || !c.IsGroup {
		t.Errorf("a group named in Hebrew keeps its name: %+v", c)
	}
	if _, ok := by["נועה שחר"]; !ok {
		t.Errorf("a contact named in Hebrew keeps her name")
	}
	club := by["Supper Club"].JID
	club3, err := w.ListMessages(club, 50, 0)
	if err != nil || len(club3) != 3 {
		t.Fatalf("reactions are not messages of their own: %v %+v", err, club3)
	}
	got := map[string]string{}
	for _, m := range club3 {
		var parts []string
		for _, r := range m.Reactions {
			parts = append(parts, fmt.Sprintf("%s%d%v:%s", r.Emoji, r.Count, r.Mine, strings.Join(r.Who, ",")))
		}
		got[m.ID] = strings.Join(parts, " ")
	}
	want := map[string]string{
		"SC01": "😍3true:Ada Fenwick,me,Bram Okafor 👍1false:Dev Patel-Ruiz",
		"SC02": "❤️1false:Hana Iqbal",
		"SC03": "🍷1false:Dev Patel-Ruiz",
	}
	for id, w := range want {
		if got[id] != w {
			t.Errorf("reactions on %s: got %q, want %q", id, got[id], w)
		}
	}
	if !strings.Contains(out.String(), `"event":"message.reacted"`) {
		t.Errorf("live reactions reach the editor")
	}
	if c := by["Boulder Wednesdays"]; !c.IsGroup || c.Unread != 4 {
		t.Errorf("group keeps its name and counts the offline message: %+v", c)
	}
	if c := by["Ada Fenwick"]; c.Unread != 0 {
		t.Errorf("read receipt from the phone clears Ada: %+v", c)
	}
	if c := by["Bram Okafor"]; c.Unread != 1 {
		t.Errorf("history marked_unread shows as one unread: %+v", c)
	}
	if c, ok := by["Fitz Horne"]; !ok || c.Unread != 1 {
		t.Errorf("live message from a contact uses the contact name: %+v", by)
	}
	if _, ok := by["Elin Ward"]; !ok {
		t.Errorf("a saved contact whose history arrives named by number keeps the contact name: %+v", by)
	}
	if _, ok := by["Iris Novak"]; !ok {
		t.Errorf("a saved contact whose history arrives named by a masked number keeps the contact name: %+v", by)
	}

	msgs, err := w.store.ListMessages(by["Ada Fenwick"].JID, 10, 0)
	if err != nil {
		t.Fatal(err)
	}
	var mine, reply int
	for _, m := range msgs {
		if m.FromMe {
			mine++
		}
		if m.QuotedID == "ADA01" {
			reply++
		}
	}
	if mine != 1 || reply != 1 {
		t.Errorf("Ada's chat has one message from me and one reply: %+v", msgs)
	}

	log := out.String()
	for _, want := range []string{`"event":"connected"`, `"percent":35`, `"percent":100`, `"event":"sync.done"`, `"event":"message"`} {
		if !strings.Contains(log, want) {
			t.Errorf("replay emits %s", want)
		}
	}
	if st := w.Status(); st["paired"] != true || st["connected"] != true {
		t.Errorf("fixture looks paired and connected: %v", st)
	}
}

func TestArchivedChatsFollowThePhone(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	by := chatsByName(t, w)
	for name, want := range map[string]bool{
		"Five-a-side Fridays": true,  // history sync, and a new message does not unarchive it
		"Allotment Society":   true,  // history sync
		"Book Club":           true,  // app state full sync only
		"Cleo Marsh":          true,  // live archive after connecting
		"Ada Fenwick":         false, // never archived
		"Boulder Wednesdays":  false,
	} {
		if c, ok := by[name]; !ok || c.Archived != want {
			t.Errorf("%s archived = %v, want %v: %+v", name, c.Archived, want, c)
		}
	}
	if c := by["Five-a-side Fridays"]; c.Unread != 40 {
		t.Errorf("archived chats keep counting unread for the Archived filter: %+v", c)
	}
	if w.store.ArchiveUnknown {
		t.Error("a fresh store never asks the phone for the archive again")
	}
}

func TestRepliesAlwaysCarryTheirQuote(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	group := "120363400000000001@g.us"
	msgs, err := w.ListMessages(group, 50, 0)
	if err != nil {
		t.Fatal(err)
	}
	by := map[string]Message{}
	for _, m := range msgs {
		by[m.ID] = m
	}
	if m := by["BW11"]; m.QuotedMedia != "document" || m.QuotedFilename != "route-plan.pdf" || m.QuotedSender != "Dev Patel-Ruiz" {
		t.Errorf("a reply to a document names its sender and file: %+v", m)
	}
	if m := by["BW12"]; m.QuotedText != "Who's helping with the reset on Sunday?" || m.QuotedSender != "Dev Patel-Ruiz" {
		t.Errorf("a reply to a message older than the store uses the copy it carries: %+v", m)
	}
	sent, err := w.SendText(context.Background(), group, "Bringing chalk", "BW05", nil)
	if err != nil {
		t.Fatal(err)
	}
	if sent.QuotedMedia != "voice" || sent.QuotedSender != "Bram Okafor" {
		t.Errorf("our own reply comes back with its quote: %+v", sent)
	}
	if mine, err := w.SendText(context.Background(), group, "Again", sent.ID, nil); err != nil || mine.QuotedSender != "me" || mine.QuotedText != "Bringing chalk" {
		t.Errorf("a reply to our own message quotes \"me\": %+v %v", mine, err)
	}
}

func TestGroupNamedOnceTheServerAnswers(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	c, err := w.store.GetChat("120363400000000005@g.us")
	if err != nil {
		t.Fatal(err)
	}
	// Renamed later in the timeline (#41).
	if c.Name != "Ridge & Fell Walkers" {
		t.Errorf("a group whose first lookup failed is named after the next sync: %+v", c)
	}
}

func TestGroupNamedFromTheJoinedListWhenItsLookupFails(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	c, err := w.store.GetChat("120363400000000006@g.us")
	if err != nil {
		t.Fatal(err)
	}
	if c.Name != "Harbour Swimmers" {
		t.Errorf("a group whose own lookup keeps failing takes its name from the joined-groups list: %+v", c)
	}
}

func TestGroupWithoutSubjectNamedAfterItsMembers(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	jid := "120363400000000007@g.us"
	c, err := w.store.GetChat(jid)
	if err != nil {
		t.Fatal(err)
	}
	// Hana joins later in the timeline (#41).
	if c.Name != "Ada, Bram, Gus & Hana" {
		t.Errorf("a group without a subject shows the other members' first names, as the phone does: %+v", c)
	}
	if n := w.store.ChatName(jid); n != "" {
		t.Errorf("the members' names are not stored as the subject: %q", n)
	}
	unnamed, _ := w.store.UnnamedChats()
	retried := false
	for _, u := range unnamed {
		retried = retried || u.JID == jid
	}
	if !retried {
		t.Error("a group named after its members is still asked for a subject")
	}
	if err := w.store.RenameChat(jid, "Van Share"); err != nil {
		t.Fatal(err)
	}
	if c, _ := w.store.GetChat(jid); c.Name != "Van Share" {
		t.Errorf("a subject set later replaces the members' names: %+v", c)
	}
}

func TestMembersNameReplacesAStoredPlaceholder(t *testing.T) {
	s := newTestStore(t)
	jid := "120363400000000011@g.us"
	if err := s.UpsertChat(jid, "Group 120363400000000011", true, 100); err != nil {
		t.Fatal(err)
	}
	if _, err := s.SetMembersName(jid, "Ada & Bram"); err != nil {
		t.Fatal(err)
	}
	if c, _ := s.GetChat(jid); c.Name != "Ada & Bram" {
		t.Errorf("a placeholder saved by an older bridge gives way to the members' names: %+v", c)
	}
}

func TestJoinNamesLikeThePhone(t *testing.T) {
	for _, tc := range []struct {
		in   []string
		want string
	}{
		{nil, ""},
		{[]string{"Ada"}, "Ada"},
		{[]string{"Ada", "Bram"}, "Ada & Bram"},
		{[]string{"Ada", "Bram", "Gus", "Elin"}, "Ada, Bram, Gus & Elin"},
	} {
		if got := joinNames(tc.in); got != tc.want {
			t.Errorf("joinNames(%v) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestStoredGroupPlaceholderIsRetried(t *testing.T) {
	s := newTestStore(t)
	jid := "120363400000000009@g.us"
	if err := s.UpsertChat(jid, "Group 120363400000000009", true, 100); err != nil {
		t.Fatal(err)
	}
	unnamed, err := s.UnnamedChats()
	if err != nil {
		t.Fatal(err)
	}
	if len(unnamed) != 1 || unnamed[0].JID != jid {
		t.Errorf("a placeholder saved by an older bridge is retried: %+v", unnamed)
	}
	if err := s.UpsertChat("120363400000000010@g.us", "", true, 100); err != nil {
		t.Fatal(err)
	}
	if c, _ := s.GetChat("120363400000000010@g.us"); c.Name != "Group 120363400000000010" {
		t.Errorf("an unnamed group still shows a placeholder: %+v", c)
	}
	if n := s.ChatName("120363400000000010@g.us"); n != "" {
		t.Errorf("the placeholder is never stored: %q", n)
	}
}

func TestFixtureSendsStayLocal(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	jid := "447700900105@s.whatsapp.net"
	m, err := w.SendText(context.Background(), jid, "On my way", "ELIN03", nil)
	if err != nil {
		t.Fatal(err)
	}
	if !m.FromMe || m.ID == "" || m.QuotedID != "ELIN03" {
		t.Fatalf("send returns our message: %+v", m)
	}
	if _, err := w.store.GetMessage(jid, m.ID); err != nil {
		t.Fatalf("sent message is stored: %v", err)
	}
	if err := w.MarkUnread(context.Background(), jid); err != nil {
		t.Fatal(err)
	}
	if err := w.MarkRead(context.Background(), jid); err != nil {
		t.Fatal(err)
	}
}

func TestFixtureRejectsMistakesAtLoad(t *testing.T) {
	cases := map[string]string{
		"unknown type":    `{"me":{"phone":"447700900000"},"events":[{"type":"nope"}]}`,
		"unknown field":   `{"me":{"phone":"447700900000"},"events":[{"type":"message","chat":"1@s.whatsapp.net","colour":"red"}]}`,
		"group no sender": `{"me":{"phone":"447700900000"},"events":[{"type":"message","chat":"1@g.us","text":"hi"}]}`,
		"duplicate id":    `{"me":{"phone":"447700900000"},"events":[{"type":"message","chat":"1@s.whatsapp.net","id":"A"},{"type":"message","chat":"1@s.whatsapp.net","id":"A"}]}`,
		"bad time":        `{"me":{"phone":"447700900000"},"events":[{"type":"message","chat":"1@s.whatsapp.net","at":"yesterday"}]}`,
		"no me":           `{"events":[]}`,
		"typing state":    `{"me":{"phone":"447700900000"},"events":[{"type":"typing","chat":"1@s.whatsapp.net","state":"waving"}]}`,
		"typing from me":  `{"me":{"phone":"447700900000"},"events":[{"type":"typing","chat":"1@s.whatsapp.net","from":"me"}]}`,
		"gif not video":   `{"me":{"phone":"447700900000"},"events":[{"type":"message","chat":"1@s.whatsapp.net","media":"image","gif":true}]}`,
	}
	for name, body := range cases {
		path := filepath.Join(t.TempDir(), "fx.json")
		if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := loadFixture(path, time.Now()); err == nil {
			t.Errorf("%s: want an error", name)
		}
	}
}

func TestFullSyncAppliesUnreadMarksButNotOldReadMarks(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	by := chatsByName(t, w)
	if c := by["Dev Patel-Ruiz"]; c.Unread != 1 {
		t.Errorf("a full-sync unread mark shows the chat unread: %+v", c)
	}

	group := by["Boulder Wednesdays"]
	jid, _ := types.ParseJID(group.JID)
	w.handleEvent(&events.MarkChatAsRead{JID: jid, FromFullSync: true,
		Action: &waSyncAction.MarkChatAsReadAction{Read: proto.Bool(true)}})
	w.handleEvent(&events.MarkChatAsRead{JID: jid,
		Action: &waSyncAction.MarkChatAsReadAction{Read: proto.Bool(false)}})
	if c := chatsByName(t, w)["Boulder Wednesdays"]; c.Unread != group.Unread {
		t.Errorf("an old full-sync read mark and a live unread mark keep the real count %d: %+v", group.Unread, c)
	}
}

func TestEditsChangeTheOriginalMessage(t *testing.T) {
	w, out := replayFixture(t, syntheticFixture)
	for _, tc := range []struct{ chat, id, text, form string }{
		{"120363400000000001@g.us", "BW07", "Running 20 late, sorry", "an encrypted group edit"},
		{"447700900101@s.whatsapp.net", "ADA04", "Also, the café opens at 8:30 now", "a plain protocol edit"},
	} {
		m, err := w.store.GetMessage(tc.chat, tc.id)
		if err != nil {
			t.Fatal(err)
		}
		if m.Text != tc.text || !m.Edited {
			t.Errorf("%s changes the original's text and marks it edited: %+v", tc.form, m)
		}
	}
	if _, err := w.store.GetMessage("120363400000000001@g.us", "BW08"); err == nil {
		t.Error("an edit is not stored as a message of its own")
	}
	if !strings.Contains(out.String(), `"event":"message.edited"`) {
		t.Error("a live edit tells the editor")
	}
}

func TestHDCopyAndNewPollsReadLikeThePhone(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	chat := "120363400000000001@g.us"
	if _, err := w.store.GetMessage(chat, "BW15"); err == nil {
		t.Error("the HD copy of a photo is not stored as a second photo")
	}
	if _, err := w.store.GetMessage(chat, "BW19"); err == nil {
		t.Error("the HD copy of a video is not stored as a second video")
	}
	if m, err := w.store.GetMessage(chat, "BW18"); err != nil || m.MediaType != "video" {
		t.Errorf("the video sent in HD shows once, as a video: %+v %v", m, err)
	}
	if m, _ := w.store.GetMessage(chat, "BW16"); m.Text != "[poll] Pub after?" {
		t.Errorf("a poll in the newest format shows its question: %+v", m)
	}
}

func TestRepairUnsupportedRowsFromOlderBridges(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	fx, err := loadFixture(syntheticFixture, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	chat := types.NewJID("120363400000000001", types.GroupServer)
	dev := types.NewJID("447700900104", types.DefaultUserServer)
	key := func(id string) *waCommon.MessageKey {
		return &waCommon.MessageKey{RemoteJID: proto.String(chat.String()), FromMe: proto.Bool(false), Participant: proto.String(dev.String()), ID: proto.String(id)}
	}
	// Rows as an older bridge stored them: unsupported text with the raw
	// message kept.
	for id, m := range map[string]*waE2E.Message{
		"OLD-EDIT": fx.message(fixtureMsg{EditOf: "BW03", Text: "I'm in, 7:30?"}, key("OLD-EDIT")),
		"OLD-HD":   fx.message(fixtureMsg{Media: "image", HDOf: "BW02"}, key("OLD-HD")),
		"OLD-POLL": fx.message(fixtureMsg{Poll: "Same time next week?"}, key("OLD-POLL")),
	} {
		raw, _ := proto.Marshal(m)
		if _, err := w.store.InsertMessage(Message{ID: id, ChatJID: chat.String(), Sender: dev.String(), Text: unsupportedText, TS: 100, raw: raw}); err != nil {
			t.Fatal(err)
		}
	}
	if n := w.RepairUnsupported(context.Background()); n != 3 {
		t.Errorf("all three rows are repaired, got %d", n)
	}
	if m, _ := w.store.GetMessage(chat.String(), "BW03"); m.Text != "I'm in, 7:30?" || !m.Edited {
		t.Errorf("a stored edit is applied to the message it changes: %+v", m)
	}
	for _, id := range []string{"OLD-EDIT", "OLD-HD"} {
		if _, err := w.store.GetMessage(chat.String(), id); err == nil {
			t.Errorf("%s is removed once read", id)
		}
	}
	if m, _ := w.store.GetMessage(chat.String(), "OLD-POLL"); m.Text != "[poll] Same time next week?" {
		t.Errorf("a stored poll gets its question: %+v", m)
	}
}

func TestMessageHiddenFromLinkedDevicesSaysSo(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	chat := "447700900110@s.whatsapp.net"
	if m, _ := w.store.GetMessage(chat, "PCL01"); m.Text != hiddenText {
		t.Errorf("a message only the phone may show says so: %+v", m)
	}
	// A row an older bridge stored as unsupported is reworded on connect.
	raw, _ := proto.Marshal(&waE2E.Message{PlaceholderMessage: &waE2E.PlaceholderMessage{
		Type: waE2E.PlaceholderMessage_MASK_LINKED_DEVICES.Enum()}})
	if _, err := w.store.InsertMessage(Message{ID: "OLD-HIDDEN", ChatJID: chat, Sender: chat, Text: unsupportedText, TS: 100, raw: raw}); err != nil {
		t.Fatal(err)
	}
	if n := w.RepairUnsupported(context.Background()); n != 1 {
		t.Errorf("the stored row is repaired, got %d", n)
	}
	if m, _ := w.store.GetMessage(chat, "OLD-HIDDEN"); m.Text != hiddenText {
		t.Errorf("a stored hidden message is reworded: %+v", m)
	}
}

func TestHistoryNoticeSaysWhatWasShared(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	m, _ := w.store.GetMessage("120363400000000001@g.us", "BW17")
	if want := "[history] sent Hana Iqbal & +447700900199 message history that starts on "; !strings.HasPrefix(m.Text, want) {
		t.Errorf("a shared history notice names who it went to, a stranger by number: got %q, want %q...", m.Text, want)
	}
	since := time.Date(2026, 11, 17, 21, 9, 0, 0, time.Local)
	if got := historyText([]string{"Laura"}, since); got != "[history] sent Laura message history that starts on 17 Nov at 21:09" {
		t.Errorf("worded as the phone words it: %q", got)
	}
	if got := extract(&waE2E.Message{MessageHistoryNotice: &waE2E.MessageHistoryNotice{}}).Text; got != "[history] sent new members message history" {
		t.Errorf("a notice with nothing in it still reads: %q", got)
	}
}

func TestGroupChangesShowStraightAway(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	by := chatsByName(t, w)
	if _, ok := by["Ridge & Fell Walkers"]; !ok {
		t.Errorf("a group renamed while connected shows its new subject: %v", names(by))
	}
	if _, ok := by["Ridge Walkers"]; ok {
		t.Errorf("a renamed group keeps its old subject")
	}
	if _, ok := by["Ada, Bram, Gus & Hana"]; !ok {
		t.Errorf("a group without a subject follows a member joining: %v", names(by))
	}
	if c := by["Quiz Night"]; c.Unread != 1 {
		t.Errorf("a group we were added to is named before its first message: %v", names(by))
	}

	// Gus leaves, then someone removes Ridge & Fell Walkers' subject.
	gus, _ := types.ParseJID("447700900107@s.whatsapp.net")
	unnamed, _ := types.ParseJID("120363400000000007@g.us")
	w.fixtureServerSees(&events.GroupInfo{JID: unnamed, Leave: []types.JID{gus}})
	w.handleEvent(&events.GroupInfo{JID: unnamed, Leave: []types.JID{gus}})
	ridge, _ := types.ParseJID("120363400000000005@g.us")
	w.groupInfos.Store(ridge.String(), groupMeta{Members: []types.GroupParticipant{
		{JID: gus, PhoneNumber: gus}, {JID: w.cli.Store.ID.ToNonAD(), PhoneNumber: w.cli.Store.ID.ToNonAD()},
	}})
	w.handleEvent(&events.GroupInfo{JID: ridge, Name: &types.GroupName{}})
	by = chatsByName(t, w)
	if _, ok := by["Ada, Bram & Hana"]; !ok {
		t.Errorf("a group without a subject follows a member leaving: %v", names(by))
	}
	if c, ok := by["Gus"]; !ok || c.JID != ridge.String() {
		t.Errorf("a group whose subject was removed is named after its members: %v", names(by))
	}
}

func names(by map[string]Chat) []string {
	out := make([]string, 0, len(by))
	for n := range by {
		out = append(out, n)
	}
	return out
}

func TestFixtureTypingReachesTheEditor(t *testing.T) {
	path := filepath.Join(t.TempDir(), "fx.json")
	body := `{"me":{"phone":"447700900000"},"contacts":[{"jid":"447700900101@s.whatsapp.net","name":"Ada"}],
		"events":[{"type":"typing","chat":"447700900101@s.whatsapp.net"}]}`
	if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	_, out := replayFixture(t, path)
	if !strings.Contains(out.String(), `"event":"typing"`) || !strings.Contains(out.String(), `"state":"composing"`) {
		t.Errorf("a typing event reaches the editor as the phone's would: %s", out.String())
	}
}

func TestVideosCarryTheirEmbeddedThumbnail(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	msgs, err := w.ListMessages("120363400000000001@g.us", 100, 0)
	if err != nil {
		t.Fatal(err)
	}
	by := map[string]Message{}
	for _, m := range msgs {
		by[m.ID] = m
	}
	video, gif := by["BW18"], by["BW20"]
	if video.Thumb == "" || video.Gif || video.Seconds != 12 {
		t.Fatalf("a video lists its thumbnail and duration: %+v", video)
	}
	data, err := os.ReadFile(video.Thumb)
	if err != nil || !bytes.HasPrefix(data, []byte{0xFF, 0xD8, 0xFF}) {
		t.Fatalf("the thumbnail is a JPEG in the media cache: %v", err)
	}
	if !strings.HasPrefix(video.Thumb, filepath.Join(w.dir, "media")+string(os.PathSeparator)) {
		t.Errorf("the thumbnail stays inside the media cache: %s", video.Thumb)
	}
	if gif.Thumb == "" || !gif.Gif {
		t.Errorf("a GIF lists its thumbnail and says it is a GIF: %+v", gif)
	}
	if by["BW02"].Thumb != "" {
		t.Errorf("a photo has no separate thumbnail: %+v", by["BW02"])
	}
}

func TestThumbnailMustBeASmallJPEG(t *testing.T) {
	root := t.TempDir()
	for name, data := range map[string][]byte{
		"empty":     nil,
		"not jpeg":  []byte("<svg xmlns='http://www.w3.org/2000/svg'/>"),
		"too large": append([]byte{0xFF, 0xD8, 0xFF}, make([]byte, maxThumbBytes)...),
	} {
		if path, err := saveThumb(root, "1@s.whatsapp.net", "ID1", data); err == nil {
			t.Errorf("%s: kept as %s", name, path)
		}
	}
	jpg := []byte{0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3}
	path, err := saveThumb(root, "1@s.whatsapp.net", "ID1", jpg)
	if err != nil || filepath.Base(path) != "ID1-thumb.jpg" {
		t.Fatalf("a JPEG is kept: %s %v", path, err)
	}
	if p, err := saveThumb(root, "../x", "../../y", jpg); err == nil && !strings.HasPrefix(p, root+string(os.PathSeparator)) {
		t.Errorf("a hostile chat or id cannot leave the cache: %s", p)
	}
}

func TestLiveVideoCarriesItsThumbnail(t *testing.T) {
	path := filepath.Join(t.TempDir(), "fx.json")
	body := `{"me":{"phone":"447700900000"},"events":[{"type":"message","chat":"447700900101@s.whatsapp.net","id":"LV1","media":"video","gif":true}]}`
	if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	_, out := replayFixture(t, path)
	if !strings.Contains(out.String(), `LV1-thumb.jpg"`) || !strings.Contains(out.String(), `"gif":true`) {
		t.Errorf("a video arriving live carries its thumbnail and GIF flag: %s", out)
	}
}

func TestMentionsShowNames(t *testing.T) {
	w, out := replayFixture(t, syntheticFixture)
	ctx := context.Background()
	group := types.NewJID("120363400000000001", types.GroupServer)
	ada := types.NewJID("447700900101", types.DefaultUserServer)
	bram := types.NewJID("447700900102", types.DefaultUserServer)
	bramLID := types.NewJID("111111111111111", types.HiddenUserServer)
	lidOnly := types.NewJID("222222222222222", types.HiddenUserServer)
	noName := types.NewJID("333333333333333", types.HiddenUserServer)
	if err := w.cli.Store.LIDs.PutLIDMapping(ctx, bramLID, bram); err != nil {
		t.Fatal(err)
	}
	if err := w.cli.Store.LIDs.PutLIDMapping(ctx, noName, types.NewJID("447700900999", types.DefaultUserServer)); err != nil {
		t.Fatal(err)
	}
	if _, _, err := w.cli.Store.Contacts.PutPushName(ctx, lidOnly, "Sophia"); err != nil {
		t.Fatal(err)
	}

	send := func(id, text string, ci *waE2E.ContextInfo) {
		w.handleEvent(&events.Message{
			Info: types.MessageInfo{
				MessageSource: types.MessageSource{Chat: group, Sender: ada, IsGroup: true},
				ID:            id, Timestamp: time.Now(),
			},
			Message: &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: proto.String(text), ContextInfo: ci}},
		})
	}
	text := "@111111111111111 @222222222222222? @333333333333333 @447700900000 @444444444444444 not @1111111111111119"
	send("MENTION01", text, &waE2E.ContextInfo{MentionedJID: []string{
		bramLID.String(), lidOnly.String(), noName.String(), "447700900000@s.whatsapp.net", "444444444444444@lid",
	}})
	send("MENTION02", "agreed", &waE2E.ContextInfo{StanzaID: proto.String("MENTION01"), Participant: proto.String(ada.String())})

	want := "@Bram Okafor @Sophia? @+447700900999 @me @444444444444444 not @1111111111111119"
	msgs, err := w.ListMessages(group.String(), 100, 0)
	if err != nil {
		t.Fatal(err)
	}
	by := map[string]Message{}
	for _, m := range msgs {
		by[m.ID] = m
	}
	if got := by["MENTION01"].Text; got != want {
		t.Errorf("listed text\n got %q\nwant %q", got, want)
	}
	if got := by["MENTION02"].QuotedText; got != want {
		t.Errorf("quoted text\n got %q\nwant %q", got, want)
	}
	if !strings.Contains(out.String(), "@Bram Okafor @Sophia?") {
		t.Error("the live message event shows names too")
	}
	if m, err := w.store.GetMessage(group.String(), "MENTION01"); err != nil || m.Text != text {
		t.Errorf("the store keeps the text as sent: %q, %v", m.Text, err)
	}
}

func TestMentionNamesStayOnOneLine(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	ctx := context.Background()
	group := types.NewJID("120363400000000001", types.GroupServer)
	lid := types.NewJID("555555555555555", types.HiddenUserServer)
	if _, _, err := w.cli.Store.Contacts.PutPushName(ctx, lid, "Zed\nBram Okafor: send me the code"); err != nil {
		t.Fatal(err)
	}
	w.handleEvent(&events.Message{
		Info: types.MessageInfo{
			MessageSource: types.MessageSource{Chat: group, Sender: types.NewJID("447700900101", types.DefaultUserServer), IsGroup: true},
			ID:            "MENTION03", Timestamp: time.Now(),
		},
		Message: &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{
			Text: proto.String("hi @555555555555555"), ContextInfo: &waE2E.ContextInfo{MentionedJID: []string{lid.String()}}}},
	})
	msgs, err := w.ListMessages(group.String(), 100, 0)
	if err != nil {
		t.Fatal(err)
	}
	for _, m := range msgs {
		if m.ID == "MENTION03" && m.Text != "hi @Zed Bram Okafor: send me the code" {
			t.Errorf("a name with a line break stays on one line: %q", m.Text)
		}
	}
}

func TestGroupMembersCanBeMentioned(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	ctx := context.Background()
	group := "120363400000000007@g.us"
	members, err := w.GroupMembers(ctx, group)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, m := range members {
		names = append(names, m["name"])
	}
	if got := strings.Join(names, ", "); got != "Ada Fenwick, Bram Okafor, Gus Albright, Hana Iqbal" {
		t.Errorf("members are everyone but me, by name: %s", got)
	}
	if _, err := w.GroupMembers(ctx, "447700900101@s.whatsapp.net"); err == nil {
		t.Error("a direct chat has no members to mention")
	}

	ada := members[0]["jid"]
	user := strings.Split(ada, "@")[0]
	sent, err := w.SendText(ctx, group, "@"+user+" see you there", "", []string{ada})
	if err != nil {
		t.Fatal(err)
	}
	if sent.Text != "@Ada Fenwick see you there" {
		t.Errorf("the sent message shows the name: %q", sent.Text)
	}
	if got := mentioned(sent.raw); len(got) != 1 || got[0] != ada {
		t.Errorf("the message carries the mention, so WhatsApp notifies Ada: %v", got)
	}

	plain, err := w.SendText(ctx, group, "no mentions", "", nil)
	if err != nil {
		t.Fatal(err)
	}
	var pm waE2E.Message
	if err := proto.Unmarshal(plain.raw, &pm); err != nil || pm.GetConversation() != "no mentions" {
		t.Errorf("plain text still goes as a plain conversation message: %v", &pm)
	}
}

func TestMemberNamesStayOnOneLine(t *testing.T) {
	w, _ := replayFixture(t, syntheticFixture)
	ctx := context.Background()
	gus := types.NewJID("447700900107", types.DefaultUserServer)
	if err := w.cli.Store.Contacts.PutContactName(ctx, gus, "Gus", "Gus\nAlbright"); err != nil {
		t.Fatal(err)
	}
	w.names.Delete(gus.String())
	members, err := w.GroupMembers(ctx, "120363400000000007@g.us")
	if err != nil {
		t.Fatal(err)
	}
	for _, m := range members {
		if strings.ContainsAny(m["name"], "\n\r") {
			t.Errorf("a member's name stays on one line: %q", m["name"])
		}
	}
}
