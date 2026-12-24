// whatsapp-mcp links WhatsApp accounts as companion devices, keeps their messages
// in SQLite and serves them over MCP. A separate listener serves the page that
// links accounts.
package main

import (
	"context"
	"database/sql"
	"errors"
	"flag"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"

	_ "github.com/mattn/go-sqlite3"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
)

const schema = `
CREATE TABLE IF NOT EXISTS messages (
	seq INTEGER PRIMARY KEY AUTOINCREMENT,
	account TEXT NOT NULL,
	chat TEXT NOT NULL,
	id TEXT NOT NULL,
	sender TEXT NOT NULL,
	sender_name TEXT NOT NULL,
	from_me INTEGER NOT NULL,
	time INTEGER NOT NULL,
	text TEXT NOT NULL,
	-- 0 for messages from the history sync that follows linking.
	live INTEGER NOT NULL,
	UNIQUE (account, chat, id)
);
CREATE INDEX IF NOT EXISTS messages_chat_time ON messages (account, chat, time);
CREATE TABLE IF NOT EXISTS chats (
	account TEXT NOT NULL,
	jid TEXT NOT NULL,
	name TEXT NOT NULL,
	PRIMARY KEY (account, jid)
);
-- Messages sent through send_message, which the send limits count.
CREATE TABLE IF NOT EXISTS sent (
	account TEXT NOT NULL,
	chat TEXT NOT NULL,
	id TEXT NOT NULL,
	-- 1 when the chat had never written to the account before.
	cold INTEGER NOT NULL,
	PRIMARY KEY (account, chat, id)
);
-- The media of messages, downloaded from WhatsApp on request.
CREATE TABLE IF NOT EXISTS media (
	account TEXT NOT NULL,
	chat TEXT NOT NULL,
	id TEXT NOT NULL,
	-- image, sticker, video, audio or voice.
	kind TEXT NOT NULL,
	-- A waE2E.Message holding only the media, with its keys and path.
	message BLOB NOT NULL,
	-- SHA-256 of the file, which the same-message limit compares; WhatsApp may omit it.
	hash BLOB,
	-- The chat and sender as WhatsApp gave them, before mapping LIDs to phone
	-- numbers; asking the phone to upload expired media again needs them.
	raw_chat TEXT NOT NULL,
	raw_sender TEXT NOT NULL,
	PRIMARY KEY (account, chat, id)
);
-- Until when an account sends nothing after WhatsApp rate limited it.
CREATE TABLE IF NOT EXISTS paused (
	account TEXT PRIMARY KEY,
	until INTEGER NOT NULL
);
`

type App struct {
	db        *sql.DB
	container *sqlstore.Container
	mu        sync.Mutex
	clients   map[string]*whatsmeow.Client // by account, the phone number
	links     map[string]*Link
	sending   map[string]*sync.Mutex // by account, held while a message is paced and sent
	limits    Limits
	bucket    *Bucket
	// By message ID, where media retries' answers go while one waits.
	retries map[string]chan *events.MediaRetry
}

