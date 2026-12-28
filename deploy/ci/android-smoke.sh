#!/usr/bin/env bash
# Starts the CoCo VPN test APK on the running emulator, opens its second page and reads the Persian text there,
# then opens an OpenVPN file, which the Android app must refuse, and AmneziaWG, XRay and DNS tunnel files, with which it must connect.
# When the server is silent, the app must say so and the internet must be there.
# Called by .github/workflows/android-emulator.yml. $APK is the APK, $EVIDENCE a directory for logs and screenshots,
# $FIXTURE the directory the android-*-server.sh scripts filled.
set -euo pipefail

: "${APK:?Set APK to the x86_64 test APK}"
: "${EVIDENCE:?Set EVIDENCE to a directory for logs and screenshots}"
: "${FIXTURE:?Set FIXTURE to the directory of the android-*-server.sh scripts}"
HERE=$(cd "$(dirname "$0")" && pwd)
PACKAGE=site.iranux.cocovpn
ACTIVITY=$PACKAGE/org.amnezia.vpn.AmneziaActivity
mkdir -p "$EVIDENCE"

fail() { echo "::error::$*"; exit 1; }

collect() {
    adb logcat -d 2>&1 | hide_keys > "$EVIDENCE/logcat.txt" || true
    adb shell dumpsys window windows > "$EVIDENCE/windows.txt" 2>&1 || true
    adb exec-out screencap -p > "$EVIDENCE/last-screen.png" 2>/dev/null || true
}

# Every secret of this run: from the connection files, and the ones the app made for itself ($FIXTURE/made-by-app).
secrets() {
    sed -nE 's/^(PrivateKey|PresharedKey|HeaderProtectionKey) *= *//p' "$FIXTURE/client.conf"
    sed -nE 's/.*"(id|shortId)": *"([^"]+)".*/\2/p' "$FIXTURE/xray.json"
    cat "$FIXTURE/dnstt-id"
    if [ -f "$FIXTURE/made-by-app" ]; then cat "$FIXTURE/made-by-app"; fi
}

# The secrets on stdin in every form a log could hold: as they are, as JSON writes them, and base64 keys in hex.
key_forms() {
    local key
    while read -r key; do
        echo "$key"
        echo "${key//\//\\/}"
        if [ "${#key}" = 44 ]; then
            base64 -d <<< "$key" | od -An -v -tx1 | tr -d ' \n'
            echo
        fi
    done | sort -u
}

# Cuts those keys out of what goes to the job log, which is public.
hide_keys() { KEYS=$(secrets | key_forms) perl -pe 'BEGIN { $k = join "|", map quotemeta, split /\n/, $ENV{KEYS} } s/$k/[key]/gi'; }

# On a failure the job log also shows what Android did with the app: starts, ends and crashes of its processes.
explain() {
    echo "::group::Android's record of the app"
    adb logcat -d -b events 2> /dev/null | grep -E 'am_|wm_' | grep "$PACKAGE" | tail -n 40 | hide_keys || true
    adb logcat -d -b crash 2> /dev/null | tail -n 80 | hide_keys || true
    adb logcat -d -s ActivityManager:I ActivityTaskManager:I AndroidRuntime:E DEBUG:F libc:F 2> /dev/null | grep "$PACKAGE" | tail -n 40 | hide_keys || true
    echo "::endgroup::"
    echo "::group::Why Android says the app ended, and the app's own log"
    adb shell dumpsys activity exit-info "$PACKAGE" 2> /dev/null | head -n 60 || true
    local pid
    for pid in $(adb logcat -d -b events -s am_proc_start 2> /dev/null | grep -F ",$PACKAGE," | sed -E 's/.*\[[0-9]+,([0-9]+),.*/\1/' | tail -n 3); do
        echo "--- process $pid"
        adb logcat -d --pid="$pid" 2> /dev/null | tail -n 150 | hide_keys || true
    done
    echo "::endgroup::"
}

finish() {
    local code=$?
    collect
    [ "$code" = 0 ] || explain
}
trap finish EXIT

# The job log is the only evidence some readers can open, so it carries a small copy of the picture.
preview() {
    adb exec-out screencap > "$EVIDENCE/screen.raw" || return 0
    echo "Picture of $1 (base64 PNG):"
    python3 -I "$HERE/android_screen.py" preview "$EVIDENCE/screen.raw" || true
    rm -f "$EVIDENCE/screen.raw"
}

