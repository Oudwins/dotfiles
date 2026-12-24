package main

import (
	"cmp"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waMmsRetry"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

// Largest file sent or fetched.
const maxMedia = 100 << 20

// mediaOf is a message's kind of media and a message holding only it; "" when
// it has none of the kinds this server handles.
func mediaOf(m *waE2E.Message) (string, *waE2E.Message) {
	switch {
	// View-once media is for the recipient to see once, not to keep.
	case m.GetImageMessage().GetViewOnce() || m.GetVideoMessage().GetViewOnce() || m.GetAudioMessage().GetViewOnce():
		return "", nil
	case m.GetImageMessage() != nil:
		return "image", &waE2E.Message{ImageMessage: m.GetImageMessage()}
	case m.GetStickerMessage() != nil:
		return "sticker", &waE2E.Message{StickerMessage: m.GetStickerMessage()}
	case m.GetVideoMessage() != nil:
		return "video", &waE2E.Message{VideoMessage: m.GetVideoMessage()}
	case m.GetAudioMessage().GetPTT():
		return "voice", &waE2E.Message{AudioMessage: m.GetAudioMessage()}
	case m.GetAudioMessage() != nil:
		return "audio", &waE2E.Message{AudioMessage: m.GetAudioMessage()}
	}
	return "", nil
}

type mediaPart interface {
	whatsmeow.DownloadableMessage
	GetMimetype() string
}

// part is the media of a message mediaOf returned.
func part(m *waE2E.Message) mediaPart {
	switch {
	case m.ImageMessage != nil:
		return m.ImageMessage
	case m.StickerMessage != nil:
		return m.StickerMessage
	case m.VideoMessage != nil:
		return m.VideoMessage
	}
	return m.AudioMessage
}

func setDirectPath(m *waE2E.Message, path string) {
	switch {
	case m.ImageMessage != nil:
		m.ImageMessage.DirectPath = &path
	case m.StickerMessage != nil:
		m.StickerMessage.DirectPath = &path
	case m.VideoMessage != nil:
		m.VideoMessage.DirectPath = &path
	case m.AudioMessage != nil:
		m.AudioMessage.DirectPath = &path
	}
}

// saveMedia keeps what downloading a message's media takes. rawChat and
// rawSender are the JIDs as WhatsApp gave them, which asking the phone to
// upload expired media again needs.
func (a *App) saveMedia(ctx context.Context, account string, chat types.JID, id string, rawChat, rawSender types.JID, m *waE2E.Message) error {
	kind, media := mediaOf(m)
	if kind == "" {
		return nil
	}
	data, err := proto.Marshal(media)
	if err != nil {
		return err
	}
	_, err = a.db.ExecContext(ctx,
		`INSERT INTO media (account, chat, id, kind, message, hash, raw_chat, raw_sender)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT DO NOTHING`,
		account, chat.String(), id, kind, data, part(media).GetFileSHA256(), rawChat.String(), rawSender.String())
	return err
}

type storedMedia struct {
	account, chat, id, kind string
	fromMe                  bool
	message                 *waE2E.Message
	rawChat, rawSender      types.JID
}

func (a *App) storedMedia(ctx context.Context, seq int64) (*storedMedia, error) {
	s := &storedMedia{message: &waE2E.Message{}}
	var data []byte
	var rawChat, rawSender string
	err := a.db.QueryRowContext(ctx, `SELECT m.account, m.chat, m.id, m.from_me, md.kind, md.message, md.raw_chat, md.raw_sender
		FROM messages m JOIN media md ON md.account = m.account AND md.chat = m.chat AND md.id = m.id WHERE m.seq = ?`, seq).
		Scan(&s.account, &s.chat, &s.id, &s.fromMe, &s.kind, &data, &rawChat, &rawSender)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, fmt.Errorf("message %d has no media", seq)
	}
	if err != nil {
		return nil, err
	}
	if s.rawChat, err = types.ParseJID(rawChat); err != nil {
		return nil, err
	}
	if s.rawSender, err = types.ParseJID(rawSender); err != nil {
		return nil, err
	}
	return s, proto.Unmarshal(data, s.message)
}

