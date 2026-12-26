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
	app, err := wf.AppID(*program)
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