wait_for_boot() {
    adb wait-for-device
    for _ in $(seq 120); do
        [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && return 0
        sleep 2
    done
    fail "The emulator did not finish starting"
}

# The process id of the app itself, not of its VPN service processes.
app_pid() { adb shell pidof "$PACKAGE" | tr -d '\r' || true; }

# The number of lines of the app's libraries that hold a text, stored with one or with two bytes per character.
library_lines() {
    local one=${1//./\\.} two
    two=$(printf '%s' "$1" | sed 's/\./\\./g; s/[^\]/&\\x00/g; s/\\x00$//')
    unzip -p "$APK" 'lib/*.so' | LC_ALL=C grep -acP "$one|$two" || true
}

# The app is still the same process, in front, and has not crashed.
check_app() {
    [ "$(app_pid)" = "$PID" ] || fail "The app stopped or restarted"
    adb shell dumpsys window > "$EVIDENCE/window-state.txt"
    grep mCurrentFocus "$EVIDENCE/window-state.txt" | tee "$EVIDENCE/focus.txt"
    grep -q "$PACKAGE" "$EVIDENCE/focus.txt" || fail "Another window is in front of the app"
    adb logcat -d -b crash > "$EVIDENCE/crash.txt"
    if grep -q "$PACKAGE" "$EVIDENCE/crash.txt"; then
        hide_keys < "$EVIDENCE/crash.txt"
        fail "The app crashed"
    fi
}

# tap_button NAME: taps the lowest wide light button of the page.
tap_button() {
    local place=
    for _ in $(seq 10); do
        sleep 2
        adb exec-out screencap > "$EVIDENCE/screen.raw"
        if place=$(python3 -I "$HERE/android_screen.py" button "$EVIDENCE/screen.raw"); then break; fi
    done
    rm -f "$EVIDENCE/screen.raw"
    if [ -z "$place" ]; then
        preview "the page without the $1 button"
        fail "The page has no $1 button"
    fi
    echo "Tap the $1 button at $place"
    # shellcheck disable=SC2086
    adb shell input tap $place
}

# wait_for_text NAME WORD...: waits until every word can be read on the screen.
wait_for_text() {
    local name=$1 missing=
    shift
    for _ in $(seq 10); do
        sleep 3
        adb exec-out screencap -p > "$EVIDENCE/$name.png"
        # Read twice: with English allowed, a short Persian word can come out as Latin letters.
        : > "$EVIDENCE/$name.txt"
        for language in fas fas+eng; do
            tesseract "$EVIDENCE/$name.png" - -l "$language" >> "$EVIDENCE/$name.txt" 2> /dev/null
        done
        missing=
        for word in "$@"; do grep -q "$word" "$EVIDENCE/$name.txt" || missing="$missing $word"; done
        [ -n "$missing" ] || break
    done
    grep -v '^[[:space:]]*$' "$EVIDENCE/$name.txt" || true
    preview "$name"
    [ -z "$missing" ] || fail "Not readable on $name:$missing"
}

# open_file FILE: opens a file in the app, as a file manager does.
open_file() {
    local name id=
    name=$(basename "$1")
    adb push "$1" "/sdcard/Download/$name"
    # Android does not always notice a pushed file by itself.
    adb shell content call --uri content://media/ --method scan_file --arg "/storage/emulated/0/Download/$name" > /dev/null
    for _ in $(seq 10); do
        id=$(adb shell "content query --uri content://media/external/file --projection _id --where \"_display_name='$name'\"" \
            | tr -d '\r' | sed -n 's/^Row: 0 _id=\([0-9]*\).*/\1/p')
        [ -z "$id" ] || break
        sleep 2
    done
    [ -n "$id" ] || fail "Android did not list $name"
    # As the shell user: Android does not let root pass on the right to read a file.
    adb shell "su shell am start -W --grant-read-uri-permission -a android.intent.action.VIEW \
        -d content://media/external/file/$id -t application/octet-stream -n $PACKAGE/org.amnezia.vpn.ImportConfigActivity"
}

# wait_for_ring NAME STATE: waits until the home page's connect button shows "on" or "off", and sets RING to its place.
# Its text is not used: text recognition does not see words inside a circle.
wait_for_ring() {
    local found
    for _ in $(seq 20); do
        sleep 2
        adb exec-out screencap > "$EVIDENCE/screen.raw"
        if found=$(python3 -I "$HERE/android_screen.py" ring "$EVIDENCE/screen.raw") && [ "${found##* }" = "$2" ]; then
            RING=${found% *}
            echo "The connect button on $1 is $2, at $RING"
            adb exec-out screencap -p > "$EVIDENCE/$1.png"
            preview "$1"
            return 0
        fi
    done
    preview "$1, where the connect button is not $2"
    fail "The connect button on $1 is not $2"
}

# change_settings LINE...: sets these lines in the [Conf] part of the app's settings file. The app must be closed.
change_settings() {
    local file line
    file=$(adb shell "grep -rl '^\\[Conf\\]' /data/data/$PACKAGE/files" | tr -d '\r')
    [ "$(wc -w <<< "$file")" = 1 ] || fail "Expected one settings file of the app, found: $file"
    adb shell cat "$file" > "$FIXTURE/settings"
    printf '%s\n' "$@" > "$FIXTURE/new-settings"
    for line in "$@"; do sed -i "/^${line%%=*}=/d" "$FIXTURE/settings"; done
    sed -i "/^\[Conf\]\$/r $FIXTURE/new-settings" "$FIXTURE/settings"
    adb push "$FIXTURE/settings" /data/local/tmp/settings > /dev/null
    # Written into the same file, so that it still belongs to the app.
    adb shell "cat /data/local/tmp/settings > '$file'; rm /data/local/tmp/settings"
    for line in "$@"; do
        adb shell cat "$file" | grep -qxF -- "$line" || fail "Not saved in the app's settings: ${line%%=*}"
    done
}

# Turns on the app's own "Enable logs" switch: with it the app logs the most.
# The date goes with it, because the app turns the switch off again 14 days after that date.
save_logs() { change_settings saveLogs=true "logEnableDate=$(date +%FT%T)"; }

# through_tunnel ADDRESS ANSWER: true when the emulator gets the text of the file ANSWER from an address that exists
# only inside the VPN server. The input stays open: when nc closes its sending side, XRay ends the connection at once, on
# a connection that carried no data yet and always with "mux", which the DNS tunnel uses.
through_tunnel() {
    timeout 20 adb shell "su shell nc -w 5 -W 5 $1 8000" < <(sleep 20) 2> /dev/null | tr -d '\r' > "$EVIDENCE/answer.txt" || true
    cmp -s "$EVIDENCE/answer.txt" "$2"
}

# connect_with NAME FILE ADDRESS ANSWER [CHECK]: opens a connection file in the app, connects, and checks with
# through_tunnel that data goes through the tunnel then, and neither before nor after.
connect_with() {
    local name=$1
    if through_tunnel "$3" "$4"; then fail "The server's inner address answers without a VPN, so it proves nothing"; fi
    open_file "$2"
    # "trusted sources", from the warning of PageSetupWizardViewConfig.qml
    wait_for_text "$name-import-page" 'منابع'
    PID=$(app_pid)
    [ -n "$PID" ] || fail "The app stopped while opening the file"
    tap_button connect
    use_connection "$name" "$3" "$4" "${5:-}"
}

# XRay runs in XRay and in DNS tunnel connections. For each one the app makes names and passwords for its own local
# proxies.
note_made_secrets() {
    adb shell cat "/data/data/$PACKAGE/cache/config.json" \
        | python3 -I -c 'import json, sys
for inbound in json.load(sys.stdin)["inbounds"]:
    for account in inbound["settings"].get("accounts", []):
        print(account["user"], account["pass"], sep="\n")' >> "$FIXTURE/made-by-app"
}

# use_connection NAME ADDRESS ANSWER [CHECK]: the part of connect_with after opening the file, for the connection the
# home page shows. CHECK is called with NAME while it is connected.
use_connection() {
    local name=$1 server=${1%%-*} connected=
    wait_for_ring "$name-home-page" off
    # shellcheck disable=SC2086
    adb shell input tap $RING
    for _ in $(seq 15); do
        if through_tunnel "$2" "$3"; then connected=yes; break; fi
        sleep 2
    done
    adb shell dumpsys connectivity > "$EVIDENCE/$name-connectivity.txt" || true
    if [ -z "$connected" ]; then
        preview "the app without a connection"
        case $server in
            awg) sudo docker exec coco-ci-awg awg show awg0 | grep -E 'handshake|transfer' || echo "The server saw no handshake" ;;
            *) sudo docker top "coco-ci-$server" || true ;;
        esac
        adb logcat -d | grep -E 'Vpn|VPN|Awg|Wireguard|[Xx][Rr]ay|[Dd]nstt|AmneziaActivity' | tail -150 | hide_keys || true
        fail "No traffic through the tunnel"
    fi
    echo "Traffic goes through the tunnel"
    wait_for_ring "$name-connected-page" on
    [ -z "${4:-}" ] || "$4" "$name"
    check_app
    if [ "$server" != awg ]; then
        note_made_secrets
    fi

    echo "Disconnects"
    # shellcheck disable=SC2086
    adb shell input tap $RING
    for _ in $(seq 10); do
        sleep 2
        if ! through_tunnel "$2" "$3"; then connected=; break; fi
    done
    [ -z "$connected" ] || fail "The tunnel still works after disconnecting"
    wait_for_ring "$name-disconnected-page" off
    check_stop_time
    check_app
}

