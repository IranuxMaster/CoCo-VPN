// Command beacon writes down what this machine looks like, step by step, and gets it out while the app blocks the internet:
// a machine that GitHub loses never comes back, so nothing that is kept on it is ever read. Only this program is let through,
// at the network card, for as long as it runs. What it sends is encrypted, because the branch is public.
package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"math"
	"math/bits"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"

	"github.com/tailscale/wf"
	"golang.org/x/sys/windows"
)

const ipUnicastIf = 31

var began = time.Now()

func must[T any](value T, err error) T {
	if err != nil {
		log.Fatal(err)
	}
	return value
}

// The app's own group of rules, in which the heaviest one decides. It exists only while the app's service has it.
func allow() (*wf.Session, error) {
	session, err := wf.New(&wf.Options{Name: "test beacon", Dynamic: true})
	if err != nil {
		return nil, err
	}
	name := must(windows.UTF16PtrFromString(must(os.Executable())))
	long := make([]uint16, windows.MAX_LONG_PATH)
	must(windows.GetLongPathName(name, &long[0], uint32(len(long))))
	app := must(wf.AppID(windows.UTF16ToString(long)))
	sublayer := must(windows.GUIDFromString("{C78056FF-2BC1-4211-AADD-7F358DEF202D}"))
	if err := session.AddRule(&wf.Rule{
		ID: wf.RuleID(must(windows.GenerateGUID())), Name: "test beacon", Layer: wf.LayerALEAuthConnectV4, Sublayer: wf.SublayerID(sublayer), Weight: uint64(math.MaxUint64),
		Conditions: []*wf.Match{{Field: wf.FieldALEAppID, Op: wf.MatchTypeEqual, Value: app}},
		Action:     wf.ActionPermit, HardAction: true,
	}); err != nil {
		session.Close()
		return nil, err
	}
	return session, nil
}

func run(name string, args ...string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, name, args...).CombinedOutput()
	if err != nil {
		return fmt.Sprintf("%s%s: %v\n", out, name, err)
	}
	return string(out)
}

func read(file string, last int) string {
	text, _ := os.ReadFile(file)
	if len(text) > last {
		text = text[len(text)-last:]
	}
	return string(text)
}

