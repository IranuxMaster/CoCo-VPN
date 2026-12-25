#!/usr/bin/env bash
# Temporary diagnosis: starts each build many times in turn on one emulator, and says where a dying start failed.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
PACKAGE=site.iranux.cocovpn
ACTIVITY=$PACKAGE/org.amnezia.vpn.AmneziaActivity
CYCLES=${CYCLES:-25}
read -ra ARMS <<< "${ARMS:-main none none}"
TRACE=/sys/kernel/tracing
booted() { until [ "$(adb shell getprop sys.boot_completed 2> /dev/null | tr -d '\r')" = 1 ]; do sleep 2; done; }
adb wait-for-device; booted; adb root > /dev/null; sleep 2; adb wait-for-device; booted
adb logcat -G 8M
adb shell uname -a
adb shell "setenforce 0; echo 2 > /proc/sys/fs/suid_dumpable; echo '/data/local/tmp/core.%p' > /proc/sys/kernel/core_pattern
cat /proc/sys/kernel/core_pattern; for z in \$(pidof zygote64); do toybox ulimit -P \$z -c unlimited; grep core /proc/\$z/limits; done
cd /data/local/tmp; ulimit -c unlimited; sh -c 'kill -11 \$\$'; ls -l core.* ; rm -f core.*
echo 0 > $TRACE/tracing_on; echo 16384 > $TRACE/buffer_size_kb
echo 'sig==11||sig==23' > $TRACE/events/signal/signal_generate/filter
echo 'sig==11||sig==23' > $TRACE/events/signal/signal_deliver/filter
for e in signal/signal_generate signal/signal_deliver exceptions/page_fault_user; do
  echo 1 > $TRACE/events/\$e/enable && echo trace event \$e on
done"
declare -A starts bad mapped
for a in "${ARMS[@]}"; do starts[$a]=0; bad[$a]=0; mapped[$a]=; done
for cycle in $(seq "$CYCLES"); do for arm in "${ARMS[@]}"; do
    adb uninstall "$PACKAGE" > /dev/null 2>&1
    adb install -r "$APKS/emulator-test-apk-$arm/emulator-test-x86_64.apk" > /dev/null || { echo "::error::$arm not installed"; continue; }
    for kind in fresh data clear; do
        case $kind in data) adb shell am force-stop "$PACKAGE" ;; clear) adb shell pm clear "$PACKAGE" > /dev/null ;; esac
        [ "$kind" = data ] || adb shell pm grant "$PACKAGE" android.permission.POST_NOTIFICATIONS
        sleep 1
        adb logcat -b all -c; adb shell "rm -f /data/local/tmp/core.*; echo > $TRACE/trace; echo 1 > $TRACE/tracing_on"
        adb shell am start -W -n "$ACTIVITY" > /dev/null
        sleep 3
        adb shell "echo 0 > $TRACE/tracing_on"
        starts[$arm]=$((starts[$arm] + 1))
        if [ -z "${mapped[$arm]}" ]; then
            mapped[$arm]=yes; echo "$arm: VPN libraries in the screen process:"
            adb shell "cat /proc/\$(pidof $PACKAGE)/maps" | grep -oE 'lib(wg|ck|ovpn|rsapss|gojni)[^/ ]*\.so' | sort -u
        fi
        pid=$(adb logcat -d -b events | grep am_proc_died | grep -F ",$PACKAGE," | sed -E 's/.*\[[0-9]+,([0-9]+),.*/\1/' | head -n 1)
        [ -n "$pid" ] || continue
        bad[$arm]=$((bad[$arm] + 1)); echo "cycle $cycle $arm $kind DIED pid=$pid"
        [ "${bad[$arm]}" -le 4 ] || continue
        echo "--- signals"; adb shell cat "$TRACE/trace" > /tmp/trace.txt; grep -E 'signal_(generate|deliver)' /tmp/trace.txt | tail -n 14
        t=$(grep signal_generate /tmp/trace.txt | grep 'sig=11 ' | sed -E 's/^.*-([0-9]+) +\[.*/\1/' | head -n 1)
        [ -z "$t" ] || { echo "--- last page faults of thread $t"; grep -E -- "-$t +\[" /tmp/trace.txt | grep page_fault_user | tail -n 4; }
        adb shell ls -l /data/local/tmp/ | grep core
        rm -f /tmp/core
        if adb pull "/data/local/tmp/core.$pid" /tmp/core > /dev/null 2>&1; then
            python3 -I "$HERE/tmp_core.py" /tmp/core "$APKS/emulator-test-apk-$arm/sym" 2>&1 | cut -c1-330
        fi
        echo "--- tombstones"; adb logcat -d -b crash | head -n 40
    done
done; done
for a in "${ARMS[@]}"; do echo "RESULT $a: ${bad[$a]} of ${starts[$a]} starts died"; done
