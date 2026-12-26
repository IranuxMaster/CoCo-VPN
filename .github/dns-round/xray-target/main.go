// Command xray-target stands in for the internet behind the XRay server of the Windows test: the server forwards every
// address to it. It answers a web request with the token ("/big" sends data until the client goes away), a DNS question
// with the address of the test, and a TLS greeting with a refusal.
package main

import (
	"bufio"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"strings"
)

type conn struct {
	net.Conn
	r *bufio.Reader
}

func (c conn) Read(p []byte) (int, error) { return c.r.Read(p) }

// webOnly hands on the web requests and answers everything else itself.
type webOnly struct {
	net.Listener
	web chan net.Conn
}

func (l webOnly) Accept() (net.Conn, error) { return <-l.web, nil }

func (l webOnly) sort(raw net.Conn) {
	c := conn{raw, bufio.NewReader(raw)}
	first, err := c.r.Peek(1)
	if err != nil {
		raw.Close()
		return
	}
	if first[0] >= 'A' && first[0] <= 'Z' {
		l.web <- c
		return
	}
	defer raw.Close()
	if first[0] == 0x16 { // a TLS greeting: "handshake failure"
		raw.Write([]byte{0x15, 3, 3, 0, 2, 2, 40})
		io.CopyN(io.Discard, c, 64)
		return
	}
	size := make([]byte, 2)
	if _, err := io.ReadFull(c, size); err != nil {
		return
	}
	message := make([]byte, int(size[0])<<8|int(size[1]))
	if _, err := io.ReadFull(c, message); err != nil || len(message) < 12 {
		return
	}
	if reply := answer(message); reply != nil {
		raw.Write(append([]byte{byte(len(reply) >> 8), byte(len(reply))}, reply...))
	}
}

func main() {
	web := flag.String("web", "127.0.0.1:18080", "address for TCP")
	dns := flag.String("dns", "127.0.0.1:18080", "addresses for DNS questions over UDP")
	token := flag.String("token", "", "text of the page")
	flag.Parse()

	block := make([]byte, 64*1024)
	http.HandleFunc("/big", func(w http.ResponseWriter, r *http.Request) {
		for {
			if _, err := w.Write(block); err != nil {
				return
			}
		}
	})
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) { fmt.Fprint(w, *token) })

	for _, address := range strings.Split(*dns, ",") {
		socket, err := net.ListenPacket("udp4", address)
		if err != nil {
			log.Fatal(err)
		}
		go answerQuestions(socket)
	}
	listener, err := net.Listen("tcp4", *web)
	if err != nil {
		log.Fatal(err)
	}
	sorted := webOnly{listener, make(chan net.Conn)}
	go func() {
		for {
			c, err := listener.Accept()
			if err != nil {
				log.Fatal(err)
			}
			go sorted.sort(c)
		}
	}()
	log.Fatal(http.Serve(sorted, nil))
}