func main() {
	card := flag.Int("card", 0, "index of the network card")
	address := flag.String("address", "", "its address")
	directory := flag.String("directory", "", "where the round writes")
	key := flag.String("key", "", "certificate for the records")
	name := flag.String("name", "", "name of the records")
	branch := flag.String("branch", "", "branch for the records")
	flag.Parse()

	hosts := must(net.LookupHost("api.github.com"))
	local := &net.TCPAddr{IP: net.ParseIP(*address)}
	dialer := &net.Dialer{Timeout: 4 * time.Second, LocalAddr: local, Control: func(_, _ string, c syscall.RawConn) error {
		var failed error
		err := c.Control(func(fd uintptr) {
			var b [4]byte
			binary.NativeEndian.PutUint32(b[:], bits.ReverseBytes32(uint32(*card)))
			failed = windows.Setsockopt(windows.Handle(fd), windows.IPPROTO_IP, ipUnicastIf, &b[0], 4)
		})
		if err != nil {
			return err
		}
		return failed
	}}
	client := &http.Client{Timeout: 9 * time.Second, Transport: &http.Transport{DisableKeepAlives: true, DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		for _, host := range hosts {
			if !strings.Contains(host, ":") {
				return dialer.DialContext(ctx, "tcp4", net.JoinHostPort(host, "443"))
			}
		}
		return nil, fmt.Errorf("no address")
	}}}

	var session *wf.Session
	var history strings.Builder
	step := regexp.MustCompile(`(?m) (press|disconnected|Linux .*|PASS the test server runs|button \S+|.*second adapter.*|recording .*|the network .*|PASS after .*)\s*$`)
	filterName := regexp.MustCompile(`<name>([^<]*(?:Allow|Block|Permit)[^<]*)</name>`)
	steps, count := 0, 0
	sent := time.Time{}
	for time.Since(began) < 13*time.Minute {
		time.Sleep(300 * time.Millisecond)
		times := read(filepath.Join(*directory, "times.txt"), 1<<20)
		if !strings.Contains(times, "card metric before") {
			continue
		}
		now := len(step.FindAllString(times, -1))
		every := 15 * time.Second
		if strings.Contains(times, "PASS the network card's metric is as before") {
			every = 60 * time.Second
		}
		if now == steps && time.Since(sent) < every || time.Since(sent) < 3*time.Second {
			continue
		}
		steps, sent = now, time.Now()
		if session == nil {
			var err error
			if session, err = allow(); err != nil {
				fmt.Fprintf(&history, "%s not let through: %v\n", time.Now().UTC().Format(time.TimeOnly), err)
				session = nil
			} else {
				fmt.Fprintf(&history, "%s let through\n", time.Now().UTC().Format(time.TimeOnly))
			}
		}
		var look strings.Builder
		fmt.Fprintf(&look, "== %s\n", time.Now().UTC().Format("15:04:05.000"))
		look.WriteString(run("netsh.exe", "interface", "ipv4", "show", "interfaces"))
		look.WriteString(run("netsh.exe", "interface", "ipv4", "show", "route"))
		look.WriteString(run("netsh.exe", "interface", "ipv4", "show", "dnsservers"))
		for _, line := range strings.Split(run("tasklist.exe", "/FO", "CSV", "/NH"), "\n") {
			if regexp.MustCompile(`(?i)CoCo|tun2|dnstt|openvpn|Runner|asker|vmmem`).MatchString(line) {
				look.WriteString(line + "\n")
			}
		}
		filters := filepath.Join(os.TempDir(), "beacon-filters.xml")
		run("netsh.exe", "wfp", "show", "filters", "file="+filters)
		found := map[string]int{}
		for _, m := range filterName.FindAllStringSubmatch(read(filters, 1<<26), -1) {
			found[m[1]]++
		}
		os.Remove(filters)
		for n, c := range found {
			fmt.Fprintf(&look, "filter %d x %s\n", c, n)
		}
		history.WriteString(look.String())
		service := ""
		logs, _ := filepath.Glob(filepath.Join(os.Getenv("ProgramData"), "CoCoVPN", "*", "log", "CoCoVPN-service*.log"))
		more, _ := filepath.Glob(filepath.Join(os.Getenv("ProgramData"), "CoCoVPN", "log", "CoCoVPN-service*.log"))
		for _, file := range append(logs, more...) {
			service += "## service\n" + read(file, 20000)
		}

		plain, closed := filepath.Join(os.TempDir(), "beacon.txt"), filepath.Join(os.TempDir(), "beacon.pem")
		if os.WriteFile(plain, []byte(history.String()+"## times.txt\n"+times+service), 0o600) != nil {
			continue
		}
		run(`C:\Program Files\Git\usr\bin\openssl.exe`, "cms", "-encrypt", "-binary", "-aes256", "-outform", "PEM", "-in", plain, "-out", closed, *key)
		text, err := os.ReadFile(closed)
		os.Remove(closed)
		if err != nil {
			continue
		}
		count++
		body, _ := json.Marshal(map[string]string{"message": "Temporary: times", "branch": *branch, "content": base64.StdEncoding.EncodeToString(text)})
		for try := 0; try < 2; try++ {
			request := must(http.NewRequest("PUT", fmt.Sprintf("https://api.github.com/repos/%s/contents/%s-%03d.pem", os.Getenv("GITHUB_REPOSITORY"), *name, count), bytes.NewReader(body)))
			request.Header.Set("Authorization", "Bearer "+os.Getenv("REPORT_TOKEN"))
			answer, err := client.Do(request)
			if err == nil {
				io.Copy(io.Discard, answer.Body)
				answer.Body.Close()
				if answer.StatusCode < 300 {
					break
				}
				fmt.Fprintf(&history, "record %d: %s\n", count, answer.Status)
			} else {
				fmt.Fprintf(&history, "%s record %d: %v\n", time.Now().UTC().Format(time.TimeOnly), count, err)
				if session != nil {
					session.Close() // the service may have ended and with it the group of rules
					session = nil
				}
			}
		}
	}
}