func main() {
	data := flag.String("data", os.Getenv("STATE_DIRECTORY"), "state directory")
	mcpAddr := flag.String("mcp", "127.0.0.1:8770", "MCP listen address")
	uiAddr := flag.String("ui", "127.0.0.1:8771", "link page listen address")
	// The Nix module sets these; 0 means no limit.
	var limits Limits
	flag.DurationVar(&limits.MinGap, "min-gap", 0, "least time between sends of an account")
	flag.DurationVar(&limits.MaxGap, "max-gap", 0, "most time between sends of an account, when sent back to back")
	flag.IntVar(&limits.PerMinute, "per-minute", 0, "sends per account per minute")
	flag.IntVar(&limits.PerHour, "per-hour", 0, "sends per account per hour")
	flag.IntVar(&limits.PerDay, "per-day", 0, "sends per account per day")
	flag.IntVar(&limits.NewPerHour, "new-per-hour", 0, "chats that never wrote to the account sent to per hour")
	flag.IntVar(&limits.NewPerDay, "new-per-day", 0, "chats that never wrote to the account sent to per day")
	flag.IntVar(&limits.SameTextChats, "same-text-chats", 0, "chats the same text is sent to per hour")
	flag.DurationVar(&limits.Pause, "rate-limited-pause", 0, "how long an account sends nothing after WhatsApp rate limits it")
	s3 := flag.String("s3", "http://127.0.0.1:9000", "S3 endpoint of the bucket media passes through")
	bucket := Bucket{}
	flag.StringVar(&bucket.name, "bucket", "temp", "bucket media passes through")
	flag.StringVar(&bucket.accessKey, "s3-access-key", "", "S3 access key")
	secretKeyFile := flag.String("s3-secret-key-file", "", "file holding the S3 secret key")
	flag.Parse()

	endpoint, err := url.Parse(*s3)
	if err != nil {
		log.Fatal(err)
	}
	bucket.endpoint = endpoint
	secretKey, err := os.ReadFile(*secretKeyFile)
	if err != nil {
		log.Fatal(err)
	}
	bucket.secretKey = strings.TrimSpace(string(secretKey))

	db, err := sql.Open("sqlite3", "file:"+filepath.Join(*data, "whatsapp.db")+"?_foreign_keys=on&_journal_mode=WAL&_busy_timeout=5000")
	if err != nil {
		log.Fatal(err)
	}
	ctx := context.Background()
	if _, err := db.ExecContext(ctx, schema); err != nil {
		log.Fatal(err)
	}
	container := sqlstore.NewWithDB(db, "sqlite3", waLog.Stdout("store", "INFO", false))
	if err := container.Upgrade(ctx); err != nil {
		log.Fatal(err)
	}
	store.SetOSInfo("Hermes", [3]uint32{1, 0, 0})

	app := &App{db: db, container: container, clients: map[string]*whatsmeow.Client{}, links: map[string]*Link{},
		sending: map[string]*sync.Mutex{}, limits: limits, bucket: &bucket, retries: map[string]chan *events.MediaRetry{}}
	devices, err := container.GetAllDevices(ctx)
	if err != nil {
		log.Fatal(err)
	}
	for _, device := range devices {
		client := app.newClient(device)
		// Keep retrying when the network is not up yet at boot.
		client.InitialAutoReconnect = true
		app.clients[device.ID.User] = client
		if err := client.Connect(); err != nil {
			log.Printf("connect %s: %v", device.ID.User, err)
		}
	}

	go func() { log.Fatal(http.ListenAndServe(*uiAddr, app.ui())) }()
	log.Fatal(http.ListenAndServe(*mcpAddr, app.mcpHandler()))
}

func (a *App) newClient(device *store.Device) *whatsmeow.Client {
	client := whatsmeow.NewClient(device, waLog.Stdout("whatsmeow", "INFO", false))
	client.AddEventHandler(func(evt any) { a.handle(client, evt) })
	return client
}

func (a *App) handle(client *whatsmeow.Client, evt any) {
	ctx := context.Background()
	// Unset until the device is paired.
	if client.Store.ID == nil {
		return
	}
	account := client.Store.ID.User
	switch evt := evt.(type) {
	case *events.Message:
		a.save(ctx, client, evt, true)
	case *events.HistorySync:
		for _, conv := range evt.Data.GetConversations() {
			chat, err := types.ParseJID(conv.GetID())
			if err != nil {
				continue
			}
			if conv.GetName() != "" {
				a.nameChat(ctx, account, chatJID(ctx, client, chat), conv.GetName(), true)
			}
			for _, item := range conv.GetMessages() {
				if msg, err := client.ParseWebMessage(chat, item.GetMessage()); err == nil {
					a.save(ctx, client, msg, false)
				}
			}
		}
	case *events.Connected:
		groups, err := client.GetJoinedGroups(ctx)
		if err != nil {
			log.Printf("groups of %s: %v", account, err)
		}
		for _, group := range groups {
			a.nameChat(ctx, account, group.JID, group.Name, true)
		}
	case *events.MediaRetry:
		a.mu.Lock()
		if answer, ok := a.retries[evt.MessageID]; ok {
			select {
			case answer <- evt:
			default:
			}
		}
		a.mu.Unlock()
	case *events.LoggedOut:
		// whatsmeow has already deleted the device.
		a.mu.Lock()
		delete(a.clients, account)
		a.mu.Unlock()
	}
}

// chatJID is the address a chat is stored and sent under: the phone number when
// WhatsApp gave a LID and the mapping is known.
func chatJID(ctx context.Context, client *whatsmeow.Client, jid types.JID) types.JID {
	jid = jid.ToNonAD()
	if jid.Server == types.HiddenUserServer {
		if pn, err := client.Store.LIDs.GetPNForLID(ctx, jid); err == nil && !pn.IsEmpty() {
			return pn.ToNonAD()
		}
	}
	return jid
}

