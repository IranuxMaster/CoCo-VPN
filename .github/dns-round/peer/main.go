// The far end of a DNS tunnel for the DNS round: runs dnstt-server and, behind it, a VLESS server that
// answers every web request with one word and every DNS question with one address. It reaches nothing else.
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
	log.Fatal(run("-udp", *udp, "-privkey-file", "/tmp/server.key", *domain, "127.0.0.1:8053").Run())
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
	if target[0] == 2 && binary.BigEndian.Uint16(target[1:3]) == 53 {
		conn.Write([]byte{0, 0})
		for {
			size := make([]byte, 2)
			if _, err := io.ReadFull(r, size); err != nil {
				return
			}
			question := make([]byte, binary.BigEndian.Uint16(size))
			if _, err := io.ReadFull(r, question); err != nil {
				return
			}
			if reply := answer(question); reply != nil {
				conn.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(reply))), reply...))
			}
		}
	}
	if target[0] != 1 || binary.BigEndian.Uint16(target[1:3]) != 80 {
		return
	}
	if _, err := http.ReadRequest(r); err != nil {
		return
	}
	fmt.Fprintf(conn, "\x00\x00HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(token), token)
}
