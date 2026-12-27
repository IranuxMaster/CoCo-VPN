#!/bin/sh
# Runs inside the small Linux guest of windows-openvpn.ps1 and makes it an OpenVPN server, from the files that CoCo puts
# on a server (client/server_scripts/openvpn/). No Docker and no SSH here: TunnelTrafficTest shows that part.
# "prepare" installs and configures everything and writes a client profile; "serve" runs the server until it is killed;
# "stop" ends OpenVPN only; "without-page" takes the page away;
# "other-network" starts it again with another tunnel network; "seen" says what arrived.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
scripts="$here/../../../client/server_scripts/openvpn"
work=/root/coco
trap '[ $? = 0 ] || tail -n 8 "$work"/apk.log "$work"/keys.log >&2 || true' EXIT

# The values that the app fills in, its defaults (client/core/utils/constants/protocolConstants.h, namespace openvpn).
export OPENVPN_PORT=1194 OPENVPN_TRANSPORT_PROTO=udp OPENVPN_CIPHER=AES-256-GCM OPENVPN_HASH=SHA512
export OPENVPN_SUBNET_IP=10.8.0.0 OPENVPN_SUBNET_MASK=255.255.255.0 OPENVPN_SUBNET_CIDR=24
export OPENVPN_TLS_AUTH='tls-auth /opt/amnezia/openvpn/ta.key 0'
export OPENVPN_NCP_DISABLE='' OPENVPN_ADDITIONAL_CLIENT_CONFIG=''
export OPENVPN_ADDITIONAL_SERVER_CONFIG="log $work/openvpn.log"
export PRIMARY_DNS=1.1.1.1 SECONDARY_DNS=1.0.0.1
export CONTAINER_NAME=guest EASYRSA_BATCH=1 PATH="/usr/share/easy-rsa:$PATH"
SERVER_IP_ADDRESS=$(ip -4 -o addr show dev eth0 | awk '{ sub("/.*", "", $4); print $4; exit }')
export SERVER_IP_ADDRESS

case "$1" in
prepare)
    mkdir -p "$work" /opt/amnezia/openvpn/clients
    for file in run_container.sh configure_container.sh start.sh template.ovpn; do tr -d '\r' < "$scripts/$file" > "$work/$file"; done
    if command -v apk > /dev/null; then
        # What the server's image installs, and Python for the web page.
        packages=$(tr -d '\r' < "$scripts/Dockerfile" | sed -n 's/^RUN apk add --no-cache //p')
        # shellcheck disable=SC2086
        apk add --no-cache $packages python3 > "$work/apk.log" 2>&1 || { sleep 10; apk add --no-cache $packages python3; }
    fi
    # The script that makes the server's keys, with "docker exec" running its command right here.
    cat > "$work/bin.sh" <<'EOF'
sudo() { if [ "$2" = exec ]; then shift 4; "$@"; fi; }
EOF
    bash -c '. "$1"; . "$2"' bash "$work/bin.sh" "$work/run_container.sh" > "$work/keys.log" 2>&1
    bash "$work/configure_container.sh"
    # A client as the app adds one (openVpnConfigurator.cpp).
    cd /opt/amnezia/openvpn
    {
        openssl req -new -newkey rsa:2048 -nodes -subj '/CN=guest-client' -keyout "$work/client.key" -out clients/client.req
        easyrsa import-req clients/client.req client
        easyrsa sign-req client client
    } >> "$work/keys.log" 2>&1
    PROFILE_CA=$(cat ca.crt) PROFILE_CERT=$(cat pki/issued/client.crt) PROFILE_KEY=$(cat "$work/client.key") PROFILE_TA=$(grep -v '^#' ta.key)
    export PROFILE_CA PROFILE_CERT PROFILE_KEY PROFILE_TA
    python3 -I - "$work/template.ovpn" "$work/client.ovpn" <<'EOF'
import os, re, sys
values = dict(os.environ, REMOTE_HOST=os.environ['SERVER_IP_ADDRESS'], OPENVPN_CA_CERT=os.environ['PROFILE_CA'],
              OPENVPN_CLIENT_CERT=os.environ['PROFILE_CERT'], OPENVPN_PRIV_KEY=os.environ['PROFILE_KEY'],
              OPENVPN_TA_KEY=os.environ['PROFILE_TA'])
text = open(sys.argv[1]).read()
open(sys.argv[2], 'w').write(re.sub(r'\$([A-Z_]+)', lambda name: values[name.group(1)], text))
EOF
    # Addresses that exist only in this guest. The profile's DNS servers are here too, so that names are answered here.
    for address in 203.0.113.10 203.0.113.11 1.1.1.1 1.0.0.1; do ip addr add "$address/32" dev lo; done
    # Counts what arrives for the web page, by the way it came, and web requests to other addresses from the tunnel.
    for way in tun0 eth0; do iptables -A INPUT -i "$way" -d 203.0.113.0/24; done
    iptables -t nat -A PREROUTING -i tun0 -p tcp --dport 80 ! -d 203.0.113.0/24
    ;;
serve)
    # With the server's own start script, which also sets its firewall rules and never ends.
    bash "$work/start.sh" > "$work/start.log" 2>&1 &
    # Nothing goes on from here: the guest's internet is that of the same Windows, and would come back into the tunnel.
    sleep 1
    iptables -I FORWARD -i tun0 -j DROP
    exec python3 -I "$here/target.py" "$work/requests.log"
    ;;
without-page)
    ip addr del 203.0.113.10/32 dev lo
    ;;
other-network)
    killall openvpn
    while pidof openvpn > /dev/null; do sleep 1; done
    cd /opt/amnezia/openvpn
    sed -i 's/^server 10\.8\.0\.0 /server 10.9.0.0 /' server.conf
    openvpn --config server.conf --daemon
    ;;
stop)
    killall openvpn
    ;;
seen)
    cat "$work/requests.log"
    iptables -L INPUT -v -n -x | awk '$NF == "203.0.113.0/24" { print "PACKETS", ($0 ~ / tun0 / ? "tunnel" : "direct"), $1 }'
    iptables -t nat -L PREROUTING -v -n -x | awk '/ tun0 / { print "PACKETS other", $1 }'
    ;;
esac
