// Another program on the computer: asks for a page several times a second, by address and by name, and writes down who
// answered: the test's server through the tunnel ("tunnel"), somebody else ("other") or nobody ("none").
package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
)

func main() {
	ip := flag.String("ip", "", "address of the page")
	host := flag.String("host", "www.msftconnecttest.com", "name of the page")
	token := flag.String("token", "", "text of the test's server")
	out := flag.String("out", "", "file for the results")
	flag.Parse()
	file, err := os.Create(*out)
	if err != nil {
		panic(err)
	}
	var lock sync.Mutex
	ask := func(kind string) {
		dialer := &net.Dialer{}
		transport := &http.Transport{DisableKeepAlives: true, DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
			if kind == "address" {
				address = net.JoinHostPort(*ip, "80")
			}
			return dialer.DialContext(ctx, "tcp4", address)
		}}
		client := &http.Client{Transport: transport, Timeout: 1500 * time.Millisecond}
		result := "none"
		if answer, err := client.Get("http://" + *host + "/connecttest.txt"); err == nil {
			body, _ := io.ReadAll(io.LimitReader(answer.Body, 4096))
			answer.Body.Close()
			if strings.TrimSpace(string(body)) == *token {
				result = "tunnel"
			} else {
				result = "other"
			}
		}
		lock.Lock()
		fmt.Fprintf(file, "%d %s %s\n", time.Now().UnixMilli(), kind, result)
		lock.Unlock()
	}
	for {
		go ask("address")
		go ask("name")
		time.Sleep(200 * time.Millisecond)
	}
}
