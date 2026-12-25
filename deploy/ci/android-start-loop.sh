#!/usr/bin/env bash
# Temporary diagnosis: starts the app many times, half of them with empty data, and prints the log of each start
# in which the app's process ended. $APK is the APK, $ROUNDS the number of starts.
set -uo pipefail
PACKAGE=site.iranux.cocovpn
ACTIVITY=$PACKAGE/org.amnezia.vpn.AmneziaActivity
ROUNDS=${ROUNDS:-60}
adb wait-for-device
adb root > /dev/null; adb wait-for-device
until [ "$(adb shell getprop sys.boot_completed | tr -d '\r')" = 1 ]; do sleep 2; done
adb shell setprop persist.sys.locale fa-IR
adb shell 'setprop sys.boot_completed 0; stop; start'; sleep 5
until [ "$(adb shell getprop sys.boot_completed | tr -d '\r')" = 1 ]; do sleep 2; done
adb logcat -G 8M
declare -A starts=([fresh]=0 [data]=0 [clear]=0) bad=([fresh]=0 [data]=0 [clear]=0)
shown=0
for i in $(seq "$ROUNDS"); do
    case $((i % 3)) in
        1) kind=fresh; adb uninstall "$PACKAGE" > /dev/null 2>&1; adb install -r "$APK" > /dev/null
           adb shell pm grant "$PACKAGE" android.permission.POST_NOTIFICATIONS ;;
        2) kind=data; adb shell am force-stop "$PACKAGE" ;;
        0) kind=clear; adb shell pm clear "$PACKAGE" > /dev/null
           adb shell pm grant "$PACKAGE" android.permission.POST_NOTIFICATIONS ;;
    esac
    sleep 1
    adb logcat -b all -c
    adb shell am start -W -n "$ACTIVITY" > /tmp/start.txt
    sleep 4
    starts[$kind]=$((starts[$kind] + 1))
    died=$(adb logcat -d -b events | grep am_proc_died | grep -c "$PACKAGE")
    echo "round $i $kind $(grep -E 'LaunchState' /tmp/start.txt | tr -d '\r') died=$died"
    [ "$died" = 0 ] && continue
    bad[$kind]=$((bad[$kind] + 1))
    [ "$shown" -ge 4 ] && continue
    shown=$((shown + 1))
    adb shell dumpsys activity exit-info "$PACKAGE" | head -n 24
    for pid in $(adb logcat -d -b events | grep am_proc_start | grep -F ",$PACKAGE," | sed -E 's/.*\[[0-9]+,([0-9]+),.*/\1/' | head -n 2); do
        echo "--- process $pid"
        adb logcat -d -b all --pid="$pid" | head -n 170
    done
    adb logcat -d -b crash | head -n 80
done
for kind in fresh data clear; do echo "RESULT $kind: ${bad[$kind]} of ${starts[$kind]} starts died"; done
