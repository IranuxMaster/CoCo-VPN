#!/usr/bin/env bash
# Starts the CoCo VPN test APK on the running emulator, opens its second page and reads the Persian text there.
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

echo "Persian system language"
wait_for_boot
adb root > /dev/null
adb wait-for-device
adb shell setprop persist.sys.locale fa-IR
adb shell 'setprop sys.boot_completed 0; stop; start'
wait_for_boot
[ "$(adb shell getprop persist.sys.locale | tr -d '\r')" = fa-IR ] || fail "The system language was not changed"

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

echo "Second page"
# The first page has only a logo and one button, too little for text recognition.
adb exec-out screencap > "$EVIDENCE/screen.raw"
BUTTON=$(python3 -I "$HERE/android_screen.py" button "$EVIDENCE/screen.raw") || fail "The first page has no start button"
rm -f "$EVIDENCE/screen.raw"
echo "Tap the start button at $BUTTON"
# shellcheck disable=SC2086
adb shell input tap $BUTTON
readable=
for _ in $(seq 10); do
    sleep 3
    adb exec-out screencap -p > "$EVIDENCE/second-page.png"
    tesseract "$EVIDENCE/second-page.png" - -l fas > "$EVIDENCE/second-page.txt" 2> /dev/null
    # "connection" and "key", from PageSetupWizardConfigSource.qml
    if grep -q 'اتصال' "$EVIDENCE/second-page.txt" && grep -q 'کلید' "$EVIDENCE/second-page.txt"; then readable=yes; break; fi
done
grep -v '^[[:space:]]*$' "$EVIDENCE/second-page.txt" || true
preview "the second page"
[ -n "$readable" ] || fail "The second page did not open in Persian"

echo "Stays up"
sleep 20
[ "$(app_pid)" = "$PID" ] || fail "The app stopped or restarted after its second page"
adb shell dumpsys window > "$EVIDENCE/window-state.txt"
grep mCurrentFocus "$EVIDENCE/window-state.txt" | tee "$EVIDENCE/focus.txt"
grep -q "$PACKAGE" "$EVIDENCE/focus.txt" || fail "Another window is in front of the app"
adb logcat -d -b crash > "$EVIDENCE/crash.txt"
if grep -q "$PACKAGE" "$EVIDENCE/crash.txt"; then
    cat "$EVIDENCE/crash.txt"
    fail "The app crashed"
fi

# Not a check: shows whether later tests can find buttons by name instead of by position.
if adb shell uiautomator dump /sdcard/ui.xml > /dev/null 2>&1; then
    adb pull /sdcard/ui.xml "$EVIDENCE/ui.xml" > /dev/null || true
    echo "What Android's accessibility tree shows:"
    grep -oE '(text|content-desc|class)="[^"]+"' "$EVIDENCE/ui.xml" | sort | uniq -c | head -40 || true
fi

echo "The app started, opened its second page in Persian and stayed up"
