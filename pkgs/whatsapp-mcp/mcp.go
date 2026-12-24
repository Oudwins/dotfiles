package main

import (
	"cmp"
	"context"
	"database/sql"
	"errors"
	"net/http"
	"slices"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"google.golang.org/protobuf/proto"
)

type Message struct {
	Seq        int64  `json:"seq"`
	Account    string `json:"account"`
	Chat       string `json:"chat"`
	ChatName   string `json:"chat_name"`
	ID         string `json:"id"`
	Sender     string `json:"sender"`
	SenderName string `json:"sender_name"`
	FromMe     bool   `json:"from_me"`
	Time       string `json:"time"`
	Text       string `json:"text"`
	Media      string `json:"media,omitempty" jsonschema:"kind of media attached: image, sticker, video, audio or voice; get_media fetches it"`
}

const messageColumns = `m.seq, m.account, m.chat, COALESCE(c.name, ''), m.id, m.sender, m.sender_name, m.from_me, m.time, m.text,
	COALESCE(md.kind, '')
	FROM messages m LEFT JOIN chats c ON c.account = m.account AND c.jid = m.chat
	LEFT JOIN media md ON md.account = m.account AND md.chat = m.chat AND md.id = m.id`

func scanMessages(rows *sql.Rows, err error) ([]Message, error) {
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	messages := []Message{}
	for rows.Next() {
		var m Message
		var unix int64
		if err := rows.Scan(&m.Seq, &m.Account, &m.Chat, &m.ChatName, &m.ID, &m.Sender, &m.SenderName, &m.FromMe, &unix, &m.Text, &m.Media); err != nil {
			return nil, err
		}
		m.Time = formatTime(unix)
		messages = append(messages, m)
	}
	return messages, rows.Err()
}

type Account struct {
	Account   string `json:"account"`
	Name      string `json:"name"`
	Connected bool   `json:"connected"`
}

type ListAccountsOut struct {
	Accounts []Account `json:"accounts"`
}

type ListChatsIn struct {
	Account string `json:"account,omitempty" jsonschema:"only chats of this linked account"`
	Query   string `json:"query,omitempty" jsonschema:"filter by name or JID"`
	Limit   int    `json:"limit,omitempty" jsonschema:"default 30"`
}

type Chat struct {
	Account     string `json:"account"`
	Chat        string `json:"chat"`
	Name        string `json:"name"`
	LastTime    string `json:"last_time"`
	LastMessage string `json:"last_message"`
}

type ListChatsOut struct {
	Chats []Chat `json:"chats"`
}

type ReadMessagesIn struct {
	Chat    string `json:"chat" jsonschema:"chat JID or phone number with country code"`
	Account string `json:"account,omitempty" jsonschema:"linked account; may be omitted while only one is linked"`
	Before  string `json:"before,omitempty" jsonschema:"RFC 3339 time; only messages sent before it, to page back"`
	Limit   int    `json:"limit,omitempty" jsonschema:"default 30"`
}

type MessagesOut struct {
	Messages []Message `json:"messages"`
}

type NewMessagesIn struct {
	After   *int64 `json:"after,omitempty" jsonschema:"cursor from an earlier call; omit to get the current cursor"`
	Account string `json:"account,omitempty" jsonschema:"only messages to this linked account"`
	Chat    string `json:"chat,omitempty" jsonschema:"only messages in this chat (JID or phone number)"`
}

type NewMessagesOut struct {
	Messages []Message `json:"messages"`
	Cursor   int64     `json:"cursor"`
}

type SendMessageIn struct {
	Chat    string `json:"chat" jsonschema:"chat JID or phone number with country code"`
	Text    string `json:"text,omitempty" jsonschema:"the message, or the caption of an image or video"`
	Media   string `json:"media,omitempty" jsonschema:"file to send: s3:<key> in the temp bucket, an https:// URL, or message:<seq> for the media of a stored message"`
	As      string `json:"as,omitempty" jsonschema:"what to send media as: image, sticker, video, audio or voice (a voice note); defaults to the kind of a message:<seq>"`
	Account string `json:"account,omitempty" jsonschema:"linked account to send from; may be omitted while only one is linked"`
}

type GetMediaIn struct {
	Seq int64 `json:"seq" jsonschema:"seq of a message with media"`
}

