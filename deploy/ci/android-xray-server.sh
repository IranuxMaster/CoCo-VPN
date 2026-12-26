#!/usr/bin/env bash
# Starts a throwaway XRay server (VLESS with Reality) in Docker for the emulator test, from the files the app itself puts
# on a server (client/server_scripts/xray). Keys are made here and end with the machine; none is printed.
# Writes to $FIXTURE: xray.json, the file a user would import, and xray-answer, the text that only $TARGET_ADDRESS
# inside the server's container gives (port 8000).
set -euo pipefail

: "${FIXTURE:?Set FIXTURE to a directory for the client file}"
SCRIPTS=$(cd "$(dirname "$0")/../../client/server_scripts/xray" && pwd)
mkdir -p "$FIXTURE"
umask 077

# XRay does not let VPN users reach private addresses, so this is one of the AS112 sink network (RFC 7535), which no real
# service uses; it exists only inside the container. android-smoke.sh asks for it.
TARGET_ADDRESS=192.31.196.1
export CONTAINER_NAME=coco-ci-xray
# The emulator's name for the machine it runs on
export SERVER_IP_ADDRESS=${SERVER_IP_ADDRESS:-10.0.2.2}
export XRAY_SERVER_PORT=8443
# The site the app chooses for a new server
export XRAY_SITE_NAME=${XRAY_SITE_NAME:-www.googletagmanager.com}

# Puts the values above into a script, as SshSession::replaceVars does. Other $NAMES stay as they are.
fill() { perl -pe 's/\$([A-Z][A-Z0-9_]*)/exists $ENV{$1} ? $ENV{$1} : $&/ge' "$1"; }
in_server() { sudo docker exec -i "$CONTAINER_NAME" "$@"; }

echo "Image"
mkdir -p "$FIXTURE/xray-image"
cp "$SCRIPTS/Dockerfile" "$FIXTURE/xray-image/"
sudo docker build -q -t "$CONTAINER_NAME" "$FIXTURE/xray-image"
sudo docker network inspect amnezia-dns-net > /dev/null 2>&1 || sudo docker network create amnezia-dns-net > /dev/null

echo "Server"
fill "$SCRIPTS/run_container.sh" | bash > /dev/null
in_server bash < "$SCRIPTS/configure_container.sh"
XRAY_CLIENT_ID=$(in_server cat /opt/amnezia/xray/xray_uuid.key)
XRAY_SHORT_ID=$(in_server cat /opt/amnezia/xray/xray_short_id.key)
XRAY_PUBLIC_KEY=$(in_server cat /opt/amnezia/xray/xray_public.key)
XRAY_PRIVATE_KEY=$(in_server cat /opt/amnezia/xray/xray_private.key)
export XRAY_CLIENT_ID XRAY_SHORT_ID XRAY_PUBLIC_KEY XRAY_PRIVATE_KEY
# What XrayConfigurator::writeServerConfigForSetup writes for a new server
python3 -I - <<'PYTHON' | in_server sh -c 'cat > /opt/amnezia/xray/server.json'
import json, os
value = os.environ
print(json.dumps({
    "log": {"loglevel": "error"},
    "inbounds": [{
        "port": int(value["XRAY_SERVER_PORT"]),
        "protocol": "vless",
        "settings": {"clients": [{"id": value["XRAY_CLIENT_ID"], "flow": "xtls-rprx-vision"}], "decryption": "none"},
        "streamSettings": {
            "network": "tcp",
            "security": "reality",
            "realitySettings": {
                "dest": value["XRAY_SITE_NAME"] + ":443",
                "fingerprint": "chrome",
                "privateKey": value["XRAY_PRIVATE_KEY"],
                "serverNames": [value["XRAY_SITE_NAME"]],
                "shortIds": [value["XRAY_SHORT_ID"]],
            },
        },
    }],
    "outbounds": [{"protocol": "freedom"}],
}))
PYTHON

echo "Client"
# With more in its log than the app asks for, so that a failed run says why
fill "$SCRIPTS/template.json" | sed 's/"loglevel": "error"/"loglevel": "info"/' > "$FIXTURE/xray.json"
grep -q '"loglevel": "info"' "$FIXTURE/xray.json"
python3 -I -m json.tool "$FIXTURE/xray.json" > /dev/null

