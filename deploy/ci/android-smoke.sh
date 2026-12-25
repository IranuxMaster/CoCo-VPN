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
    adb logcat -d > "$EVIDENCE/logcat.txt" 2>&1 || true
    adb shell dumpsys window windows > "$EVIDENCE/windows.txt" 2>&1 || true
    adb exec-out screencap -p > "$EVIDENCE/last-screen.png" 2>/dev/null || true
}
trap collect EXIT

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

# The app is still the same process, in front, and has not crashed.
check_app() {
    [ "$(app_pid)" = "$PID" ] || fail "The app stopped or restarted"
    adb shell dumpsys window > "$EVIDENCE/window-state.txt"
    grep mCurrentFocus "$EVIDENCE/window-state.txt" | tee "$EVIDENCE/focus.txt"
    grep -q "$PACKAGE" "$EVIDENCE/focus.txt" || fail "Another window is in front of the app"
    adb logcat -d -b crash > "$EVIDENCE/crash.txt"
    if grep -q "$PACKAGE" "$EVIDENCE/crash.txt"; then
        cat "$EVIDENCE/crash.txt"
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
        tesseract "$EVIDENCE/$name.png" - -l fas+eng > "$EVIDENCE/$name.txt" 2> /dev/null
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
    # Files pushed as root are not always noticed by Android's media index, so ask for a scan.
    adb shell content call --uri content://media/ --method scan_file --arg "/storage/emulated/0/Download/$name" || true
    for _ in $(seq 10); do
        id=$(adb shell "content query --uri content://media/external/file --projection _id --where \"_display_name='$name'\"" \
            | tr -d '\r' | sed -n 's/^Row: 0 _id=\([0-9]*\).*/\1/p')
        [ -z "$id" ] || break
        sleep 2
    done
    [ -n "$id" ] || { adb shell ls -l /sdcard/Download/; adb shell content query --uri content://media/external/file --projection _id:_display_name | tail -n 5; fail "Android did not list $name"; }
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

# True when the emulator reaches the address that exists only inside the VPN server.
through_tunnel() {
    timeout 20 adb shell "su shell nc -w 5 -W 5 10.8.1.0 8000" < /dev/null 2> /dev/null | tr -d '\r' > "$EVIDENCE/answer.txt" || true
    cmp -s "$EVIDENCE/answer.txt" "$FIXTURE/answer"
}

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

echo "Connects with an AmneziaWG file"
if through_tunnel; then fail "The server's inner address answers without a VPN, so it proves nothing"; fi
# Android's own question before the first VPN connection, answered in advance
adb shell appops set "$PACKAGE" ACTIVATE_VPN allow
# Opened while the app is closed, as after a restart of the phone
adb shell am force-stop "$PACKAGE"
open_file "$FIXTURE/client.conf"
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
    adb logcat -d | grep -E 'Vpn|VPN|Awg|Wireguard|AmneziaActivity' | grep -vi 'key' | tail -60 || true
    fail "No traffic through the tunnel"
fi
echo "Traffic goes through the tunnel"
wait_for_ring connected-page on
check_app

echo "Temporary: what each process loaded"
for p in $(adb shell pidof "$PACKAGE" "$PACKAGE:amneziaAwgService" | tr -d '\r'); do
    adb shell cat "/proc/$p/cmdline" | tr '\0' ' '; echo
    adb shell cat "/proc/$p/maps" | grep -oE 'lib(wg|ck|ovpn|rsapss|gojni)[^/ ]*\.so' | sort -u
done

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

echo "Refuses an OpenVPN file"
cat > "$EVIDENCE/openvpn-only.ovpn" <<'OVPN'
client
dev tun
proto udp
remote 192.0.2.10 1194
OVPN
open_file "$EVIDENCE/openvpn-only.ovpn"
# "trusted sources", from the warning of PageSetupWizardViewConfig.qml
wait_for_text import-page 'منابع'
tap_button connect
# From the message of error 909
wait_for_text openvpn-refused 'OpenVPN' 'پشتیبانی'
check_app

echo "Temporary: the OpenVPN service loads its libraries"
cat > /tmp/ovpn.sh <<'E'
am start-foreground-service -n site.iranux.cocovpn/org.amnezia.vpn.OpenVpnService --es VPN_CONFIG '{"protocol":"openvpn","description":"t","hostName":"10.0.2.2","openvpn_config_data":{"config":"client\ndev tun\nproto udp\nremote 10.0.2.2 1194\n"}}'
for i in $(seq 100); do
  p=$(pidof site.iranux.cocovpn:amneziaOpenVpnService); [ -n "$p" ] && cat /proc/$p/maps 2>/dev/null | grep -oE 'lib(wg|ck|ovpn|rsapss|gojni)[^/ ]*.so' | sort -u | tr '\n' ' '; sleep 0.1
done | sort | uniq -c
echo; logcat -d | grep -E 'LibraryLoader|OpenVpn' | tail -n 15
E
adb push /tmp/ovpn.sh /data/local/tmp/ovpn.sh > /dev/null; adb shell "sh /data/local/tmp/ovpn.sh 2>&1 | tr ' ' '\n' | sort | uniq -c | sort -rn | head -60; logcat -d | grep -E 'LibraryLoader|OpenVpn' | tail -n 20"

# Not a check: shows whether later tests can find buttons by name instead of by position.
if adb shell uiautomator dump /sdcard/ui.xml > /dev/null 2>&1; then
    adb pull /sdcard/ui.xml "$EVIDENCE/ui.xml" > /dev/null || true
    echo "What Android's accessibility tree shows:"
    grep -oE '(text|content-desc|class)="[^"]+"' "$EVIDENCE/ui.xml" | sort | uniq -c | head -40 || true
fi

echo "The app started, opened its second page in Persian, stayed up, refused an OpenVPN file and connected with an AmneziaWG file"
