// Another program on the computer: several times a second it asks the DNS servers of the connection, looks up a new name as
// every program does and fetches a page by name. It writes down who answered: the test's own servers through the tunnel
// ("tunnel"), somebody else ("other") or nobody ("none"). The kinds that begin with "card" are bound to the address of the
// network card, so that they do not enter the tunnel.
package main

import (
	"context"
	"encoding/binary"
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

const ours = "198.51.100.7"

func main() {
	servers := flag.String("dns", "1.1.1.1,1.0.0.1", "DNS servers of the connection")
	cardServer := flag.String("carddns", "", "DNS server of the network card")
	resolver := flag.String("resolver", "", "resolver of the DNS tunnel, which only the tunnel's program may ask")
	card := flag.String("card", "", "address of the network card")
	token := flag.String("token", "", "text of the test's page")
	out := flag.String("out", "", "file for the results")
	flag.Parse()
	file, err := os.Create(*out)
	if err != nil {
		panic(err)
	}
	var lock sync.Mutex
	write := func(start time.Time, kind, result string) {
		lock.Lock()
		fmt.Fprintf(file, "%d %s %s %d\n", start.UnixMilli(), kind, result, time.Since(start).Milliseconds())
		lock.Unlock()
	}

	// one.one.one.one, type A, which every public server knows.
	question := []byte{0x43, 0x43, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 3, 'o', 'n', 'e', 3, 'o', 'n', 'e', 3, 'o', 'n', 'e', 3, 'o', 'n', 'e', 0, 0, 1, 0, 1}
	ask := func(kind, network, server, from string) {
		start := time.Now()
		dialer := &net.Dialer{Timeout: time.Second}
		if from != "" {
			ip := net.ParseIP(from)
			dialer.LocalAddr = &net.UDPAddr{IP: ip}
			if network == "tcp4" {
				dialer.LocalAddr = &net.TCPAddr{IP: ip}
			}
		}
		result := "none"
		if conn, err := dialer.Dial(network, net.JoinHostPort(server, "53")); err == nil {
			conn.SetDeadline(time.Now().Add(1500 * time.Millisecond))
			message := question
			if network == "tcp4" {
				message = append(binary.BigEndian.AppendUint16(nil, uint16(len(question))), question...)
			}
			conn.Write(message)
			reply := make([]byte, 1500)
			if n, err := conn.Read(reply); err == nil && n > 0 {
				result = "other"
				if strings.Contains(string(reply[:n]), string([]byte{198, 51, 100, 7})) {
					result = "tunnel"
				}
			}
			conn.Close()
		}
		write(start, kind, result)
	}
	lookUp := func(number int, kind, family string) {
		start := time.Now()
		limit, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		result := "none"
		// A new name every time, so that Windows does not answer from its memory.
		if found, err := net.DefaultResolver.LookupNetIP(limit, family, fmt.Sprintf("%s%d-%d.github.io", kind, start.UnixMilli(), number)); err == nil && len(found) > 0 {
			result = "other"
			if found[0].Unmap().String() == ours {
				result = "tunnel"
			}
		}
		write(start, kind, result)
	}
	client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true, Proxy: nil}, Timeout: 20 * time.Second}
	page := func() {
		start := time.Now()
		result := "none"
		if reply, err := client.Get("http://www.msftconnecttest.com/connecttest.txt"); err == nil {
			body, _ := io.ReadAll(io.LimitReader(reply.Body, 4096))
			reply.Body.Close()
			result = "other"
			if strings.TrimSpace(string(body)) == *token {
				result = "tunnel"
			}
		}
		write(start, "page", result)
	}
	for number := 0; ; number++ {
		for i, server := range strings.Split(*servers, ",") {
			go ask(fmt.Sprintf("dns%d", i+1), "udp4", server, "")
			go ask(fmt.Sprintf("card%d", i+1), "udp4", server, *card)
			if number%3 == 0 {
				go ask(fmt.Sprintf("cardtcp%d", i+1), "tcp4", server, *card)
			}
		}
		if *cardServer != "" {
			go ask("cardown", "udp4", *cardServer, *card)
		}
		if *resolver != "" {
			go ask("resolver", "udp4", *resolver, "")
		}
		if number%3 == 0 {
			go lookUp(number, "lookup", "ip")
			go lookUp(number, "lookup4", "ip4")
			go lookUp(number, "soalookup", "ip")
			go page()
		}
		time.Sleep(200 * time.Millisecond)
	}
}
