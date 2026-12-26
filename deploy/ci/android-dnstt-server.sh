#!/usr/bin/env bash
# Starts a throwaway DNS tunnel server in Docker for the emulator test, from the files the app itself puts on a server
# (client/server_scripts/dnstt). Keys are made here and end with the machine; none is printed.
# Writes to $FIXTURE: dnstt.vpn, the file a user would import; dnstt-id, the account's id in it; dnstt-resolver, the
# address of its resolver; and dnstt-answer, the text that only $TARGET_ADDRESS inside the server's container gives
# (port 8000). On the resolver's address, UDP port 5300 answers every question with the address it came from.
# The app asks the tunnel's server directly, as its own resolver: a resolver in between is what DnsttTunnelTest covers.
set -euo pipefail

: "${FIXTURE:?Set FIXTURE to a directory for the client file}"
SCRIPTS=$(cd "$(dirname "$0")/../../client/server_scripts/dnstt" && pwd)
mkdir -p "$FIXTURE"
umask 077

# See android-xray-server.sh
TARGET_ADDRESS=192.31.196.1
export CONTAINER_NAME=coco-ci-dnstt
export SERVER_IP_ADDRESS=${SERVER_IP_ADDRESS:-10.0.2.2}
export DNSTT_DOMAIN=t.coco-ci.example DNSTT_MTU=1232 DNSTT_FORWARD_PORT=8053

# Puts the values above into a script, as SshSession::replaceVars does. Other $NAMES stay as they are.
fill() { perl -pe 's/\$([A-Z][A-Z0-9_]*)/exists $ENV{$1} ? $ENV{$1} : $&/ge' "$1"; }
in_server() { sudo docker exec -i "$CONTAINER_NAME" "$@"; }

echo "Image"
mkdir -p "$FIXTURE/dnstt-image"
cp "$SCRIPTS/Dockerfile" "$FIXTURE/dnstt-image/"
sudo docker build -q -t "$CONTAINER_NAME" "$FIXTURE/dnstt-image"
sudo docker network inspect amnezia-dns-net > /dev/null 2>&1 || sudo docker network create amnezia-dns-net > /dev/null

echo "Server"
# The app runs the lines without the comments.
fill "$SCRIPTS/run_container.sh" | grep -v '^#' | bash > "$FIXTURE/dnstt-run.txt" || { cat "$FIXTURE/dnstt-run.txt"; exit 1; }
fill "$SCRIPTS/configure_container.sh" | in_server bash
# What XrayConfigurator::writeServerConfigForSetup writes for a DNS tunnel, and the profile the app makes for it
DNSTT_ID=$(in_server cat /opt/amnezia/xray/xray_uuid.key)
DNSTT_PUBLIC_KEY=$(in_server cat /opt/amnezia/dnstt/server.pub)
# The address the server listens on. 10.0.2.2 would be this machine's loopback address, where the tunnel does not listen.
RESOLVER=$(sudo docker inspect -f '{{(index (index .HostConfig.PortBindings "53/udp") 0).HostIp}}' "$CONTAINER_NAME")
export DNSTT_ID DNSTT_PUBLIC_KEY RESOLVER
python3 -I - "$FIXTURE" <<'PYTHON'
import json, os, sys
from pathlib import Path
value, folder = os.environ, Path(sys.argv[1])
account, port = value["DNSTT_ID"], int(value["DNSTT_FORWARD_PORT"])
stream = {"network": "tcp", "security": "none"}
(folder / "dnstt-server.json").write_text(json.dumps({
    "log": {"loglevel": "error"},
    "inbounds": [{"listen": "127.0.0.1", "port": port, "protocol": "vless", "streamSettings": stream,
                  "settings": {"clients": [{"id": account}], "decryption": "none"}}],
    "outbounds": [{"protocol": "freedom"}],
}))
client = {
    "log": {"loglevel": "error"},
    "inbounds": [{"listen": "127.0.0.1", "port": 10808, "protocol": "socks", "settings": {"udp": True}}],
    "outbounds": [{
        "protocol": "vless",
        "settings": {"vnext": [{"address": "127.0.0.1", "port": port, "users": [{"id": account, "encryption": "none"}]}]},
        "streamSettings": stream,
        "mux": {"enabled": True, "concurrency": 8, "xudpConcurrency": 16, "xudpProxyUDP443": "reject"},
    }],
    "dnstt": {"domain": value["DNSTT_DOMAIN"], "pubkey": value["DNSTT_PUBLIC_KEY"],
              "resolvers": [f"udp:{value['RESOLVER']}:53"]},
}
(folder / "dnstt.vpn").write_text(json.dumps({
    "containers": [{"container": "amnezia-dnstt", "dnstt": {
        "port": "53", "transport_proto": "udp", "last_config": json.dumps(client),
        "dnstt": {"domain": value["DNSTT_DOMAIN"], "mtu": value["DNSTT_MTU"], "pubkey": value["DNSTT_PUBLIC_KEY"]}}}],
    "defaultContainer": "amnezia-dnstt",
    "description": "DNS tunnel",
    "hostName": value["RESOLVER"],
    "dns1": value["RESOLVER"],
}))
(folder / "dnstt-resolver").write_text(value["RESOLVER"] + "\n")
(folder / "dnstt-id").write_text(account + "\n")
PYTHON
in_server sh -c 'cat > /opt/amnezia/xray/server.json' < "$FIXTURE/dnstt-server.json"

fill "$SCRIPTS/start.sh" | in_server sh -c 'cat > /opt/amnezia/start.sh'
sudo docker restart -t 2 "$CONTAINER_NAME" > /dev/null
running=
for _ in $(seq 20); do
    if in_server sh -c 'pidof dnstt-server && pidof xray' > /dev/null; then running=yes; break; fi
    sleep 1
done
[ -n "$running" ] || { echo "The DNS tunnel server did not start" >&2; exit 1; }

# An address inside the container only: without the tunnel nothing on this machine or the emulator can reach it.
openssl rand -hex 16 > "$FIXTURE/dnstt-answer"
in_server sh -c 'cat > /tmp/answer' < "$FIXTURE/dnstt-answer"
in_server ip address add "$TARGET_ADDRESS/32" dev lo
sudo docker exec -d "$CONTAINER_NAME" nc -lk -s "$TARGET_ADDRESS" -p 8000 -e cat /tmp/answer

# It runs until the machine ends.
nohup python3 -I -c 'import socket, sys
server = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
server.bind((sys.argv[1], 5300))
while True:
    client = server.recvfrom(512)[1]
    server.sendto((client[0] + "\n").encode(), client)' "$RESOLVER" > /dev/null 2>&1 &
echo "Ready"
