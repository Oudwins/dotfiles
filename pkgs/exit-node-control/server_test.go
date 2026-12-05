package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestHandler(t *testing.T) {
	server := httptest.NewServer((&controller{tailnet: newFake()}).handler("https://exitnode.example"))
	defer server.Close()
	post := func(path, origin, body string) (*http.Response, string) {
		request, _ := http.NewRequest(http.MethodPost, server.URL+path, strings.NewReader(body))
		request.Header.Set("Content-Type", "application/json")
		request.Header.Set("Accept", "application/json, text/event-stream")
		if origin != "" {
			request.Header.Set("Origin", origin)
		}
		response, err := http.DefaultClient.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		text, _ := io.ReadAll(response.Body)
		return response, string(text)
	}
	if response, _ := post("/api/exit-node", "https://evil.example", `{"node":""}`); response.StatusCode != http.StatusForbidden {
		t.Fatalf("cross-origin change allowed: %d", response.StatusCode)
	}
	if response, _ := post("/api/exit-node", "https://exitnode.example", `{"node":"laptop"}`); response.StatusCode != http.StatusOK {
		t.Fatalf("page change refused: %d", response.StatusCode)
	}
	response, body := post("/mcp", "", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	if response.StatusCode != http.StatusOK || !strings.Contains(body, "set_exit_node") {
		t.Fatalf("mcp tools/list: %d %s", response.StatusCode, body)
	}
	page, err := http.Get(server.URL + "/")
	if err != nil || page.StatusCode != http.StatusOK {
		t.Fatalf("page: %v %v", page, err)
	}
}
