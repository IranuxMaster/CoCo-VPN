// Command xray-target is the web server behind the XRay server of the Windows test: it answers every address the XRay
// server forwards to it. "/big" sends data until the client goes away; every other path returns the token.
package main

import (
	"flag"
	"fmt"
	"log"
	"net/http"
)

func main() {
	port := flag.Int("port", 18080, "TCP port on 127.0.0.1")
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
	log.Fatal(http.ListenAndServe(fmt.Sprintf("127.0.0.1:%d", *port), nil))
}
