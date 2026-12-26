#!/usr/bin/env bash
# Starts the CoCo VPN test APK on the running emulator, opens its second page and reads the Persian text there,
# then opens an OpenVPN file, which the Android app must refuse, and an AmneziaWG file, with which it must connect.
# Called by .github/workflows/android-emulator.yml. $APK is the APK, $EVIDENCE a directory for logs and screenshots,
# $FIXTURE the directory android-awg-server.sh filled.
set -euo pipefail

: "${APK:?Set APK to the x86_64 test APK}"
: "${EVIDENCE:?Set EVIDENCE to a directory for logs and screenshots}"
: "${FIXTURE:?Set FIXTURE to the directory of android-awg-server.sh}"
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

# The keys of $FIXTURE/client.conf in every form a log could hold: as in the file, as JSON writes them, and in hex.
key_forms() {
    local key
    sed -nE 's/^(PrivateKey|PresharedKey|HeaderProtectionKey) *= *//p' "$FIXTURE/client.conf" | while read -r key; do
        echo "$key"
        echo "${key//\//\\/}"
        base64 -d <<< "$key" | od -An -v -tx1 | tr -d ' \n'
        echo
    done | sort -u
}

# Cuts those keys out of what goes to the job log, which is public.
hide_keys() { KEYS=$(key_forms) perl -pe 'BEGIN { $k = join "|", map quotemeta, split /\n/, $ENV{KEYS} } s/$k/[key]/gi'; }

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

# Turns on the app's own "Enable logs" switch, in its settings file: with it the app logs the most. The app is closed.
# The date goes with it, because the app turns the switch off again 14 days after that date.
save_logs() {
    local file
    file=$(adb shell "grep -rl '^\\[Conf\\]' /data/data/$PACKAGE/files" | tr -d '\r')
    [ "$(wc -w <<< "$file")" = 1 ] || fail "Expected one settings file of the app, found: $file"
    # Written into the same file, so that it still belongs to the app.
    adb shell "sed 's/^\\[Conf\\]\$/&\\nsaveLogs=true\\nlogEnableDate=$(date +%FT%T)/' '$file' > /data/local/tmp/settings && cat /data/local/tmp/settings > '$file'"
    adb shell "grep -qx saveLogs=true '$file'" || fail "The log switch was not saved"
}

# True when the emulator reaches the address that exists only inside the VPN server.
through_tunnel() {
    timeout 20 adb shell "su shell nc -w 5 -W 5 10.8.1.0 8000" < /dev/null 2> /dev/null | tr -d '\r' > "$EVIDENCE/answer.txt" || true
    cmp -s "$EVIDENCE/answer.txt" "$FIXTURE/answer"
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
if through_tunnel; then fail "The server's inner address answers without a VPN, so it proves nothing"; fi
# Android's own question before the first VPN connection, answered in advance
adb shell appops set "$PACKAGE" ACTIVATE_VPN allow
# Opened while the app is closed, as after a restart of the phone
adb shell am force-stop "$PACKAGE"
save_logs
open_file "$FIXTURE/client.conf"
# "trusted sources", from the warning of PageSetupWizardViewConfig.qml
wait_for_text awg-import-page 'منابع'
PID=$(app_pid)
[ -n "$PID" ] || fail "The app stopped while opening the file"
tap_button connect
wait_for_ring home-page off
# shellcheck disable=SC2086
adb shell input tap $RING
connected=
for _ in $(seq 15); do
    if through_tunnel; then connected=yes; break; fi
    sleep 2
done
adb shell dumpsys connectivity > "$EVIDENCE/connectivity.txt" || true
if [ -z "$connected" ]; then
    preview "the app without a connection"
    sudo docker exec coco-ci-awg awg show awg0 | grep -E 'handshake|transfer' || echo "The server saw no handshake"
    adb logcat -d | grep -E 'Vpn|VPN|Awg|Wireguard|AmneziaActivity' | tail -60 | hide_keys || true
    fail "No traffic through the tunnel"
fi
echo "Traffic goes through the tunnel"
wait_for_ring connected-page on
check_app

echo "Disconnects"
# shellcheck disable=SC2086
adb shell input tap $RING
for _ in $(seq 10); do
    sleep 2
    if ! through_tunnel; then connected=; break; fi
done
[ -z "$connected" ] || fail "The tunnel still works after disconnecting"
wait_for_ring disconnected-page off
check_app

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
adb logcat -d > "$FIXTURE/logs"
adb shell "cat /data/data/$PACKAGE/cache/logs/*.log" >> "$FIXTURE/logs" || fail "The app wrote no log file"
# Without these lines, one from the app and one from its VPN service, the check would have nothing to look at.
for line in 'AndroidVpnProtocol::start()' 'Start VPN connection'; do
    grep -qF "$line" "$FIXTURE/logs" || fail "Missing in the logs: $line"
done
key_forms > "$FIXTURE/keys"
[ "$(wc -l < "$FIXTURE/keys")" -ge 6 ] || fail "The connection file has fewer keys than expected"
if grep -qiFf "$FIXTURE/keys" "$FIXTURE/logs"; then fail "The logs do not pass the check"; fi
echo "Read $(wc -l < "$FIXTURE/logs") lines"

# Not a check: shows whether later tests can find buttons by name instead of by position.
if adb shell uiautomator dump /sdcard/ui.xml > /dev/null 2>&1; then
    adb pull /sdcard/ui.xml "$EVIDENCE/ui.xml" > /dev/null || true
    echo "What Android's accessibility tree shows:"
    grep -oE '(text|content-desc|class)="[^"]+"' "$EVIDENCE/ui.xml" | sort | uniq -c | head -40 || true
fi

echo "The app started, opened its second page in Persian, stayed up, refused an OpenVPN file and connected with an AmneziaWG file"
