package main

import (
	"log"
	"net"
	"os"
	"time"
)

// answer gives every DNS question for an IPv4 address the test's own address, 198.51.100.7 (reserved for documentation),
// and every other question an empty answer. Only the test's servers do that, so it tells who has answered.
func answer(question []byte) []byte {
	if len(question) < 17 {
		return nil
	}
	end := 12
	for end < len(question) && question[end] != 0 {
		end += int(question[end]) + 1
	}
	end += 5 // the last label, type and class
	if end > len(question) {
		return nil
	}
	reply := append([]byte{}, question[:end]...)
	reply[2], reply[3] = question[2]&1|0x80, 0x80
	copy(reply[4:12], []byte{0, 1, 0, 0, 0, 0, 0, 0})
	if question[end-3] == 1 && question[end-4] == 0 {
		reply[7] = 1
		reply = append(reply, 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 1, 0, 4, 198, 51, 100, 7)
	}
	if reply[7] == 0 && len(question) > 13 && question[13] == 's' {
		// Names that start with "s": "no such address" as a public server says it, with the zone's record.
		reply[9] = 1
		reply = append(reply, 0xc0, 12, 0, 6, 0, 1, 0, 0, 0, 1, 0, 24, 0xc0, 12, 0xc0, 12, 0, 0, 0, 1, 0, 0, 0, 60, 0, 0, 0, 60, 0, 0, 0, 60, 0, 0, 0, 1)
	}
	return reply
}

// DNS_DELAY makes the answers late, for example 2s.
var slow, _ = time.ParseDuration(os.Getenv("DNS_DELAY"))

func answerQuestions(socket net.PacketConn) {
	buffer := make([]byte, 1500)
	for {
		n, from, err := socket.ReadFrom(buffer)
		if err != nil {
			log.Printf("question: %v", err)
			return
		}
		if reply := answer(buffer[:n]); reply != nil {
			go func() {
				time.Sleep(slow)
				socket.WriteTo(reply, from)
			}()
		}
	}
}