// download fetches stored media from WhatsApp. When WhatsApp's copy has
// expired, it asks the phone that sent or received it to upload it again.
func (a *App) download(ctx context.Context, s *storedMedia) ([]byte, error) {
	client, err := a.client(s.account)
	if err != nil {
		return nil, err
	}
	data, err := client.Download(ctx, part(s.message))
	if errors.Is(err, whatsmeow.ErrMediaDownloadFailedWith403) || errors.Is(err, whatsmeow.ErrMediaDownloadFailedWith404) ||
		errors.Is(err, whatsmeow.ErrMediaDownloadFailedWith410) {
		if err = a.reupload(ctx, client, s); err == nil {
			data, err = client.Download(ctx, part(s.message))
		}
	}
	return data, err
}

func (a *App) reupload(ctx context.Context, client *whatsmeow.Client, s *storedMedia) error {
	key := part(s.message).GetMediaKey()
	answer := make(chan *events.MediaRetry, 1)
	a.mu.Lock()
	a.retries[s.id] = answer
	a.mu.Unlock()
	defer func() {
		a.mu.Lock()
		delete(a.retries, s.id)
		a.mu.Unlock()
	}()
	info := &types.MessageInfo{ID: s.id, MessageSource: types.MessageSource{
		Chat: s.rawChat, Sender: s.rawSender, IsFromMe: s.fromMe, IsGroup: s.rawChat.Server == types.GroupServer,
	}}
	if err := client.SendMediaRetryReceipt(ctx, info, key); err != nil {
		return err
	}
	var evt *events.MediaRetry
	select {
	case evt = <-answer:
	case <-time.After(time.Minute):
		return errors.New("WhatsApp's copy of the media has expired and the phone did not upload it again within a minute; it may be offline")
	case <-ctx.Done():
		return ctx.Err()
	}
	notification, err := whatsmeow.DecryptMediaRetryNotification(evt, key)
	if err != nil {
		return err
	}
	if notification.GetResult() != waMmsRetry.MediaRetryNotification_SUCCESS {
		return fmt.Errorf("the phone could not upload the expired media again: %s", notification.GetResult())
	}
	setDirectPath(s.message, notification.GetDirectPath())
	data, err := proto.Marshal(s.message)
	if err != nil {
		return err
	}
	_, err = a.db.ExecContext(ctx, `UPDATE media SET message = ? WHERE account = ? AND chat = ? AND id = ?`,
		data, s.account, s.chat, s.id)
	return err
}

// getMedia puts a message's media in the bucket, downloading it only when it
// isn't there already, and returns its key.
func (a *App) getMedia(ctx context.Context, seq int64) (GetMediaOut, error) {
	s, err := a.storedMedia(ctx, seq)
	if err != nil {
		return GetMediaOut{}, err
	}
	mimetype := part(s.message).GetMimetype()
	out := GetMediaOut{Key: fmt.Sprintf("whatsapp/%s/%d%s", s.account, seq, extension(mimetype)), Kind: s.kind, Mime: mimetype}
	if ok, err := a.bucket.Exists(ctx, out.Key); err != nil || ok {
		return out, err
	}
	data, err := a.download(ctx, s)
	if err != nil {
		return out, err
	}
	return out, a.bucket.Put(ctx, out.Key, mimetype, data)
}

func extension(mimetype string) string {
	base, _, _ := strings.Cut(mimetype, ";")
	return map[string]string{
		"image/jpeg": ".jpg",
		"image/png":  ".png",
		"image/webp": ".webp",
		"video/mp4":  ".mp4",
		"audio/ogg":  ".ogg",
		"audio/mpeg": ".mp3",
		"audio/mp4":  ".m4a",
		"audio/aac":  ".aac",
	}[strings.TrimSpace(base)]
}

