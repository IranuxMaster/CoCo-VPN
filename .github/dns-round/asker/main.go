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
	spot := flag.Bool("spot", false, "one question of each kind at 1, 5, 15 and 40 seconds, and nothing else")
	names := flag.Bool("names", false, "only names, asked of Windows three times a second")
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
	// The same name to Windows and straight to the DNS server of the connection. "s": the server says "no IPv6 address" with
	// the zone's record, "t": without it.
	direct := func(kind, name string, kindOfAddress byte) {
		start := time.Now()
		message := []byte{0x43, 0x44, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0}
		for _, label := range strings.Split(name, ".") {
			message = append(append(message, byte(len(label))), label...)
		}
		message = append(message, 0, 0, kindOfAddress, 0, 1)
		result := "none"
		if conn, err := net.Dial("udp4", net.JoinHostPort(strings.Split(*servers, ",")[0], "53")); err == nil {
			defer conn.Close()
			conn.SetDeadline(time.Now().Add(5 * time.Second))
			conn.Write(message)
			reply := make([]byte, 1500)
			if n, err := conn.Read(reply); err == nil && n > 0 {
				result = "other"
				if kindOfAddress != 1 || strings.Contains(string(reply[:n]), string([]byte{198, 51, 100, 7})) {
					result = "tunnel"
				}
			}
		}
		write(start, kind, result)
	}
	if *spot {
		began := time.Now()
		// When the first data passes. These questions go straight to the server, not through Windows' resolver.
		go func() {
			for time.Since(began) < 6*time.Second {
				go ask("early", "udp4", strings.Split(*servers, ",")[0], "")
				time.Sleep(100 * time.Millisecond)
			}
		}()
		for _, second := range []int{1, 5, 15} {
			time.Sleep(time.Until(began.Add(time.Duration(second) * time.Second)))
			for _, letter := range []string{"s", "t"} {
				name := fmt.Sprintf("%s%dat%d.github.io", letter, second, began.UnixMilli())
				look := func(kind, family string) {
					start := time.Now()
					limit, cancel := context.WithTimeout(context.Background(), 20*time.Second)
					defer cancel()
					result := "none"
					if found, err := net.DefaultResolver.LookupNetIP(limit, family, name); err == nil && len(found) > 0 {
						result = "other"
						if found[0].Unmap().String() == ours {
							result = "tunnel"
						}
					}
					write(start, fmt.Sprintf("%s_%s_%d", kind, letter, second), result)
				}
				go look("windows", "ip")
				go direct(fmt.Sprintf("direct4_%s_%d", letter, second), name, 1)
				go direct(fmt.Sprintf("direct6_%s_%d", letter, second), name, 28)
			}
		}
		time.Sleep(14 * time.Second)
		return
	}
	for number := 0; *names; number++ {
		go lookUp(int(time.Now().UnixMilli()%1000), "lookup", "ip")
		if number%3 == 0 {
			// Over TCP on purpose: as Windows leads it, and from the network card.
			server := strings.Split(*servers, ",")[0]
			go ask("tcp", "tcp4", server, "")
			go ask("tcpcard", "tcp4", server, *card)
			for kind, from := range map[string]string{"tls": "0.0.0.0", "tlscard": *card} {
				go func() {
					start, result := time.Now(), "none"
					dialer := &net.Dialer{Timeout: time.Second, LocalAddr: &net.TCPAddr{IP: net.ParseIP(from)}}
					if conn, err := dialer.Dial("tcp4", net.JoinHostPort(server, "853")); err == nil {
						conn.Close()
						result = "other"
					}
					write(start, kind, result)
				}()
			}
		}
		time.Sleep(330 * time.Millisecond)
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
