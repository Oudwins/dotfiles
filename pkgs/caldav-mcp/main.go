// caldav-mcp serves CalDAV calendars over MCP without keeping any state. Every
// request names its server and account in the X-CalDAV-URL, X-CalDAV-Username
// and X-CalDAV-Password headers, so one instance serves any number of accounts.
package main

import (
	"flag"
	"log"
	"net/http"
	"os"
	"time"
	_ "time/tzdata"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

func main() {
	listen := flag.String("listen", "127.0.0.1:8773", "address of the MCP endpoint, served at /mcp")
	flag.Parse()

	// Times given without an offset, and the times of events this server
	// writes, are in TZ; UTC when it is unset.
	zone, err := time.LoadLocation(os.Getenv("TZ"))
	if err != nil {
		log.Fatal(err)
	}

	server := newServer(zone)
	handler := mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server { return server }, &mcp.StreamableHTTPOptions{Stateless: true})
	http.Handle("/mcp", handler)
	log.Fatal(http.ListenAndServe(*listen, nil))
}
