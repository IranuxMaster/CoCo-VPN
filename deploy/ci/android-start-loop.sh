#!/usr/bin/env bash
# Temporary diagnosis: starts the app many times and, for each start in which its process died, prints which thread
# got the fatal signal, at which address and in which library. It uses kernel trace events, not a debugger, so
# the timing of the start hardly changes. $APK is the APK, $ROUNDS the number of starts.
set -uo pipefail
PACKAGE=site.iranux.cocovpn
ACTIVITY=$PACKAGE/org.amnezia.vpn.AmneziaActivity
ROUNDS=${ROUNDS:-90}
TRACE=/sys/kernel/tracing
adb wait-for-device
adb root > /dev/null; adb wait-for-device
until [ "$(adb shell getprop sys.boot_completed | tr -d '\r')" = 1 ]; do sleep 2; done
adb install -r "$APK" > /dev/null
adb shell pm grant "$PACKAGE" android.permission.POST_NOTIFICATIONS
adb logcat -G 8M
adb shell "echo 0 > $TRACE/tracing_on; echo 16384 > $TRACE/buffer_size_kb
echo 'sig==11' > $TRACE/events/signal/signal_generate/filter
echo 'sig==11' > $TRACE/events/signal/signal_deliver/filter
for e in signal/signal_generate signal/signal_deliver exceptions/page_fault_user; do
  echo 1 > $TRACE/events/\$e/enable && echo \"trace event \$e on\"
done"
cat > /tmp/maps.sh <<'M'
rm -f /data/local/tmp/maps.*
end=$(($(date +%s) + 4))
while [ "$(date +%s)" -lt "$end" ]; do
  for p in $(pidof site.iranux.cocovpn); do
    cat /proc/$p/maps > /data/local/tmp/new 2> /dev/null
    [ -s /data/local/tmp/new ] && mv /data/local/tmp/new /data/local/tmp/maps.$p
  done
done
M
adb push /tmp/maps.sh /data/local/tmp/maps.sh > /dev/null
bad=0
for i in $(seq "$ROUNDS"); do
    adb shell am force-stop "$PACKAGE"; sleep 1
    adb logcat -b all -c; adb shell dmesg -c > /dev/null
    adb shell "echo > $TRACE/trace; echo 1 > $TRACE/tracing_on"
    adb shell sh /data/local/tmp/maps.sh & maps=$!
    adb shell am start -W -n "$ACTIVITY" > /dev/null
    wait "$maps"
    adb shell "echo 0 > $TRACE/tracing_on"
    pid=$(adb logcat -d -b events | grep am_proc_died | grep -F "$PACKAGE" | sed -E 's/.*\[[0-9]+,([0-9]+),.*/\1/' | head -n 1)
    if [ -z "$pid" ]; then echo "round $i ok"; continue; fi
    bad=$((bad + 1)); echo "round $i DIED pid=$pid"
    [ "$bad" -gt 6 ] && continue
    adb shell cat "$TRACE/trace" > /tmp/trace.txt
    adb pull "/data/local/tmp/maps.$pid" /tmp/maps.txt > /dev/null 2>&1 || : > /tmp/maps.txt
    echo "--- signal events"; grep -E 'signal_(generate|deliver)' /tmp/trace.txt | tail -n 12
    python3 -I - "$pid" <<'P'
import re, sys
maps = []
for l in open('/tmp/maps.txt', errors='replace'):
    f = l.split(None, 5)
    a, b = (int(x, 16) for x in f[0].split('-'))
    maps.append((a, b, int(f[2], 16), f[5].strip() if len(f) > 5 else '[anon]', f[1]))
def where(x):
    for a, b, off, name, perm in maps:
        if a <= x < b:
            return f'{name} file offset {x - a + off:#x} ({perm})'
    return 'not in the last map that was read'
lines = open('/tmp/trace.txt', errors='replace').read().splitlines()
tids = []
for l in lines:
    m = re.match(r'\s*.*?-(\d+)\s+\[\d+\]', l)
    if m and 'signal_generate' in l and m[1] not in tids: tids.append(m[1])
for t in tids:
    print('--- last page faults of thread', t)
    for l in [l for l in lines if re.search(rf'-{t}\s+\[', l) and 'page_fault_user' in l][-4:]:
        print(l.strip())
        m = re.search(r'address=(\S+) ip=(\S+)', l)
        if m:
            for n, v in zip(('address', 'ip'), m.groups()):
                try: print('   ', n, where(int(v, 16)))
                except ValueError: print('   ', n, v)
print('--- app libraries in the process')
print('\n'.join(sorted({m[3] for m in maps if '/data/app/' in m[3]})))
P
    echo "--- kernel log"; adb shell dmesg | grep -iE 'segfault|traps|code:' | tail -n 5
    echo "--- app log"; adb logcat -d -b all --pid="$pid" | tail -n 12
done
echo "RESULT: $bad of $ROUNDS starts died"
