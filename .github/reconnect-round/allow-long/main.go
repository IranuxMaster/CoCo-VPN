// Command allow lets one program of this test accept and make connections although the app blocks the internet: the test
// server runs on the same computer as the app, where a real one would be somewhere else. Ends with the process.
package main

import (
	"flag"
	"fmt"
	"log"
	"math"
	"os"
	"time"

	"github.com/tailscale/wf"
	"golang.org/x/sys/windows"
)

// The rule compares names letter by letter, and Windows gives the program's long name. The temporary folder of a GitHub
// machine is written with a short one (RUNNER~1), and a rule with that name never fits.
func longPath(path string) string {
	short, err := windows.UTF16PtrFromString(path)
	if err != nil {
		log.Fatal(err)
	}
	long := make([]uint16, windows.MAX_LONG_PATH)
	if _, err := windows.GetLongPathName(short, &long[0], uint32(len(long))); err != nil {
		log.Fatal(err)
	}
	return windows.UTF16ToString(long)
}

func main() {
	program := flag.String("program", "", "path of the program")
	flag.Parse()
	id := func() windows.GUID {
		g, err := windows.GenerateGUID()
		if err != nil {
			log.Fatal(err)
		}
		return g
	}
	session, err := wf.New(&wf.Options{Name: "test server", Dynamic: true})
	if err != nil {
		log.Fatal(err)
	}
	// The app's own group of rules, in which the heaviest one decides.
	guid, err := windows.GUIDFromString("{C78056FF-2BC1-4211-AADD-7F358DEF202D}")
	if err != nil {
		log.Fatal(err)
	}
	sublayer := wf.SublayerID(guid)
	app, err := wf.AppID(longPath(*program))
	if err != nil {
		log.Fatal(err)
	}
	for _, layer := range []wf.LayerID{wf.LayerALEAuthRecvAcceptV4, wf.LayerALEAuthConnectV4} {
		if err := session.AddRule(&wf.Rule{
			ID: wf.RuleID(id()), Name: "test server", Layer: layer, Sublayer: sublayer, Weight: math.MaxUint64,
			Conditions: []*wf.Match{{Field: wf.FieldALEAppID, Op: wf.MatchTypeEqual, Value: app}},
			Action:     wf.ActionPermit, HardAction: true,
		}); err != nil {
			log.Fatal(err)
		}
	}
	fmt.Fprintln(os.Stderr, "rule for", app)
	fmt.Println("allowed")
	for {
		time.Sleep(time.Minute)
	}
}
