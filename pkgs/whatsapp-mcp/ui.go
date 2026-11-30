package main

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"html/template"
	"log"
	"net/http"

	"github.com/skip2/go-qrcode"
	"go.mau.fi/whatsmeow"
)

// Link is one attempt to link a new device, shown on its own page.
type Link struct {
	QR     template.URL // PNG data URL of the current code
	Linked string       // the account, once linked
	Error  string
}

var page = template.Must(template.New("page").Parse(`<!doctype html>
<html><head><meta charset="utf-8"><title>WhatsApp accounts</title>
{{if .Link}}{{if not (or .Link.Linked .Link.Error)}}<meta http-equiv="refresh" content="2">{{end}}{{end}}
<style>body{font-family:system-ui,sans-serif;max-width:40rem;margin:2rem auto;padding:0 1rem}
td{padding:.3rem 1rem .3rem 0}form{display:inline}</style></head><body>
{{with .Link}}
	<h1>Link a device</h1>
	{{if .Linked}}<p>Linked +{{.Linked}}.</p><p><a href="/">Back</a></p>
	{{else if .Error}}<p>Linking failed: {{.Error}}</p><p><a href="/">Back</a></p>
	{{else if .QR}}<p>On your phone open WhatsApp → Linked devices → Link a device, and scan:</p><img src="{{.QR}}" alt="QR code">
	{{else}}<p>Waiting for a code…</p>{{end}}
{{else}}
	<h1>WhatsApp accounts</h1>
	<table>{{range .Accounts}}<tr><td>+{{.Account}}</td><td>{{.Name}}</td>
		<td>{{if .Connected}}connected{{else}}disconnected{{end}}</td>
		<td><form method="post" action="/unlink"><input type="hidden" name="account" value="{{.Account}}">
		<button onclick="return confirm('Unlink +{{.Account}}?')">Unlink</button></form></td></tr>
	{{else}}<tr><td>No account linked yet.</td></tr>{{end}}</table>
	<form method="post" action="/link"><button>Link a device</button></form>
{{end}}
</body></html>`))

func (a *App) ui() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		render(w, map[string]any{"Accounts": a.accounts()})
	})
	mux.HandleFunc("POST /link", func(w http.ResponseWriter, r *http.Request) {
		id := rand.Text()
		link := &Link{}
		a.mu.Lock()
		a.links[id] = link
		a.mu.Unlock()
		go a.pair(link)
		http.Redirect(w, r, "/link/"+id, http.StatusSeeOther)
	})
	mux.HandleFunc("GET /link/{id}", func(w http.ResponseWriter, r *http.Request) {
		a.mu.Lock()
		link, ok := a.links[r.PathValue("id")]
		var current Link
		if ok {
			current = *link
		}
		a.mu.Unlock()
		if !ok {
			http.NotFound(w, r)
			return
		}
		render(w, map[string]any{"Link": current})
	})
	mux.HandleFunc("POST /unlink", func(w http.ResponseWriter, r *http.Request) {
		client, err := a.client(r.FormValue("account"))
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		// Logout clears the device's ID.
		account := client.Store.ID.User
		if err := client.Logout(r.Context()); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		a.mu.Lock()
		delete(a.clients, account)
		a.mu.Unlock()
		http.Redirect(w, r, "/", http.StatusSeeOther)
	})
	return http.NewCrossOriginProtection().Handler(mux)
}

func render(w http.ResponseWriter, data map[string]any) {
	if err := page.Execute(w, data); err != nil {
		log.Printf("render: %v", err)
	}
}

// pair links a new device by QR code; the channel ends once it succeeds, fails or runs out of codes.
func (a *App) pair(link *Link) {
	update := func(change func()) {
		a.mu.Lock()
		change()
		a.mu.Unlock()
	}
	client := a.newClient(a.container.NewDevice())
	codes, err := client.GetQRChannel(context.Background())
	if err == nil {
		err = client.Connect()
	}
	if err != nil {
		update(func() { link.Error = err.Error() })
		return
	}
	linked := false
	for item := range codes {
		switch {
		case item.Event == "code":
			png, err := qrcode.Encode(item.Code, qrcode.Medium, 320)
			if err != nil {
				update(func() { link.Error = err.Error() })
				continue
			}
			update(func() { link.QR = template.URL("data:image/png;base64," + base64.StdEncoding.EncodeToString(png)) })
		case item.Event == whatsmeow.QRChannelSuccess.Event:
			linked = true
			account := client.Store.ID.User
			update(func() {
				a.clients[account] = client
				link.Linked = account
			})
		default:
			update(func() {
				link.Error = item.Event
				if item.Error != nil {
					link.Error += ": " + item.Error.Error()
				}
			})
		}
	}
	if !linked {
		client.Disconnect()
	}
}