type GetMediaOut struct {
	Key  string `json:"key" jsonschema:"key of the file in the temp bucket"`
	Kind string `json:"kind"`
	Mime string `json:"mime"`
}

type SendMessageOut struct {
	ID   string `json:"id"`
	Chat string `json:"chat"`
	Time string `json:"time"`
}

func limit(n int) int {
	if n <= 0 {
		return 30
	}
	return n
}

func (a *App) mcpHandler() http.Handler {
	server := mcp.NewServer(&mcp.Implementation{Name: "whatsapp", Version: "0.1.0"}, nil)

	mcp.AddTool(server, &mcp.Tool{Name: "list_accounts", Description: "Linked WhatsApp accounts."},
		func(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, ListAccountsOut, error) {
			return nil, ListAccountsOut{Accounts: a.accounts()}, nil
		})

	mcp.AddTool(server, &mcp.Tool{Name: "list_chats", Description: "Chats with stored messages, most recently active first."},
		func(ctx context.Context, _ *mcp.CallToolRequest, in ListChatsIn) (*mcp.CallToolResult, ListChatsOut, error) {
			// SQLite takes the bare columns from the row holding MAX(time).
			rows, err := a.db.QueryContext(ctx, `
				SELECT m.account, m.chat, COALESCE(c.name, ''), MAX(m.time), m.text
				FROM messages m LEFT JOIN chats c ON c.account = m.account AND c.jid = m.chat
				WHERE (?1 = '' OR m.account = ?1)
				AND (?2 = '' OR c.name LIKE '%' || ?2 || '%' OR m.chat LIKE '%' || ?2 || '%')
				GROUP BY m.account, m.chat ORDER BY MAX(m.time) DESC LIMIT ?3`,
				in.Account, in.Query, limit(in.Limit))
			if err != nil {
				return nil, ListChatsOut{}, err
			}
			defer rows.Close()
			out := ListChatsOut{Chats: []Chat{}}
			for rows.Next() {
				var chat Chat
				var unix int64
				if err := rows.Scan(&chat.Account, &chat.Chat, &chat.Name, &unix, &chat.LastMessage); err != nil {
					return nil, out, err
				}
				chat.LastTime = formatTime(unix)
				out.Chats = append(out.Chats, chat)
			}
			return nil, out, rows.Err()
		})

	mcp.AddTool(server, &mcp.Tool{Name: "read_messages", Description: "Latest messages of a chat, oldest first."},
		func(ctx context.Context, _ *mcp.CallToolRequest, in ReadMessagesIn) (*mcp.CallToolResult, MessagesOut, error) {
			client, err := a.client(in.Account)
			if err != nil {
				return nil, MessagesOut{}, err
			}
			chat, err := parseChat(in.Chat)
			if err != nil {
				return nil, MessagesOut{}, err
			}
			before := time.Now().Add(time.Hour)
			if in.Before != "" {
				if before, err = time.Parse(time.RFC3339, in.Before); err != nil {
					return nil, MessagesOut{}, err
				}
			}
			messages, err := scanMessages(a.db.QueryContext(ctx, `SELECT `+messageColumns+`
				WHERE m.account = ? AND m.chat = ? AND m.time < ? ORDER BY m.time DESC, m.seq DESC LIMIT ?`,
				client.Store.ID.User, chatJID(ctx, client, chat).String(), before.Unix(), limit(in.Limit)))
			slices.Reverse(messages)
			return nil, MessagesOut{Messages: messages}, err
		})

	mcp.AddTool(server, &mcp.Tool{
		Name: "new_messages",
		Description: "Messages received from others after the cursor `after`, oldest first. " +
			"Without `after` it returns no messages, only the current cursor.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in NewMessagesIn) (*mcp.CallToolResult, NewMessagesOut, error) {
		out := NewMessagesOut{Messages: []Message{}}
		if in.After == nil {
			err := a.db.QueryRowContext(ctx, `SELECT COALESCE(MAX(seq), 0) FROM messages`).Scan(&out.Cursor)
			return nil, out, err
		}
		out.Cursor = *in.After
		chat := ""
		if in.Chat != "" {
			jid, err := parseChat(in.Chat)
			if err != nil {
				return nil, out, err
			}
			if client, err := a.client(in.Account); err == nil {
				jid = chatJID(ctx, client, jid)
			}
			chat = jid.String()
		}
		messages, err := scanMessages(a.db.QueryContext(ctx, `SELECT `+messageColumns+`
			WHERE m.seq > ?1 AND m.live = 1 AND m.from_me = 0
			AND (?2 = '' OR m.account = ?2) AND (?3 = '' OR m.chat = ?3)
			ORDER BY m.seq LIMIT 100`,
			*in.After, in.Account, chat))
		if err != nil {
			return nil, out, err
		}
		out.Messages = messages
		if len(messages) > 0 {
			out.Cursor = messages[len(messages)-1].Seq
		}
		return nil, out, nil
	})

	mcp.AddTool(server, &mcp.Tool{
		Name: "get_media",
		Description: "Put a message's image, sticker, video or audio in the temp bucket and return its key there. " +
			"It is downloaded from WhatsApp on the first call; media WhatsApp no longer has is asked of the phone again, which can take a minute.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in GetMediaIn) (*mcp.CallToolResult, GetMediaOut, error) {
		out, err := a.getMedia(ctx, in.Seq)
		return nil, out, err
	})

	mcp.AddTool(server, &mcp.Tool{
		Name: "send_message",
		Description: "Send a text, image, sticker, video, audio or voice note message to any chat. " +
			"Media is converted so WhatsApp plays it, from any format ffmpeg reads. " + a.limits.describe(),
	},
		func(ctx context.Context, _ *mcp.CallToolRequest, in SendMessageIn) (*mcp.CallToolResult, SendMessageOut, error) {
			client, err := a.client(in.Account)
			if err != nil {
				return nil, SendMessageOut{}, err
			}
			chat, err := parseChat(in.Chat)
			if err != nil {
				return nil, SendMessageOut{}, err
			}
			chat = chatJID(ctx, client, chat)
			account := client.Store.ID.User
			msg := &waE2E.Message{Conversation: proto.String(in.Text)}
			var hash []byte
			if in.Media != "" {
				if msg, err = a.mediaMessage(ctx, client, in); err != nil {
					return nil, SendMessageOut{}, err
				}
				_, media := mediaOf(msg)
				hash = part(media).GetFileSHA256()
			} else if in.Text == "" {
				return nil, SendMessageOut{}, errors.New("pass text, media or both")
			}
			text := messageText(msg)
			unlock, cold, err := a.pace(ctx, account, chat, text, hash)
			if err != nil {
				return nil, SendMessageOut{}, err
			}
			defer unlock()
			resp, err := client.SendMessage(ctx, chat, msg)
			if err != nil {
				return nil, SendMessageOut{}, a.pauseIfRateLimited(ctx, account, err)
			}
			// The media first, as in save. What it was sent to and as may be LIDs; a media retry needs them.
			err = a.saveMedia(ctx, account, chat, resp.ID, cmp.Or(resp.Chat, chat), cmp.Or(resp.Sender, client.Store.ID.ToNonAD()), msg)
			if err == nil {
				_, err = a.db.ExecContext(ctx,
					`INSERT INTO messages (account, chat, id, sender, sender_name, from_me, time, text, live)
					VALUES (?, ?, ?, ?, '', 1, ?, ?, 1) ON CONFLICT DO NOTHING`,
					account, chat.String(), resp.ID, client.Store.ID.ToNonAD().String(), resp.Timestamp.Unix(), text)
			}
			if err == nil {
				_, err = a.db.ExecContext(ctx, `INSERT INTO sent (account, chat, id, cold) VALUES (?, ?, ?, ?)`,
					account, chat.String(), resp.ID, cold)
			}
			return nil, SendMessageOut{ID: resp.ID, Chat: chat.String(), Time: resp.Timestamp.Format(time.RFC3339)}, err
		})

	return mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server { return server }, &mcp.StreamableHTTPOptions{Stateless: true})
}

func (a *App) accounts() []Account {
	a.mu.Lock()
	defer a.mu.Unlock()
	accounts := []Account{}
	for account, client := range a.clients {
		accounts = append(accounts, Account{Account: account, Name: client.Store.PushName, Connected: client.IsConnected()})
	}
	slices.SortFunc(accounts, func(x, y Account) int { return cmp.Compare(x.Account, y.Account) })
	return accounts
}
