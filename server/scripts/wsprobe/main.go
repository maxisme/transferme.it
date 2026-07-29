// Command wsprobe dials the /v1/ws endpoint and prints every message it
// receives, one per line, for use by scripts/smoke.sh.
package main

import (
	"context"
	"fmt"
	"net/http"
	"os"
	"time"

	"github.com/coder/websocket"
)

func main() {
	url := os.Getenv("WS_URL")
	token := os.Getenv("TOKEN")

	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	c, _, err := websocket.Dial(ctx, url, &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": []string{"Bearer " + token}},
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, "wsprobe: dial failed:", err)
		os.Exit(1)
	}
	defer c.CloseNow()

	// smoke.sh waits for this line before creating the transfer, so the
	// probe cannot miss the notification it exists to observe.
	fmt.Println("connected")

	for {
		_, data, err := c.Read(ctx)
		if err != nil {
			return
		}
		fmt.Println(string(data))
	}
}
