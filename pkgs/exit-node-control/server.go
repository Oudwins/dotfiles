package main

import (
	"context"
	"embed"
	"encoding/json"
	"io/fs"
	"mime"
	"net/http"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

//go:embed web/*
var webFiles embed.FS

type setIn struct {
	Node string `json:"node" jsonschema:"name from list_exit_nodes; empty string to stop using an exit node"`
}

func (c *controller) handler(publicURL string) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/state", func(w http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), 20*time.Second)
		defer cancel()
		result, err := c.state(ctx)
		reply(w, result, err)
	})
	mux.HandleFunc("POST /api/exit-node", func(w http.ResponseWriter, r *http.Request) {
		var in setIn
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1024)).Decode(&in); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": `Expected {"node": "<name>"}.`})
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), 20*time.Second)
		defer cancel()
		result, err := c.use(ctx, in.Node)
		reply(w, result, err)
	})
	mux.Handle("/mcp", c.mcpHandler())
	files, _ := fs.Sub(webFiles, "web")
	mux.Handle("/", http.FileServerFS(files))
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Content-Security-Policy", "default-src 'self'; frame-ancestors 'self'")
		if r.Method == http.MethodPost {
			origin := r.Header.Get("Origin")
			if (origin != "" && origin != publicURL) || r.Header.Get("Sec-Fetch-Site") == "cross-site" {
				writeJSON(w, http.StatusForbidden, map[string]string{"error": "Cross-origin requests are not allowed."})
				return
			}
			if mediaType, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type")); mediaType != "application/json" {
				writeJSON(w, http.StatusUnsupportedMediaType, map[string]string{"error": "Expected application/json."})
				return
			}
		}
		mux.ServeHTTP(w, r)
	})
}

func (c *controller) mcpHandler() http.Handler {
	server := mcp.NewServer(&mcp.Implementation{Name: "exit-node", Version: "0.1.0"}, nil)
	mcp.AddTool(server, &mcp.Tool{
		Name: "list_exit_nodes",
		Description: "Where web traffic currently exits (search, page extraction, the browser and shell commands), " +
			"and the tailnet nodes it can exit through instead. Nodes are the user's own devices and servers, so the " +
			"one the user is with or nearest to gives search results for where they are.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, state, error) {
		result, err := c.state(ctx)
		return nil, result, err
	})
	mcp.AddTool(server, &mcp.Tool{
		Name: "set_exit_node",
		Description: "Send web traffic out through another tailnet node, so sites see that node's location. " +
			"If the node goes offline, traffic switches back to direct and list_exit_nodes reports a fallback.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in setIn) (*mcp.CallToolResult, state, error) {
		result, err := c.use(ctx, in.Node)
		return nil, result, err
	})
	return mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server { return server }, &mcp.StreamableHTTPOptions{Stateless: true})
}

func reply(w http.ResponseWriter, result state, err error) {
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, result)
}

func writeJSON(w http.ResponseWriter, status int, data any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(data)
}
