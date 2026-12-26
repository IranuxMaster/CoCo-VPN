// The far end of a DNS tunnel for a test round: runs dnstt-server and, behind it, a VLESS server that
// answers every web request with one word. It reaches nothing else.
package main

import (
	"bufio"
	"encoding/binary"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"time"
)

func main() {
	token := flag.String("token", "", "answer to every web request")
	domain := flag.String("domain", "t.coco-ci.example", "tunnel domain")
	udp := flag.String("udp", ":53", "address of the DNS side")
	flag.Parse()

	self, err := os.Executable()
	if err != nil {
		log.Fatal(err)
	}
	server := filepath.Join(filepath.Dir(self), "dnstt-server")
	run := func(args ...string) *exec.Cmd {
		c := exec.Command(server, args...)
		c.Stderr = os.Stderr
		return c
	}
	if err := run("-gen-key", "-privkey-file", "/tmp/server.key", "-pubkey-file", "/tmp/server.pub").Run(); err != nil {
		log.Fatal(err)
	}
	pub, err := os.ReadFile("/tmp/server.pub")
	if err != nil {
		log.Fatal(err)
	}

	listener, err := net.Listen("tcp", "127.0.0.1:8053")
	if err != nil {
		log.Fatal(err)
	}
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				log.Fatal(err)
			}
			go serve(conn, *token)
		}
	}()

	fmt.Printf("pubkey %s", pub)
	go relay(*udp, "127.0.0.1:5300")
	// Ends and starts again when somebody ends it.
	for {
		err := run("-udp", "127.0.0.1:5300", "-privkey-file", "/tmp/server.key", *domain, "127.0.0.1:8053").Run()
		log.Printf("dnstt-server: %v", err)
		time.Sleep(3 * time.Second)
	}
}

// relay passes the packets on, except while the file /tmp/hold exists.
func relay(address, to string) {
	outside, err := net.ListenPacket("udp4", address)
	if err != nil {
		log.Fatal(err)
	}
	isHeld := func() bool { _, err := os.Stat("/tmp/hold"); return err == nil }
	inside := map[string]net.Conn{}
	buf := make([]byte, 4096)
	for {
		n, from, err := outside.ReadFrom(buf)
		if err != nil {
			log.Fatal(err)
		}
		if isHeld() {
			continue
		}
		conn := inside[from.String()]
		if conn == nil {
			if conn, err = net.Dial("udp4", to); err != nil {
				log.Fatal(err)
			}
			inside[from.String()] = conn
			go func() {
				answer := make([]byte, 4096)
				for {
					n, err := conn.Read(answer)
					if err != nil { // nobody listens while the server starts again
						time.Sleep(100 * time.Millisecond)
						continue
					}
					if !isHeld() {
						outside.WriteTo(answer[:n], from)
					}
				}
			}()
		}
		conn.Write(buf[:n])
	}
}

func serve(conn net.Conn, token string) {
	defer conn.Close()
	r := bufio.NewReader(conn)
	head := make([]byte, 18) // version, id, length of the additions
	if _, err := io.ReadFull(r, head); err != nil {
		return
	}
	if _, err := r.Discard(int(head[17])); err != nil {
		return
	}
	target := make([]byte, 4) // command, port, kind of address
	if _, err := io.ReadFull(r, target); err != nil {
		return
	}
	length := map[byte]int{1: 4, 3: 16}[target[3]]
	if target[3] == 2 {
		b, err := r.ReadByte()
		if err != nil {
			return
		}
		length = int(b)
	}
	if _, err := r.Discard(length); err != nil {
		return
	}
	if target[0] != 1 || binary.BigEndian.Uint16(target[1:3]) != 80 {
		return
	}
	if _, err := http.ReadRequest(r); err != nil {
		return
	}
	fmt.Fprintf(conn, "\x00\x00HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(token), token)
}