// What ffmpeg turns each kind into, so every WhatsApp client plays it.
var formats = map[string]struct {
	args             []string
	ext, mime        string
	upload           whatsmeow.MediaType
	caption, preview bool
}{
	"image": {[]string{"-frames:v", "1", "-q:v", "3"}, ".jpg", "image/jpeg", whatsmeow.MediaImage, true, true},
	"sticker": {[]string{"-frames:v", "1", "-c:v", "libwebp", "-vf",
		"format=rgba,scale=512:512:force_original_aspect_ratio=decrease,pad=512:512:-1:-1:color=0x00000000"},
		".webp", "image/webp", whatsmeow.MediaImage, false, false},
	"video": {[]string{"-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
		"-c:a", "aac", "-movflags", "+faststart"}, ".mp4", "video/mp4", whatsmeow.MediaVideo, true, true},
	"audio": {[]string{"-vn", "-c:a", "libopus", "-b:a", "64k"}, ".ogg", "audio/ogg; codecs=opus", whatsmeow.MediaAudio, false, false},
	// Voice notes play only as mono Ogg Opus.
	"voice": {[]string{"-vn", "-ac", "1", "-c:a", "libopus", "-b:a", "32k"}, ".ogg", "audio/ogg; codecs=opus", whatsmeow.MediaAudio, false, false},
}

// sendable is media converted for WhatsApp, with what its message describes it by.
type sendable struct {
	data                   []byte
	seconds, width, height uint32
	thumbnail              []byte
}

func convert(ctx context.Context, kind string, input []byte) (sendable, error) {
	format := formats[kind]
	dir, err := os.MkdirTemp("", "media")
	if err != nil {
		return sendable{}, err
	}
	defer os.RemoveAll(dir)
	in, out := filepath.Join(dir, "in"), filepath.Join(dir, "out"+format.ext)
	if err := os.WriteFile(in, input, 0o600); err != nil {
		return sendable{}, err
	}
	// bitexact keeps the output of the same input the same, for the same-message limit.
	args := append(append([]string{"-v", "error", "-i", in}, format.args...), "-fflags", "+bitexact", out)
	if _, err := run(ctx, "ffmpeg", args...); err != nil {
		return sendable{}, err
	}
	var s sendable
	if s.data, err = os.ReadFile(out); err != nil {
		return s, err
	}
	probed, err := run(ctx, "ffprobe", "-v", "error", "-show_entries", "stream=width,height:format=duration", "-of", "json", out)
	if err != nil {
		return s, err
	}
	var probe struct {
		Streams []struct{ Width, Height uint32 }
		Format  struct{ Duration string }
	}
	if err := json.Unmarshal(probed, &probe); err != nil {
		return s, err
	}
	for _, stream := range probe.Streams {
		if stream.Width > 0 {
			s.width, s.height = stream.Width, stream.Height
			break
		}
	}
	if seconds, err := strconv.ParseFloat(probe.Format.Duration, 64); err == nil {
		s.seconds = uint32(math.Round(seconds))
	}
	if format.preview {
		thumbnail := filepath.Join(dir, "thumbnail.jpg")
		if _, err := run(ctx, "ffmpeg", "-v", "error", "-i", out, "-frames:v", "1",
			"-vf", "scale=96:96:force_original_aspect_ratio=decrease", "-q:v", "5", thumbnail); err != nil {
			return s, err
		}
		if s.thumbnail, err = os.ReadFile(thumbnail); err != nil {
			return s, err
		}
	}
	return s, nil
}

func run(ctx context.Context, name string, args ...string) ([]byte, error) {
	out, err := exec.CommandContext(ctx, name, args...).Output()
	if exitErr, ok := err.(*exec.ExitError); ok {
		return nil, fmt.Errorf("%s: %v: %s", name, err, strings.TrimSpace(string(exitErr.Stderr)))
	}
	return out, err
}