func (a *App) save(ctx context.Context, client *whatsmeow.Client, msg *events.Message, live bool) {
	text := messageText(msg.Message)
	if text == "" || msg.Info.Chat == types.StatusBroadcastJID {
		return
	}
	if msg.IsEdit {
		text = "[edited] " + text
	}
	account := client.Store.ID.User
	chat := chatJID(ctx, client, msg.Info.Chat)
	sender := chatJID(ctx, client, msg.Info.Sender)
	// The media first: new_messages may return the message as soon as it is stored.
	var err error
	if !msg.IsViewOnce {
		err = a.saveMedia(ctx, account, chat, msg.Info.ID, msg.Info.Chat, msg.Info.Sender, msg.Message)
	}
	if err == nil {
		_, err = a.db.ExecContext(ctx,
			`INSERT INTO messages (account, chat, id, sender, sender_name, from_me, time, text, live)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT DO NOTHING`,
			account, chat.String(), msg.Info.ID, sender.String(), msg.Info.PushName,
			msg.Info.IsFromMe, msg.Info.Timestamp.Unix(), text, live)
	}
	if err != nil {
		log.Printf("save message: %v", err)
	}
	if !msg.Info.IsGroup && !msg.Info.IsFromMe && msg.Info.PushName != "" {
		a.nameChat(ctx, account, chat, msg.Info.PushName, false)
	}
}

func (a *App) nameChat(ctx context.Context, account string, jid types.JID, name string, overwrite bool) {
	query := `INSERT INTO chats (account, jid, name) VALUES (?, ?, ?) ON CONFLICT DO NOTHING`
	if overwrite {
		query = `INSERT INTO chats (account, jid, name) VALUES (?, ?, ?) ON CONFLICT DO UPDATE SET name = excluded.name`
	}
	if _, err := a.db.ExecContext(ctx, query, account, jid.String(), name); err != nil {
		log.Printf("name chat: %v", err)
	}
}

func messageText(m *waE2E.Message) string {
	media := func(kind, caption string) string {
		return strings.TrimSpace("[" + kind + "] " + caption)
	}
	switch {
	case m == nil:
		return ""
	case m.GetConversation() != "":
		return m.GetConversation()
	case m.GetExtendedTextMessage() != nil:
		return m.GetExtendedTextMessage().GetText()
	case m.GetImageMessage() != nil:
		return media("image", m.GetImageMessage().GetCaption())
	case m.GetVideoMessage() != nil:
		return media("video", m.GetVideoMessage().GetCaption())
	case m.GetAudioMessage() != nil:
		if m.GetAudioMessage().GetPTT() {
			return "[voice note]"
		}
		return "[audio]"
	case m.GetDocumentMessage() != nil:
		return media("document "+m.GetDocumentMessage().GetFileName(), m.GetDocumentMessage().GetCaption())
	case m.GetStickerMessage() != nil:
		return "[sticker]"
	case m.GetLocationMessage() != nil:
		return fmt.Sprintf("[location %f,%f]", m.GetLocationMessage().GetDegreesLatitude(), m.GetLocationMessage().GetDegreesLongitude())
	case m.GetContactMessage() != nil:
		return "[contact " + m.GetContactMessage().GetDisplayName() + "]"
	}
	return ""
}

// client picks the account to act as; it may be omitted while only one is linked.
func (a *App) client(account string) (*whatsmeow.Client, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if account == "" && len(a.clients) == 1 {
		for _, client := range a.clients {
			return client, nil
		}
	}
	if client, ok := a.clients[strings.TrimPrefix(account, "+")]; ok {
		return client, nil
	}
	accounts := make([]string, 0, len(a.clients))
	for account := range a.clients {
		accounts = append(accounts, account)
	}
	sort.Strings(accounts)
	if len(accounts) == 0 {
		return nil, errors.New("no WhatsApp account is linked")
	}
	return nil, fmt.Errorf("pass account, one of: %s", strings.Join(accounts, ", "))
}

var phoneChars = regexp.MustCompile(`[\s()+-]`)

// parseChat accepts a JID or a phone number with country code.
func parseChat(chat string) (types.JID, error) {
	if strings.Contains(chat, "@") {
		return types.ParseJID(chat)
	}
	number := phoneChars.ReplaceAllString(chat, "")
	if number == "" || strings.Trim(number, "0123456789") != "" {
		return types.JID{}, fmt.Errorf("chat %q is neither a JID nor a phone number", chat)
	}
	return types.NewJID(number, types.DefaultUserServer), nil
}

func formatTime(unix int64) string {
	return time.Unix(unix, 0).Format(time.RFC3339)
}
