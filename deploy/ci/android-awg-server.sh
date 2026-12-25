#!/usr/bin/env bash
# Starts a throwaway AmneziaWG server in Docker for the emulator test, from the files the app itself puts on a server
# (client/server_scripts/awg), and adds one client. Keys are made here and end with the machine; none is printed.
# Writes to $FIXTURE: client.conf, the file a user would import, and answer, the text that only the server's own
# address inside the tunnel gives ($AWG_SUBNET_IP, port 8000).
set -euo pipefail

: "${FIXTURE:?Set FIXTURE to a directory for the client file}"
SCRIPTS=$(cd "$(dirname "$0")/../../client/server_scripts/awg" && pwd)
mkdir -p "$FIXTURE"
umask 077

export CONTAINER_NAME=coco-ci-awg
# The emulator's name for the machine it runs on
export SERVER_IP_ADDRESS=${SERVER_IP_ADDRESS:-10.0.2.2}
export AWG_SERVER_PORT=55424 AWG_SUBNET_IP=10.8.1.0 WIREGUARD_SUBNET_CIDR=24 WIREGUARD_CLIENT_IP=10.8.1.1
export PRIMARY_DNS=1.1.1.1 SECONDARY_DNS=1.0.0.1 PERSISTENT_KEEPALIVE=25-35
# What AwgInstaller::generateAwgParameters chooses for a new server
export JUNK_PACKET_COUNT=5 JUNK_PACKET_MIN_SIZE=10 JUNK_PACKET_MAX_SIZE=50
export INIT_PACKET_JUNK_SIZE=12 RESPONSE_PACKET_JUNK_SIZE=12 COOKIE_REPLY_PACKET_JUNK_SIZE=12 TRANSPORT_PACKET_JUNK_SIZE=12
export INIT_PACKET_MAGIC_HEADER=1 RESPONSE_PACKET_MAGIC_HEADER=2 UNDERLOAD_PACKET_MAGIC_HEADER=3 TRANSPORT_PACKET_MAGIC_HEADER=4
export REKEY_AFTER_TIME=100-120 REKEY_TIMEOUT=3-7 REJECT_AFTER_TIME=150-180 KEEPALIVE_TIMEOUT=5-15
export MAX_HANDSHAKE_ATTEMPTS=15-20 RANDOM_TRAILERS=on DISABLE_COOKIES=on CONTENT_PADDING_ADDITION=
export SPECIAL_JUNK_1='<r 2><b 0x858000010001000000000669636c6f756403636f6d0000010001c00c000100010000105a00044d583737>'
export SPECIAL_JUNK_2='' SPECIAL_JUNK_3='' SPECIAL_JUNK_4='' SPECIAL_JUNK_5=''

# Puts the values above into a script, as SshSession::replaceVars does. Other $NAMES stay as they are.
fill() { perl -pe 's/\$([A-Z][A-Z0-9_]*)/exists $ENV{$1} ? $ENV{$1} : $&/ge' "$1"; }
in_server() { sudo docker exec -i "$CONTAINER_NAME" "$@"; }

echo "Image"
mkdir -p "$FIXTURE/image"
cp "$SCRIPTS/Dockerfile" "$FIXTURE/image/"
sudo docker build -q -t "$CONTAINER_NAME" "$FIXTURE/image"
sudo docker network inspect amnezia-dns-net > /dev/null 2>&1 || sudo docker network create amnezia-dns-net > /dev/null

echo "Server"
fill "$SCRIPTS/run_container.sh" | bash > /dev/null
HEADER_PROTECTION_KEY=$(in_server awg genkey)
export HEADER_PROTECTION_KEY
fill "$SCRIPTS/configure_container.sh" | in_server bash

echo "Client"
WIREGUARD_CLIENT_PRIVATE_KEY=$(in_server awg genkey)
WIREGUARD_SERVER_PUBLIC_KEY=$(in_server cat /opt/amnezia/awg/wireguard_server_public_key.key)
WIREGUARD_PSK=$(in_server cat /opt/amnezia/awg/wireguard_psk.key)
export WIREGUARD_CLIENT_PRIVATE_KEY WIREGUARD_SERVER_PUBLIC_KEY WIREGUARD_PSK
CLIENT_PUBLIC_KEY=$(in_server awg pubkey <<< "$WIREGUARD_CLIENT_PRIVATE_KEY")
printf '\n[Peer]\nPublicKey = %s\nPresharedKey = %s\nAllowedIPs = %s/32\n' \
    "$CLIENT_PUBLIC_KEY" "$WIREGUARD_PSK" "$WIREGUARD_CLIENT_IP" | in_server sh -c 'cat >> /opt/amnezia/awg/awg0.conf'
fill "$SCRIPTS/template.conf" | sed '/^[^=]*= *$/d' > "$FIXTURE/client.conf"

fill "$SCRIPTS/start.sh" | in_server sh -c 'cat > /opt/amnezia/start.sh'
sudo docker restart -t 2 "$CONTAINER_NAME" > /dev/null
for _ in $(seq 20); do
    if in_server awg show awg0 peers 2> /dev/null | grep -q .; then break; fi
    sleep 1
done
in_server awg show awg0 peers | grep -q . || { echo "The AmneziaWG server did not start" >&2; exit 1; }

# An address inside the container only: without the tunnel nothing on this machine or the emulator can reach it.
openssl rand -hex 16 > "$FIXTURE/answer"
in_server sh -c 'cat > /tmp/answer' < "$FIXTURE/answer"
sudo docker exec -d "$CONTAINER_NAME" nc -lk -s "$AWG_SUBNET_IP" -p 8000 -e cat /tmp/answer
echo "Ready"