// mediaMessage reads send_message's media, converts it and uploads it to
// WhatsApp, and returns the message that sends it.
func (a *App) mediaMessage(ctx context.Context, client *whatsmeow.Client, in SendMessageIn) (*waE2E.Message, error) {
	var input []byte
	var err error
	as := in.As
	switch source := in.Media; {
	case strings.HasPrefix(source, "s3:"):
		input, err = a.bucket.Get(ctx, strings.TrimPrefix(source, "s3:"), maxMedia)
	case strings.HasPrefix(source, "https://"):
		input, err = fetch(ctx, source)
	case strings.HasPrefix(source, "message:"):
		seq, parseErr := strconv.ParseInt(strings.TrimPrefix(source, "message:"), 10, 64)
		if parseErr != nil {
			return nil, fmt.Errorf("media %q: message: takes a message's seq", source)
		}
		// Through the bucket, which may still have it after WhatsApp's copy expired.
		var media GetMediaOut
		if media, err = a.getMedia(ctx, seq); err == nil {
			input, err = a.bucket.Get(ctx, media.Key, maxMedia)
			as = cmp.Or(as, media.Kind)
		}
	default:
		return nil, fmt.Errorf("media %q is neither s3:<key>, an https:// URL nor message:<seq>", source)
	}
	if err != nil {
		return nil, err
	}
	format, ok := formats[as]
	if !ok {
		return nil, fmt.Errorf("as must be image, sticker, video, audio or voice, not %q", as)
	}
	if in.Text != "" && !format.caption {
		return nil, fmt.Errorf("a %s takes no caption; send the text in its own message", as)
	}
	media, err := convert(ctx, as, input)
	if err != nil {
		return nil, err
	}
	up, err := client.Upload(ctx, media.data, format.upload)
	if err != nil {
		return nil, err
	}
	var caption *string
	if in.Text != "" {
		caption = proto.String(in.Text)
	}
	url, path, length, mime := proto.String(up.URL), proto.String(up.DirectPath), proto.Uint64(up.FileLength), proto.String(format.mime)
	width, height := proto.Uint32(media.width), proto.Uint32(media.height)
	switch as {
	case "image":
		return &waE2E.Message{ImageMessage: &waE2E.ImageMessage{URL: url, DirectPath: path, MediaKey: up.MediaKey,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: length, Mimetype: mime,
			Caption: caption, Width: width, Height: height, JPEGThumbnail: media.thumbnail}}, nil
	case "sticker":
		return &waE2E.Message{StickerMessage: &waE2E.StickerMessage{URL: url, DirectPath: path, MediaKey: up.MediaKey,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: length, Mimetype: mime,
			Width: width, Height: height}}, nil
	case "video":
		return &waE2E.Message{VideoMessage: &waE2E.VideoMessage{URL: url, DirectPath: path, MediaKey: up.MediaKey,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: length, Mimetype: mime,
			Caption: caption, Seconds: proto.Uint32(media.seconds), Width: width, Height: height,
			JPEGThumbnail: media.thumbnail, StreamingSidecar: up.StreamingSidecar}}, nil
	}
	return &waE2E.Message{AudioMessage: &waE2E.AudioMessage{URL: url, DirectPath: path, MediaKey: up.MediaKey,
		FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: length, Mimetype: mime,
		Seconds: proto.Uint32(media.seconds), PTT: proto.Bool(as == "voice"), StreamingSidecar: up.StreamingSidecar}}, nil
}

func fetch(ctx context.Context, url string) ([]byte, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("get %s: %s", url, response.Status)
	}
	return readAtMost(response.Body, maxMedia)
}

func readAtMost(r io.Reader, max int64) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, max+1))
	if err == nil && int64(len(data)) > max {
		return nil, fmt.Errorf("the file is larger than %d MB", max>>20)
	}
	return data, err
}