fill "$SCRIPTS/start.sh" | in_server sh -c 'cat > /opt/amnezia/start.sh'
sudo docker restart -t 2 "$CONTAINER_NAME" > /dev/null
listening=
for _ in $(seq 20); do
    if in_server nc -z 127.0.0.1 "$XRAY_SERVER_PORT"; then listening=yes; break; fi
    sleep 1
done
[ -n "$listening" ] || { echo "The XRay server did not start" >&2; exit 1; }

# An address inside the container only: without the tunnel nothing on this machine or the emulator can reach it.
openssl rand -hex 16 > "$FIXTURE/xray-answer"
in_server sh -c 'cat > /tmp/answer' < "$FIXTURE/xray-answer"
in_server ip address add "$TARGET_ADDRESS/32" dev lo
sudo docker exec -d "$CONTAINER_NAME" sh -c "while nc -lN $TARGET_ADDRESS 8000 < /tmp/answer; do :; done"

# First without the app: the same file, on this machine, through the port the emulator uses. A failure here is one of the
# server or of the site it borrows its handshake from, not of the app.
echo "Check with a client on this machine"
CLIENT_NAME=coco-ci-xray-client
python3 -I - "$FIXTURE/xray.json" <<'PYTHON' > "$FIXTURE/xray-check.json"
import json, sys
config = json.load(open(sys.argv[1]))
config["log"]["loglevel"] = "debug"
config["outbounds"][0]["settings"]["vnext"][0]["address"] = "127.0.0.1"
print(json.dumps(config))
PYTHON
sudo docker run -d --network host --name "$CLIENT_NAME" --entrypoint sleep "$CONTAINER_NAME" 600 > /dev/null
in_client() { sudo docker exec -i "$CLIENT_NAME" "$@"; }
in_client sh -c 'cat > /tmp/client.json' < "$FIXTURE/xray-check.json"
sudo docker exec -d "$CLIENT_NAME" sh -c 'xray -config /tmp/client.json > /tmp/client.log 2>&1'
answered=
for _ in $(seq 5); do
    sleep 2
    in_client timeout 15 nc -w 10 -X 5 -x 127.0.0.1:10808 "$TARGET_ADDRESS" 8000 < /dev/null > "$FIXTURE/xray-check-answer" || true
    if cmp -s "$FIXTURE/xray-check-answer" "$FIXTURE/xray-answer"; then answered=yes; break; fi
done
if [ -z "$answered" ]; then
    hide() { KEYS="$XRAY_CLIENT_ID|$XRAY_SHORT_ID|$XRAY_PUBLIC_KEY|$XRAY_PRIVATE_KEY" perl -pe 's/$ENV{KEYS}/[key]/g'; }
    echo "The client's log:"
    in_client tail -n 30 /tmp/client.log | hide
    echo "The site, seen from the server's container:"
    in_server curl -sS -o /dev/null -m 10 -w '%{http_code} from %{remote_ip}\n' "https://$XRAY_SITE_NAME" 2>&1 || true
    echo "The server, started again with a full log:"
    in_server sh -c 'sed "s/\"loglevel\": \"error\"/\"loglevel\": \"debug\"/; s/\"fingerprint\"/\"show\": true, &/" /opt/amnezia/xray/server.json > /tmp/debug.json; killall xray'
    sudo docker exec -d "$CONTAINER_NAME" sh -c 'xray -config /tmp/debug.json > /tmp/debug.log 2>&1'
    sleep 2
    in_client timeout 15 nc -w 10 -X 5 -x 127.0.0.1:10808 "$TARGET_ADDRESS" 8000 < /dev/null || true
    in_server tail -n 80 /tmp/debug.log | grep -vE 'AuthKey|ShortId' | hide
    echo "The XRay server gives no data to a client on this machine" >&2
    exit 1
fi
sudo docker rm -f "$CLIENT_NAME" > /dev/null
rm -f "$FIXTURE/xray-check.json" "$FIXTURE/xray-check-answer"
echo "Ready"
