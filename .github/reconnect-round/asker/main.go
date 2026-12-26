// Another program on the computer: asks for a page several times a second, by address and by name, and asks the name
// servers, and writes down who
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
	card := flag.String("card", "", "address of the network card")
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
	question := func(kind, server, from string) {
		result := "none"
		if conn, err := (&net.Dialer{LocalAddr: &net.UDPAddr{IP: net.ParseIP(from)}}).Dial("udp4", server+":53"); err == nil {
			conn.SetDeadline(time.Now().Add(time.Second))
			conn.Write([]byte{0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 1})
			if n, err := conn.Read(make([]byte, 1500)); err == nil && n > 0 {
				result = "other"
			}
			conn.Close()
		}
		lock.Lock()
		fmt.Fprintf(file, "%d %s %s\n", time.Now().UnixMilli(), kind, result)
		lock.Unlock()
	}
	for {
		go question("dns1", "1.1.1.1", "0.0.0.0")
		go question("dns2", "1.0.0.1", "0.0.0.0")
		go question("card1", "1.1.1.1", *card)
		go ask("address")
		go ask("name")
		time.Sleep(200 * time.Millisecond)
	}
}
