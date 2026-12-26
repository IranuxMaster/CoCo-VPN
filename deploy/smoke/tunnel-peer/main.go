// Command tunnel-peer is the far end of the tunnel in the Windows smoke test (../windows-smoke.ps1).
// It runs a WireGuard / AmneziaWG peer in user space, with no network adapter of its own, and answers HTTP
// inside the tunnel. The keys are made for one run and thrown away.
//
// With -keys the keys come from that file, or are saved there, so that a peer started again is the same server.
//
// It writes the client's side of the configuration as JSON to -out once it is listening, and runs until killed.
package main

import (
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"strings"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
	"github.com/amnezia-vpn/amneziawg-go/v3/device"
	"github.com/amnezia-vpn/amneziawg-go/v3/tun/netstack"
)

const (
	peerIP   = "10.77.0.1"
	clientIP = "10.77.0.2"
	mtu      = 1280
)

// awgParams are the obfuscation values of the AmneziaWG round, by their configuration-file names.
var awgParams = map[string]string{
	"Jc": "4", "Jmin": "10", "Jmax": "50",
	"S1": "15", "S2": "40",
	"H1": "1234567001", "H2": "1234567002", "H3": "1234567003", "H4": "1234567004",
}

func main() {
	port := flag.Int("port", 31877, "UDP port to listen on")
	awg := flag.Bool("awg", false, "use AmneziaWG obfuscation")
	out := flag.String("out", "", "file for the client's configuration (JSON)")
	keysPath := flag.String("keys", "", "file that keeps the keys for a restart")
	flag.Parse()

	secrets := loadSecrets(*keysPath)
	peerKey, clientKey, psk := secrets.key(0), secrets.key(1), secrets[2]

	params := map[string]string{}
	var config strings.Builder
	fmt.Fprintf(&config, "private_key=%x\nlisten_port=%d\n", peerKey.Bytes(), *port)
	if *awg {
		params = awgParams
		for name, value := range params {
			fmt.Fprintf(&config, "%s=%s\n", strings.ToLower(name), value)
		}
	}
	fmt.Fprintf(&config, "public_key=%s\npreshared_key=%x\nallowed_ip=%s/32\n",
		hex.EncodeToString(clientKey.PublicKey().Bytes()), psk, clientIP)

	tun, tnet, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr(peerIP)}, nil, mtu)
	check(err)
	dev := device.NewDevice(tun, patientBind{conn.NewDefaultBind(), uint16(*port)}, device.NewLogger(device.LogLevelVerbose, "peer: "))
	check(dev.IpcSet(config.String()))
	check(dev.Up())

	listener, err := tnet.ListenTCP(&net.TCPAddr{IP: net.ParseIP(peerIP), Port: 80})
	check(err)

	token := secrets[3][:16]
	client := must(json.Marshal(map[string]any{
		"clientPrivateKey": base64.StdEncoding.EncodeToString(clientKey.Bytes()),
		"peerPublicKey":    base64.StdEncoding.EncodeToString(peerKey.PublicKey().Bytes()),
		"presharedKey":     base64.StdEncoding.EncodeToString(psk),
		"clientIp":         clientIP,
		"peerIp":           peerIP,
		"port":             *port,
		"token":            hex.EncodeToString(token),
		"awg":              params,
	}))
	// Written to a temporary name first, so that a reader never sees half a file.
	check(os.WriteFile(*out+".tmp", client, 0o600))
	check(os.Rename(*out+".tmp", *out))

	log.Fatal(http.Serve(listener, http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(w, hex.EncodeToString(token))
	})))
}

// patientBind goes on receiving after an error. When the client has gone away, Windows answers a late packet to its
// closed port with an error on this socket. The device takes that for the end of the socket and stops receiving for
// good, and then no later client gets an answer.
//
// It also opens only the port that was asked for. After an error the device would go on with any free port, where no
// client finds it.
type patientBind struct {
	conn.Bind
	port uint16
}

func (b patientBind) Open(uint16) ([]conn.ReceiveFunc, uint16, error) {
	fns, actualPort, err := b.Bind.Open(b.port)
	for i, receive := range fns {
		fns[i] = func(packets [][]byte, sizes []int, eps []conn.Endpoint) (int, error) {
			for {
				n, err := receive(packets, sizes, eps)
				if err == nil || errors.Is(err, net.ErrClosed) {
					return n, err
				}
				log.Printf("still listening after a receive error: %v (%T %d)", err, err, err)
				time.Sleep(10 * time.Millisecond)
			}
		}
	}
	return fns, actualPort, err
}

// serverSecrets are the peer's key, the client's key, the preshared key and the page's text.
type serverSecrets [4][]byte

func (s serverSecrets) key(i int) *ecdh.PrivateKey { return must(ecdh.X25519().NewPrivateKey(s[i])) }

func loadSecrets(path string) (secrets serverSecrets) {
	if path != "" {
		if saved, err := os.ReadFile(path); err == nil {
			check(json.Unmarshal(saved, &secrets))
			return secrets
		}
	}
	for i := range secrets {
		secrets[i] = make([]byte, 32)
		must(rand.Read(secrets[i]))
	}
	if path != "" {
		check(os.WriteFile(path, must(json.Marshal(secrets)), 0o600))
	}
	return secrets
}

func check(err error) {
	if err != nil {
		log.Fatal(err)
	}
}

func must[T any](value T, err error) T {
	check(err)
	return value
}
