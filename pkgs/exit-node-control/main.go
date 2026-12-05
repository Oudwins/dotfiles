// exit-node-control switches the exit node of a dedicated tailscaled, whose
// proxy carries an agent's web traffic, from a web page and over MCP.
package main

import (
	"context"
	"errors"
	"flag"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"
)

func main() {
	listen := flag.String("listen", "127.0.0.1:8795", "HTTP listen address for the page, its API and /mcp")
	socket := flag.String("socket", "", "LocalAPI socket of the tailscaled to control")
	cli := flag.String("tailscale", "tailscale", "tailscale CLI")
	publicURL := flag.String("public-url", "", "public origin of the page")
	every := flag.Duration("check-interval", time.Minute, "how often to check whether the exit node went offline")
	flag.Parse()
	if *socket == "" {
		slog.Error("--socket is required")
		os.Exit(2)
	}

	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer cancel()
	c := &controller{tailnet: tailscale{cli: *cli, socket: *socket}}
	go c.watch(ctx, *every)

	server := &http.Server{Handler: c.handler(strings.TrimRight(*publicURL, "/")), ReadHeaderTimeout: 5 * time.Second}
	listener, err := net.Listen("tcp", *listen)
	if err != nil {
		slog.Error(err.Error())
		os.Exit(1)
	}
	go func() {
		<-ctx.Done()
		shutdown, done := context.WithTimeout(context.Background(), 10*time.Second)
		defer done()
		_ = server.Shutdown(shutdown)
	}()
	slog.Info("exit node control listening", "address", *listen)
	if err := server.Serve(listener); !errors.Is(err, http.ErrServerClosed) {
		slog.Error(err.Error())
		os.Exit(1)
	}
}