# The app's own times for the last disconnection, from the tap's arrival in the VPN service to its end
check_stop_time() {
    local time
    time=$(adb logcat -d -v epoch -s AmneziaVpnService:D | tr -d '\r' | awk '
        /Stop VPN connection/ { start = $1; end = "" }
        /Protocol state changed: DISCONNECTED/ && start { end = $1 }
        END { if (end) printf "%d", (end - start) * 1000 }')
    [ -n "$time" ] || fail "The log does not show how long disconnecting took"
    echo "Disconnected after $time ms"
    [ "$time" -lt 5000 ] || fail "Disconnecting took too long"
}

# asked_from: the address from which a question of the shell reaches the machine of the DNS tunnel's server.
asked_from() {
    timeout 20 adb shell "su shell sh -c 'echo question | nc -u -w 5 -W 5 $RESOLVER 5300'" < /dev/null 2> /dev/null | tr -d '\r' || true
}

# in_vpn UID ADDRESS: true when Android sends what this user id asks ADDRESS into the VPN.
in_vpn() {
    local route
    route=$(adb shell ip route get "$2" uid "$1" | tr -d '\r' | head -n 1)
    echo "From user id $1: $route" >&2
    [ -n "$route" ] || fail "Android shows no route to $2 for user id $1"
    grep -q ' dev tun' <<< "$route"
}

app_uid() { adb shell stat -c %u "/data/data/$PACKAGE" | tr -d '\r'; }

# The VPN's DNS server and routes while the DNS tunnel is on
check_routes() {
    local seen vpn
    vpn=$(grep -F 'InterfaceName: tun' "$EVIDENCE/$1-connectivity.txt" | grep -E "DnsAddresses: \[[^]]*/${RESOLVER//./\\.}[ ,]" || true)
    [ -n "$vpn" ] || fail "The VPN has another DNS server than expected"
    if grep -q throw <<< "$vpn"; then fail "The VPN has a route too many"; fi
    in_vpn 2000 "$RESOLVER" || fail "The shell has another route than expected"
    if in_vpn "$(app_uid)" "$RESOLVER"; then fail "The app itself has another route than expected"; fi
    seen=$(asked_from)
    echo "Asked from: ${seen:-no answer}"
    [ "$seen" != "$RESOLVER" ] || fail "The shell's question came from another address than expected"
}

# The same when only the shell is on the app's list
check_routes_for_one_app() {
    check_routes "$1"
    # A user id that Android gives to apps and that no app here has
    if in_vpn 19999 "$RESOLVER"; then fail "An app that is not on the list is in the VPN"; fi
}

client_starts() { adb logcat -d -s Dnstt:I | grep -c 'Start dnstt-client' || true; }

# Then the emulator goes from Wi-Fi to mobile data: the tunnel's client must start again and carry data. The resolver is
# the same on both networks here.
check_one_app_and_network_change() {
    local starts back=
    check_routes_for_one_app "$1"
    starts=$(client_starts)
    adb shell svc wifi disable
    for _ in $(seq 30); do
        sleep 2
        if [ "$(client_starts)" -gt "$starts" ]; then back=yes; break; fi
    done
    [ -n "$back" ] || fail "The DNS tunnel's client did not start again on the new network"
    back=
    for _ in $(seq 15); do
        if through_tunnel 192.31.196.1 "$FIXTURE/dnstt-answer"; then back=yes; break; fi
        sleep 2
    done
    [ -n "$back" ] || fail "No traffic through the tunnel on the new network"
    echo "Traffic goes through the tunnel on mobile data too"
    wait_for_ring "$1-new-network-page" on
}

# wait_for_data NAME: waits until data goes through the DNS tunnel again. Nothing is tapped.
wait_for_data() {
    local back=""
    for _ in $(seq 60); do
        if through_tunnel 192.31.196.1 "$FIXTURE/dnstt-answer"; then back=yes; break; fi
        sleep 2
    done
    [ -n "$back" ] || fail "No traffic through the tunnel: $1"
    echo "Traffic goes through the tunnel again: $1"
}

# wait_for_silence COUNT: waits until the app has noticed the COUNTth time that the server's session is over, which takes
# two to four minutes, and says that it reconnects.
wait_for_silence() {
    local noticed=""
    for _ in $(seq 66); do
        sleep 5
        if [ "$(adb logcat -d -s Dnstt:W | grep -c 'The DNS tunnel server is silent' || true)" -ge "$1" ]; then noticed=yes; break; fi
    done
    [ -n "$noticed" ] || fail "The app did not notice that the DNS tunnel's session is over"
}

# From the VPN notification, which shows the same state as the page
says_reconnecting() {
    adb shell dumpsys notification --noredact > "$EVIDENCE/notifications.txt" || true
    grep -q 'در حال اتصال دوباره' "$EVIDENCE/notifications.txt" || fail "The app does not say that it reconnects"
}

# Everything that can happen to the DNS tunnel while it is on. The app must carry data again each time by itself.
check_lost_server() {
    local paused
    check_one_app_and_network_change "$1"

    # start.sh in the container starts it again after two seconds, with no memory of the session.
    sudo docker exec coco-ci-dnstt killall -KILL dnstt-server
    wait_for_silence 1
    wait_for_data "after the server started again"

    sudo docker pause coco-ci-dnstt > /dev/null
    paused=$SECONDS
    wait_for_silence 2
    if [ $((SECONDS - paused)) -lt 250 ]; then sleep $((250 - SECONDS + paused)); fi
    says_reconnecting
    in_vpn 2000 "$RESOLVER" || fail "The shell has another route than expected while the server is silent"
    sudo docker unpause coco-ci-dnstt > /dev/null
    wait_for_data "after $((SECONDS - paused)) seconds of silence"
    wait_for_ring "$1-server-back-page" on

    # On a new network the app asks at once, and a minute and a half later it tells the person.
    sudo docker pause coco-ci-dnstt > /dev/null
    adb shell svc wifi enable
    sleep 100
    # "server" and "answer", from the message of error 717
    wait_for_text "$1-no-answer" 'سرور' 'پاسخ'
    says_reconnecting
    in_vpn 2000 "$RESOLVER" || fail "The shell has another route than expected after the message"
    # The longest message of this test must fit a small phone too: 360 x 640 points at the emulator's 420 dpi. "try", its
    # last word but one, must be there; text recognition mixes up two letters in it that differ by one dot.
    # Only the size changes: Qt keeps drawing for the old density when that changes.
    adb shell wm size 945x1680
    wait_for_text "$1-no-answer-small" 'سرور' 'پاسخ' 'ام.*حان'
    adb shell wm size reset
    sudo docker unpause coco-ci-dnstt > /dev/null
    wait_for_data "after the message"
    # Closes the message
    adb shell input keyevent KEYCODE_BACK
    wait_for_ring "$1-after-message-page" on

    # The server stays silent from here on, so the disconnection that follows shows that it does not wait for it.
    sudo docker pause coco-ci-dnstt > /dev/null
}

# Everything the app and Android logged since the start of the test.
read_logs() {
    adb logcat -d > "$FIXTURE/logs"
    adb shell "cat /data/data/$PACKAGE/cache/logs/*.log" >> "$FIXTURE/logs" || fail "The app wrote no log file"
}

# True when the logs hold one of the secrets on stdin.
logs_hold() {
    key_forms > "$FIXTURE/keys"
    grep -qiFf "$FIXTURE/keys" "$FIXTURE/logs"
}

# Listens on this machine, which the emulator reaches at 10.0.2.2, and notes every connection in listener.txt.
start_listener() {
    LISTENER_PORT=31990
    python3 -I -u - "$LISTENER_PORT" > "$EVIDENCE/listener.txt" <<'PY' &
import socket, sys
server = socket.create_server(("127.0.0.1", int(sys.argv[1])))
while True:
    server.accept()[0].close()
    print("connection")
PY
    LISTENER=$!
    sleep 2
    adb shell "nc -w 2 10.0.2.2 $LISTENER_PORT" < /dev/null > /dev/null 2>&1 || true
    sleep 1
    [ -s "$EVIDENCE/listener.txt" ] || fail "The listener does not notice a connection from the emulator"
    : > "$EVIDENCE/listener.txt"
}

# True when the emulator gets an answer from a web server on this machine. An answer and not only a connection, because a
# tunnel can accept connections itself. A tunnel without an answering server takes the answer away.
internet() {
    local answer
    # Read to its end first: grep -q stops at the first match, and the pipe would then fail now and then.
    answer=$(timeout 20 adb shell "su shell sh -c 'printf \"GET / HTTP/1.0\\r\\n\\r\\n\" | nc -w 5 -W 5 10.0.2.2 8123'" \
        < /dev/null 2> /dev/null || true)
    grep -q '^HTTP/1' <<< "$answer"
}

wait_for_internet() {
    for _ in $(seq 10); do
        if internet; then return 0; fi
        sleep 2
    done
    return 1
}

# node_place NAME TEXT: the place of the text on the screen, from what Android's accessibility tree shows.
node_place() {
    adb shell rm -f /sdcard/ui.xml
    adb shell uiautomator dump /sdcard/ui.xml > /dev/null 2>&1 || return 1
    adb pull /sdcard/ui.xml "$EVIDENCE/$1.xml" > /dev/null 2>&1 || return 1
    python3 -I "$HERE/android_nodes.py" "$EVIDENCE/$1.xml" "$2"
}

# refuse_notifications: presses Connect once and answers "no" to the app's question whether to show notifications. The app
# asks only once, so a run of its own does it, before the run that counts. The question is the app's first window of
# Android's own kind, and without a graphics card drawing it can take longer than the 5 seconds after which Android covers
# the app with its "not responding" window. Android leaves that window out for an app that is being debugged, so this one
# run is started that way.
refuse_notifications() {
    local place starts
    # Closes the app too, and holds for its next start only
    adb shell am set-debug-app "$PACKAGE"
    adb shell am start -W -n "$ACTIVITY" > "$EVIDENCE/start.txt"
    grep -q 'Status: ok' "$EVIDENCE/start.txt" || fail "Android could not start the app again"
    wait_for_ring notification-question off
    starts=$(vpn_starts)
    # shellcheck disable=SC2086
    adb shell input tap $RING
    for _ in $(seq 20); do
        sleep 5
        [ -n "$(app_pid)" ] || fail "The app has ended at its question about notifications"
        # The app goes on to its VPN service only after the answer.
        if [ "$(vpn_starts)" -gt "$starts" ]; then
            # The app writes the answer down in the background, and at the latest when it leaves the screen. Closed
            # before that, it would ask again.
            adb shell input keyevent KEYCODE_HOME
            sleep 5
            adb shell am force-stop "$PACKAGE"
            return 0
        fi
        # "No"
        if place=$(node_place notification-question 'خیر'); then
            # shellcheck disable=SC2086
            adb shell input tap $place
        fi
    done
    preview "the app at its question about notifications"
    fail "The app's question about notifications could not be answered"
}

vpn_starts() { adb logcat -d -s AmneziaActivity:D | grep -c 'Start VPN service' || true; }

# connect_and_leave NAME: starts the app afresh, presses its connect button and goes to Android's home screen.
connect_and_leave() {
    adb shell am force-stop "$PACKAGE"
    adb shell am start -W -n "$ACTIVITY" > "$EVIDENCE/start.txt"
    grep -q 'Status: ok' "$EVIDENCE/start.txt" || fail "Android could not start the app again"
    wait_for_ring "$1" off
    # shellcheck disable=SC2086
    adb shell input tap $RING
    sleep 5
    adb shell input keyevent KEYCODE_HOME
    sleep 5
    if internet; then fail "The app did not start to connect"; fi
}

# The names of the VPN interfaces on the emulator. "tunl0", which Android's kernel may have by itself, is not one.
vpn_interfaces() { adb shell ip -o link | tr -d '\r' | grep -oE '^[0-9]+: tun[0-9]+' | tr '\n' ' ' || true; }

# gives_up NAME SECONDS: with a server that is silent, presses the home page's connect button. The app must say after
# SECONDS that the server does not answer. The internet must work all the time, because there is no VPN before the answer.
gives_up() {
    local started vpn
    vpn=$(vpn_interfaces)
    [ -z "$vpn" ] || fail "The connection before has left its VPN interface: $vpn"
    sudo docker pause "coco-ci-$1" > /dev/null
    # shellcheck disable=SC2086
    adb shell input tap $RING
    started=$SECONDS
    sleep 10
    vpn=$(vpn_interfaces)
    [ -z "$vpn" ] || fail "There is a VPN before the server has answered: $vpn"
    internet || fail "The internet is gone while the app waits for the server"
    [ "$2" -lt 40 ] || sleep $(($2 - 20 - SECONDS + started))
    # "server" and "answer", from the message of error 706
    wait_for_text "$1-gives-up" 'سرور' 'پاسخ'
    echo "The message was there after at most $((SECONDS - started)) seconds"
    [ $((SECONDS - started)) -ge "$2" ] || fail "The app gave up too early"
    internet || fail "The internet is gone after the message"
    check_app
    # Closes the message
    adb shell input keyevent KEYCODE_BACK
    wait_for_ring "$1-gave-up-page" off
    sudo docker unpause "coco-ci-$1" > /dev/null
}

# On a new network with a silent server, XRay must say that it reconnects and then that the server does not answer, keep the
# traffic inside the VPN, and go on by itself when the server is back.
check_xray_new_network() {
    local back=
    if internet; then fail "The test's web server answers through the tunnel, so it proves nothing"; fi
    adb shell ip -o link
    [ -n "$(vpn_interfaces)" ] || fail "The VPN interface cannot be found while the app is connected"
    sudo docker pause coco-ci-xray > /dev/null
    adb shell svc wifi disable
    # Longer than the limit of a first connection
    sleep 45
    # "server" and "answer", from the message of error 717
    wait_for_text "$1-no-answer" 'سرور' 'پاسخ'
    # Closes the message
    adb shell input keyevent KEYCODE_BACK
    says_reconnecting
    in_vpn 2000 10.0.2.2 || fail "The shell has another route than expected while the server is silent"
    if internet; then fail "Traffic goes around the VPN while the server is silent"; fi
    sudo docker unpause coco-ci-xray > /dev/null
    for _ in $(seq 30); do
        if through_tunnel 192.31.196.1 "$FIXTURE/xray-answer"; then back=yes; break; fi
        sleep 2
    done
    [ -n "$back" ] || fail "No traffic through the tunnel after the server is back"
    sleep 15
    adb shell dumpsys notification --noredact > "$EVIDENCE/notifications.txt"
    if grep -q 'در حال اتصال دوباره' "$EVIDENCE/notifications.txt"; then fail "The app still says that it reconnects"; fi
    wait_for_ring "$1-server-back-page" on
    adb shell svc wifi enable
    sleep 15
    through_tunnel 192.31.196.1 "$FIXTURE/xray-answer" || fail "No traffic through the tunnel back on Wi-Fi"
}

echo "Amnezia's gateway is not in the app"
# The settings key beside the address in the source shows that the search works.
[ "$(library_lines Conf/gatewayEndpoint)" -gt 0 ] || fail "Text cannot be found in the app's libraries"
[ "$(library_lines gw.amnezia.org)" -eq 0 ] || fail "The app holds the address of Amnezia's gateway"

echo "Persian system language"
wait_for_boot
adb root > /dev/null
adb wait-for-device
adb shell setprop persist.sys.locale fa-IR
adb shell 'setprop sys.boot_completed 0; stop; start'
wait_for_boot
[ "$(adb shell getprop persist.sys.locale | tr -d '\r')" = fa-IR ] || fail "The system language was not changed"

echo "Libraries"
GO_LIBRARIES=$(python3 -I "$HERE/android_libraries.py" "$APK") || fail "The APK's native libraries are not where they belong"

echo "Install"
adb install -r "$APK"
adb shell pm grant "$PACKAGE" android.permission.POST_NOTIFICATIONS
# Room for the whole run
adb logcat -G 16M
adb logcat -c

echo "Start"
adb shell am start -W -n "$ACTIVITY" | tee "$EVIDENCE/start.txt"
grep -q 'Status: ok' "$EVIDENCE/start.txt" || fail "Android could not start the app"
PID=$(app_pid)
[ -n "$PID" ] || fail "The app stopped right after its start"

echo "First page"
drawn=
for _ in $(seq 30); do
    sleep 3
    [ "$(app_pid)" = "$PID" ] || fail "The app stopped or restarted while starting"
    # Android's own splash screen shows the app icon, so it must be gone before a picture counts.
    adb shell dumpsys window windows > "$EVIDENCE/windows.txt"
    if grep -q "Splash Screen $PACKAGE" "$EVIDENCE/windows.txt"; then continue; fi
    adb exec-out screencap > "$EVIDENCE/screen.raw"
    if python3 -I "$HERE/android_screen.py" page "$EVIDENCE/screen.raw"; then drawn=yes; break; fi
done
adb exec-out screencap -p > "$EVIDENCE/first-page.png"
preview "the first page"
[ -n "$drawn" ] || fail "The app's window stayed blank"

echo "Libraries of the screen process"
# Libraries written in Go belong to the VPN service processes; two of them here make the app crash now and then.
adb shell cat "/proc/$PID/maps" > "$EVIDENCE/maps.txt"
grep -q libQt6Core "$EVIDENCE/maps.txt" || fail "The app's list of libraries could not be read"
for library in $GO_LIBRARIES; do
    if grep -qF "/$library" "$EVIDENCE/maps.txt"; then fail "The screen process loaded $library"; fi
done

echo "Second page"
# The first page has only a logo and one button, too little for text recognition.
tap_button start
# "connection" and "key", from PageSetupWizardConfigSource.qml
wait_for_text second-page 'اتصال' 'کلید'

echo "Stays up"
sleep 20
check_app

echo "The QR code scanner"
# The emulator's camera shows no code; this shows that the scanner opens, gets pictures and can work on them.
adb shell pm grant "$PACKAGE" android.permission.CAMERA
adb shell am start -W -n "$PACKAGE/org.amnezia.vpn.CameraActivity"
scanning=
for _ in $(seq 20); do
    sleep 2
    if adb logcat -d | grep -q 'The QR code scanner reads pictures'; then scanning=yes; break; fi
done
preview "the QR code scanner"
[ -n "$scanning" ] || fail "The QR code scanner reads no pictures"
check_app
grep -q CameraActivity "$EVIDENCE/focus.txt" || fail "The QR code scanner is not in front"
adb shell input keyevent KEYCODE_BACK
adb shell am start -W -n "$ACTIVITY" > /dev/null
sleep 3
check_app

echo "Refuses an OpenVPN file"
cat > "$EVIDENCE/openvpn-only.ovpn" <<'OVPN'
client
dev tun
proto udp
remote 192.0.2.10 1194
OVPN
open_file "$EVIDENCE/openvpn-only.ovpn"
# "protocol" and "device", from the message of error 909. Text recognition does not read every word there. No other page
# that could open here says "device". Nothing is tapped first: if the import page opened with its question whether to trust
# the file, it would wait there and the message would not come.
wait_for_text openvpn-refused 'OpenVPN' 'پروتکل' 'دستگاه'
check_app

echo "Connects with an AmneziaWG file"
# Android's own question before the first VPN connection, answered in advance
adb shell appops set "$PACKAGE" ACTIVATE_VPN allow
# Opened while the app is closed, as after a restart of the phone
adb shell am force-stop "$PACKAGE"
save_logs
connect_with awg "$FIXTURE/client.conf" 10.8.1.0 "$FIXTURE/answer"

echo "Ends a connection when the server does not answer"
sudo docker stop -t 2 coco-ci-awg > /dev/null
mkdir -p "$EVIDENCE/web"
python3 -I -m http.server 8123 --directory "$EVIDENCE/web" > /dev/null 2>&1 &
WEB=$!
wait_for_internet || fail "The emulator does not reach this machine without a VPN"
# shellcheck disable=SC2086
adb shell input tap $RING
sleep 10
if internet; then fail "The app did not start to connect"; fi
# "server" and "answer", from the message of error 706
wait_for_text no-answer 'سرور' 'پاسخ'
wait_for_internet || fail "The internet is not back after the message"
check_app

echo "Says so in a notification to a person who has left the app"
connect_and_leave no-answer-in-background
sleep 40
adb shell dumpsys notification --noredact > "$EVIDENCE/notifications.txt"
grep -q 'سرور پاسخ نداد' "$EVIDENCE/notifications.txt" || fail "No notification says that the server did not answer"
wait_for_internet || fail "The internet is not back after the notification"

echo "Says so in a notification when the app's process has ended while it was open"
adb shell am force-stop "$PACKAGE"
adb shell am start -W -n "$ACTIVITY" > "$EVIDENCE/start.txt"
grep -q 'Status: ok' "$EVIDENCE/start.txt" || fail "Android could not start the app again"
wait_for_ring app-ended off
# shellcheck disable=SC2086
adb shell input tap $RING
sleep 5
adb shell kill -9 "$(app_pid)"
sleep 5
if internet; then fail "The VPN service did not go on without the app"; fi
sleep 40
adb shell dumpsys notification --noredact > "$EVIDENCE/notifications.txt"
grep -q 'سرور پاسخ نداد' "$EVIDENCE/notifications.txt" || fail "No notification says that the server did not answer, after the app's end"
wait_for_internet || fail "The internet is not back after the notification"

echo "Keeps trying when the person has left the app and does not allow notifications"
adb shell am force-stop "$PACKAGE"
adb shell pm revoke "$PACKAGE" android.permission.POST_NOTIFICATIONS
refuse_notifications
wait_for_internet || fail "The internet is not back after the app was closed"
connect_and_leave no-notifications
# Longer than the limit
sleep 40
if internet; then fail "The app gave up although it could not tell the person"; fi
adb logcat -d -s AmneziaVpnService:W > "$FIXTURE/restart.txt"
grep -q 'The server does not answer, keep trying' "$FIXTURE/restart.txt" || fail "The app did not notice that the server is silent"
adb shell am force-stop "$PACKAGE"
wait_for_internet || fail "The internet is not back after the app was closed"
adb shell pm grant "$PACKAGE" android.permission.POST_NOTIFICATIONS

echo "Keeps trying when Android starts the service again, and one press ends it"
connect_and_leave service-restart
service=$(adb shell pidof "$PACKAGE:amneziaAwgService" | tr -d '\r' || true)
[ -n "$service" ] || fail "The VPN service ended before the test could stop its process"
# Android starts the service again only when it notices the end of the process before the end of the VPN's interface, and
# either can come first. netd reports the interface, so it is held until the end of the process has been noticed.
netd=$(adb shell pidof netd | tr -d '\r')
adb shell "kill -STOP $netd; kill -9 $service"
noticed=
for _ in $(seq 10); do
    if [ -n "$(adb logcat -d -b events -s am_proc_died | grep -F ",$service,")" ]; then noticed=yes; break; fi
    sleep 0.5
done
adb shell kill -CONT "$netd"
[ -n "$noticed" ] || fail "Android did not notice the end of the VPN service's process"
again=
for _ in $(seq 30); do
    sleep 2
    adb logcat -d > "$FIXTURE/restart.txt"
    if grep -q 'Start service again' "$FIXTURE/restart.txt"; then again=yes; break; fi
done
[ -n "$again" ] || fail "Android did not start the VPN service again"
# Longer than the limit of a connection that a person asked for
sleep 40
if internet; then fail "The VPN service gave up after Android had started it again"; fi
adb shell cmd statusbar expand-notifications
place=
for _ in $(seq 5); do
    sleep 3
    adb shell rm -f /sdcard/ui.xml
    adb shell uiautomator dump /sdcard/ui.xml > /dev/null || continue
    adb pull /sdcard/ui.xml "$EVIDENCE/notification.xml" > /dev/null || continue
    if place=$(python3 -I "$HERE/android_nodes.py" "$EVIDENCE/notification.xml" 'قطع اتصال'); then break; fi
    # A folded notification shows its button only after a tap on its arrow.
    if arrow=$(python3 -I "$HERE/android_nodes.py" "$EVIDENCE/notification.xml" android:id/expand_button 'در حال اتصال…'); then
        # shellcheck disable=SC2086
        adb shell input tap $arrow
    fi
done
preview "the notification"
[ -n "$place" ] || fail "The notification has no button to disconnect"
grep -q 'در حال اتصال' "$EVIDENCE/notification.xml" || fail "The notification does not say that it is connecting"
echo "Tap the notification's button at $place"
# shellcheck disable=SC2086
adb shell input tap $place
wait_for_internet || fail "The internet is not back after the notification's button"
adb shell cmd statusbar collapse
adb shell am force-stop "$PACKAGE"

echo "Connects with an XRay file"
connect_with xray "$FIXTURE/xray.json" 192.31.196.1 "$FIXTURE/xray-answer" check_xray_new_network

echo "Ends an XRay connection when the server does not answer"
gives_up xray 30
note_made_secrets

echo "Connects through the DNS tunnel"
RESOLVER=$(cat "$FIXTURE/dnstt-resolver")
[ "$(asked_from)" = "$RESOLVER" ] || fail "No answer from the server's machine before connecting"
connect_with dnstt "$FIXTURE/dnstt.vpn" 192.31.196.1 "$FIXTURE/dnstt-answer" check_routes
[ "$(asked_from)" = "$RESOLVER" ] || fail "No answer from the server's machine after disconnecting"

echo "Ends a DNS tunnel connection when the server does not answer"
gives_up dnstt 60
kill "$WEB"

echo "Connects through the DNS tunnel for one app only"
adb shell am force-stop "$PACKAGE"
# As SecureAppSettingsRepository::setVpnApps writes it: the shell, whose user id through_tunnel uses, is the only app
change_settings appsSplitTunnelingEnabled=true appsRouteMode=1 \
    'ForwardApps="@Variant(\0\0\0\x90\0\0\0\x44[{\"appName\":\"Shell\",\"appPath\":\"\",\"packageName\":\"com.android.shell\"}])"'
adb shell am start -W -n "$ACTIVITY" > /dev/null
PID=$(app_pid)
[ -n "$PID" ] || fail "The app stopped right after its start"
use_connection dnstt-one-app 192.31.196.1 "$FIXTURE/dnstt-answer" check_lost_server

echo "Shows a server's name as text"
# The name of a server holds an image tag, then a link. The app must not contact the image's address.
start_listener
for name in "<img src=\"http://10.0.2.2:$LISTENER_PORT/name\" width=\"40\" height=\"40\">" '<a href="x">link</a>'; do
    adb shell am force-stop "$PACKAGE"
    python3 -I - "$name" > "$EVIDENCE/name.vpn" <<'PY'
import base64, json, sys
server = {"description": sys.argv[1], "hostName": sys.argv[1], "defaultContainer": "amnezia-xray",
          "containers": [{"container": "amnezia-xray", "xray": {"last_config": "{}"}}]}
print("vpn://" + base64.urlsafe_b64encode(json.dumps(server).encode()).decode().rstrip("="), end="")
PY
    open_file "$EVIDENCE/name.vpn"
    wait_for_text name-import-page 'منابع'
    PID=$(app_pid)
    tap_button connect
    word=${name#<}
    wait_for_text "name-${word%% *}" "${word%%=*}"
    sleep 3
    check_app
    [ ! -s "$EVIDENCE/listener.txt" ] || fail "The app contacted the address in a server's name"
done
kill "$LISTENER"
echo "The names are on screen as they are, and their address was not contacted"

echo "Reads what the app and Android logged"
read_logs
# Without these lines, one from the app and the others from its VPN services, the check would have nothing to look at.
for line in 'AndroidVpnProtocol::start()' 'Start VPN connection' 'Run XRay' 'Start dnstt-client'; do
    grep -qF "$line" "$FIXTURE/logs" || fail "Missing in the logs: $line"
done
# Three of AmneziaWG, two of XRay, one of the DNS tunnel, and what the app made for its
# local proxies: four for each of the two XRay connections, two for each of the two DNS tunnel connections that reached XRay
[ "$(secrets | wc -l)" = 18 ] || fail "The connections have another number of secrets than expected"
if secrets | logs_hold; then fail "The logs do not pass the check"; fi
echo "Read $(wc -l < "$FIXTURE/logs") lines"
# The search has to find a secret when there is one: two made-up values, one in Android's log and one in the app's.
PLANTED_ANDROID=$(openssl rand -base64 32)
PLANTED_APP=$(openssl rand -base64 32)
adb shell "log -t CocoCi 'planted $PLANTED_ANDROID'; echo 'planted $PLANTED_APP' >> /data/data/$PACKAGE/cache/logs/amneziaVPN.log"
read_logs
logs_hold <<< "$PLANTED_ANDROID" || fail "The search does not find a value planted in Android's log"
logs_hold <<< "$PLANTED_APP" || fail "The search does not find a value planted in the app's log"

# Not a check: shows whether later tests can find buttons by name instead of by position.
if adb shell uiautomator dump /sdcard/ui.xml > /dev/null 2>&1; then
    adb pull /sdcard/ui.xml "$EVIDENCE/ui.xml" > /dev/null || true
    echo "What Android's accessibility tree shows:"
    grep -oE '(text|content-desc|class)="[^"]+"' "$EVIDENCE/ui.xml" | sort | uniq -c | head -40 || true
fi

echo "The app started, opened its second page in Persian, stayed up, refused an OpenVPN file, connected with an AmneziaWG, an XRay and a DNS tunnel file, and gave up on silent servers"
