#!/usr/bin/env bash
# TEMPORARY: removes VPN libraries from the APK and reads what the app says when it connects. Runs after android-smoke.sh.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); PACKAGE=site.iranux.cocovpn
OUT=$EVIDENCE/missing; mkdir -p "$OUT"
TOOLS=$(ls -d "$ANDROID_HOME"/build-tools/* | sort -V | tail -1)
keytool -genkeypair -keystore "$OUT/k.jks" -storepass temporary -keypass temporary -alias t -keyalg RSA -validity 3 -dname CN=t 2> /dev/null
KEY=$(openssl rand -base64 32); PUB=$(openssl rand -base64 32)
printf '[Interface]\nPrivateKey = %s\nAddress = 10.9.9.2/32\nDNS = 1.1.1.1\n[Peer]\nPublicKey = %s\nAllowedIPs = 0.0.0.0/0\nEndpoint = 192.0.2.10:51820\n' "$KEY" "$PUB" > "$OUT/wg.conf"
cat > "$OUT/xray.json" <<J
{"log":{"loglevel":"error"},"inbounds":[{"listen":"127.0.0.1","port":10808,"protocol":"socks","settings":{"udp":true}}],
"outbounds":[{"protocol":"vless","settings":{"vnext":[{"address":"192.0.2.10","port":443,"users":[{"id":"$(cat /proc/sys/kernel/random/uuid)","encryption":"none"}]}]},"streamSettings":{"network":"tcp","security":"none"}}]}
J
picture() {
    adb exec-out screencap -p > "$OUT/$1.png"; tesseract "$OUT/$1.png" - -l fas+eng 2> /dev/null | grep -v '^[[:space:]]*$'
    adb exec-out screencap > "$OUT/s.raw"; echo "Picture of $1 (base64 PNG):"; python3 -I "$HERE/android_screen.py" preview "$OUT/s.raw"
}
tap() {
    local place
    for _ in $(seq 15); do
        sleep 2; adb exec-out screencap > "$OUT/s.raw"
        if place=$(python3 -I "$HERE/android_screen.py" "$1" "$OUT/s.raw"); then
            # shellcheck disable=SC2086
            set -- $place; echo "tap $1 $2"; adb shell input tap "$1" "$2"; return 0
        fi
    done
    echo "nothing to tap: $1"; return 1
}
open_file() {
    local name id=; name=$(basename "$1"); adb push "$1" "/sdcard/Download/$name" > /dev/null
    adb shell content call --uri content://media/ --method scan_file --arg "/storage/emulated/0/Download/$name" > /dev/null
    for _ in $(seq 10); do
        id=$(adb shell "content query --uri content://media/external/file --projection _id --where \"_display_name='$name'\"" | tr -d '\r' | sed -n 's/^Row: 0 _id=\([0-9]*\).*/\1/p')
        [ -z "$id" ] || break; sleep 2
    done
    adb shell "su shell am start -W --grant-read-uri-permission -a android.intent.action.VIEW -d content://media/external/file/$id -t application/octet-stream -n $PACKAGE/org.amnezia.vpn.ImportConfigActivity" | grep Status
}
code=0
for build in new; do
    apk=$OUT/$build.apk
    if [ $build = old ]; then cp "$OLD_APK" "$OUT/u.apk"; else cp "$APK" "$OUT/u.apk"; fi
    zip -q -d "$OUT/u.apk" 'lib/*/libwg-go.so' 'lib/*/libgojni.so' 'META-INF/*' || true
    "$TOOLS/zipalign" -f -p 4 "$OUT/u.apk" "$apk"
    "$TOOLS/apksigner" sign --ks "$OUT/k.jks" --ks-pass pass:temporary "$apk"
    unzip -l "$apk" | grep -cE 'libwg-go|libgojni'
    adb uninstall $PACKAGE; adb install "$apk"
    for file in wg.conf xray.json; do
        echo "=== $build $file"
        adb shell pm clear $PACKAGE; adb shell pm grant $PACKAGE android.permission.POST_NOTIFICATIONS; adb shell appops set $PACKAGE ACTIVATE_VPN allow
        adb logcat -c; open_file "$OUT/$file"; sleep 12
        tap button; tap ring
        text=; for _ in 1 2 3 4; do sleep 2; text=$(picture "$build-$file"); if grep -q 'ErrorCode\|خطا\|بارگذاری' <<< "$text"; then break; fi; done
        printf '%s\n' "$text"
        found=no; if grep -q 'بارگذاری' <<< "$text"; then found=yes; fi
        echo "RESULT $build $file: new message on the screen: $found"
        adb logcat -d | grep -E 'LibraryLoader|AmneziaVpnService|AmneziaActivity|Android event|VpnProtocol|FATAL|UnsatisfiedLink|LinkageError|Process site' | grep -v 'base64' | tail -30
        [ $build = old ] || [ $found = yes ] || code=1
    done
done


reach() {
    local h=$1 p=$2 out
    out=$(timeout 25 adb shell "su shell sh -c 'echo x | nc -w 6 -W 6 $h $p > /dev/null 2>&1; echo rc=\$?'" | tr -d '\r')
    echo "reach $h:$p $out"
}
adb uninstall $PACKAGE; adb install "$APK"
adb shell pm grant $PACKAGE android.permission.POST_NOTIFICATIONS; adb shell appops set $PACKAGE ACTIVATE_VPN allow
(cd "$OUT" && exec python3 -I -m http.server 8123 > /dev/null 2>&1) & web=$!
sleep 1; echo "=== internet before"; reach 10.0.2.2 8123; reach 1.1.1.1 443
open_file "$OUT/wg.conf"; sleep 12; tap button; tap ring; sleep 6
echo "=== internet while connecting"; reach 10.0.2.2 8123; reach 1.1.1.1 443; reach 10.0.2.2 8123
adb shell ip rule | head -30; adb shell dumpsys connectivity | grep -m3 'VPN'
adb shell am force-stop $PACKAGE; sleep 5
echo "=== internet after"; reach 10.0.2.2 8123; reach 1.1.1.1 443
kill $web
exit $code
