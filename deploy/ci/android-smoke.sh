#!/usr/bin/env bash
# Starts the CoCo VPN test APK on the running emulator, opens its second page and reads the Persian text there,
# then opens an OpenVPN file, which the Android app must refuse.
# Called by .github/workflows/android-emulator.yml. $APK is the APK, $EVIDENCE a directory for logs and screenshots.
set -euo pipefail

: "${APK:?Set APK to the x86_64 test APK}"
: "${EVIDENCE:?Set EVIDENCE to a directory for logs and screenshots}"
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

# On a failure the job log also shows what Android did with the app: starts, ends and crashes of its processes.
explain() {
    echo "::group::Android's record of the app"
    adb logcat -d -b events 2> /dev/null | grep -E 'am_|wm_' | grep "$PACKAGE" | tail -n 40 || true
    adb logcat -d -b crash 2> /dev/null | tail -n 80 || true
    adb logcat -d -s ActivityManager:I ActivityTaskManager:I AndroidRuntime:E DEBUG:F libc:F 2> /dev/null | grep "$PACKAGE" | tail -n 40 || true
    echo "::endgroup::"
    echo "::group::Why Android says the app ended, and the app's own log"
    adb shell dumpsys activity exit-info "$PACKAGE" 2> /dev/null | head -n 60 || true
    local pid
    for pid in $(adb logcat -d -b events -s am_proc_start 2> /dev/null | grep -F ",$PACKAGE," | sed -E 's/.*\[[0-9]+,([0-9]+),.*/\1/' | tail -n 3); do
        echo "--- process $pid"
        adb logcat -d --pid="$pid" 2> /dev/null | tail -n 150 || true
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
adb push "$EVIDENCE/openvpn-only.ovpn" /sdcard/Download/openvpn-only.ovpn
# Android does not always notice a pushed file by itself.
adb shell content call --uri content://media/ --method scan_file --arg /storage/emulated/0/Download/openvpn-only.ovpn > /dev/null
FILE_ID=
for _ in $(seq 10); do
    FILE_ID=$(adb shell "content query --uri content://media/external/file --projection _id --where \"_display_name='openvpn-only.ovpn'\"" \
        | tr -d '\r' | sed -n 's/^Row: 0 _id=\([0-9]*\).*/\1/p')
    [ -z "$FILE_ID" ] || break
    sleep 2
done
[ -n "$FILE_ID" ] || fail "Android did not list the OpenVPN file"
# As the shell user: Android does not let root pass on the right to read a file.
adb shell "su shell am start -W --grant-read-uri-permission -a android.intent.action.VIEW \
    -d content://media/external/file/$FILE_ID -t application/octet-stream -n $PACKAGE/org.amnezia.vpn.ImportConfigActivity"
# "trusted sources", from the warning of PageSetupWizardViewConfig.qml
wait_for_text import-page 'منابع'
tap_button connect
# "protocol" and "device", from the message of error 909. Text recognition does not read every word there. If the file
# were imported, the home page would open: it can show the first two words as well, but it never says "device".
wait_for_text openvpn-refused 'OpenVPN' 'پروتکل' 'دستگاه'
check_app

# Not a check: shows whether later tests can find buttons by name instead of by position.
if adb shell uiautomator dump /sdcard/ui.xml > /dev/null 2>&1; then
    adb pull /sdcard/ui.xml "$EVIDENCE/ui.xml" > /dev/null || true
    echo "What Android's accessibility tree shows:"
    grep -oE '(text|content-desc|class)="[^"]+"' "$EVIDENCE/ui.xml" | sort | uniq -c | head -40 || true
fi

echo "The app started, opened its second page in Persian, stayed up and refused an OpenVPN file"
