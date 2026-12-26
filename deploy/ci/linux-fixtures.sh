#!/usr/bin/env bash
# Turns this throwaway Linux machine into the server the tests need: an SSH account that may run Docker (the
# "self-hosted server") and a DNS resolver that sends the tunnel's domain to it. For CI virtual machines only: it
# changes system settings and is never undone. Prints no secrets; everything the tests need goes into $COCO_CI_DIR/env.
set -euo pipefail

: "${COCO_CI_DIR:?Set COCO_CI_DIR to an empty directory outside the repository}"
[ "${GITHUB_ACTIONS:-}" = "true" ] || { echo "This script changes the whole machine; it only runs on a CI runner." >&2; exit 1; }

SSH_PORT=2222
SSH_USER=cococi          # the product looks for "sudo" and "amnezia" in command output, so neither may be in the name
RESOLVER_PORT=5300
TUNNEL_DOMAIN=t.coco-ci.example
# Where the tunnel test's own server listens. XRay blocks private and documentation ranges, so this is an address of
# the AS112 sink network (RFC 7535), which no real service uses; it exists on this machine only.
TARGET_ADDRESS=192.31.196.1

ROUTE_IP=$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}')
[ -n "$ROUTE_IP" ] || { echo "No IPv4 default route" >&2; exit 1; }

umask 077
mkdir -p "$COCO_CI_DIR"

echo "Packages"
# Ubuntu starts unbound on install, and its port 53 listener would clash with the tunnel's.
sudo systemctl mask unbound.service unbound-resolvconf.service
# The package service of Ubuntu can stop answering, and apt-get would then wait until the whole job is ended.
apt() {
    local seconds=$1 try
    shift
    for try in 1 2 3; do
        echo "$(date -u +%T) apt-get $1, try $try of 3, at most $seconds s"
        if sudo DEBIAN_FRONTEND=noninteractive timeout --kill-after=15 "$seconds" \
            apt-get -qq -o Acquire::Retries=2 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 "$@" > /dev/null; then
            return 0
        fi
        echo "$(date -u +%T) apt-get $1 did not end well"
    done
    return 1
}
packages=(openssh-server sshpass unbound openvpn faketime)
apt 120 update
# The download by itself, so that a new try never meets a half-finished installation.
apt 180 install -y --download-only "${packages[@]}"
echo "$(date -u +%T) installation"
sudo DEBIAN_FRONTEND=noninteractive timeout --kill-after=15 300 apt-get install -y -qq "${packages[@]}" > /dev/null

echo "Docker and kernel modules"
# Google's mirror of Docker Hub: the anonymous Hub limit is shared by everyone on the same runner address.
sudo mkdir -p /etc/docker
[ -s /etc/docker/daemon.json ] || echo '{}' | sudo tee /etc/docker/daemon.json > /dev/null
sudo jq '. + {"registry-mirrors": ["https://mirror.gcr.io"]}' /etc/docker/daemon.json > "$COCO_CI_DIR/daemon.json"
sudo install -m 644 "$COCO_CI_DIR/daemon.json" /etc/docker/daemon.json
sudo systemctl restart docker
docker info > /dev/null
sudo modprobe wireguard
sudo modprobe tcp_hybla || echo "tcp_hybla is not available"

sudo ip address add "$TARGET_ADDRESS/32" dev lo
# Like a server that sends its own traffic through another VPN: for this address the way out is an interface where no
# DNS query arrives, and the DNS tunnel must not listen there.
sudo ip link add coco-ci-vpn type bridge
sudo ip address add 10.66.66.2/32 dev coco-ci-vpn
sudo ip link set coco-ci-vpn up
sudo ip route add default dev coco-ci-vpn src 10.66.66.2 table 5182
sudo ip rule add iif lo to 1.1.1.1 lookup 5182
ip -4 route get 1.1.1.1 | grep -q "src 10.66.66.2" || { echo "The second way out does not work" >&2; exit 1; }
# The tunnel test plays another DNS server on port 53.
sudo sysctl -q net.ipv4.ip_unprivileged_port_start=53

echo "SSH account"
PASSWORD=$(openssl rand -hex 24)
echo "::add-mask::$PASSWORD"
sudo useradd --create-home --shell /bin/bash --groups sudo "$SSH_USER"
echo "$SSH_USER:$PASSWORD" | sudo chpasswd
echo "$SSH_USER ALL=(ALL) NOPASSWD:ALL" | sudo tee "/etc/sudoers.d/$SSH_USER" > /dev/null
sudo chmod 440 "/etc/sudoers.d/$SSH_USER"

# A separate SSH server on the loopback address: the machine's own one stays as it is.
sudo install -d -m 755 /run/sshd /etc/ssh/coco-ci
sudo ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/coco-ci/host_key
sudo tee /etc/ssh/coco-ci/sshd_config > /dev/null <<EOF
Port $SSH_PORT
ListenAddress 127.0.0.1
HostKey /etc/ssh/coco-ci/host_key
PidFile /run/coco-ci-sshd.pid
AllowUsers $SSH_USER
PasswordAuthentication yes
KbdInteractiveAuthentication no
UsePAM no
# The tests open many short sessions one after another.
MaxStartups 100:30:200
MaxSessions 100
Subsystem sftp internal-sftp
EOF
sudo /usr/sbin/sshd -t -f /etc/ssh/coco-ci/sshd_config
sudo /usr/sbin/sshd -f /etc/ssh/coco-ci/sshd_config
SSHPASS="$PASSWORD" sshpass -e ssh -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR "$SSH_USER@127.0.0.1" 'sudo -n docker ps > /dev/null && echo "SSH, sudo and Docker work"'

echo "DNS resolver"
# Stands in for the public resolver between a client and the tunnel's server. /etc/unbound: AppArmor allows no other place.
sudo tee /etc/unbound/coco-ci.conf > /dev/null <<EOF
server:
    interface: 127.0.0.1@$RESOLVER_PORT
    access-control: 127.0.0.0/8 allow
    chroot: ""
    pidfile: ""
    username: ""
    use-syslog: no
    logfile: ""
    verbosity: 1
    do-ip6: no
    module-config: "iterator"
    qname-minimisation: no
    # dnstt answers with up to 1232 bytes and refuses queries that announce less
    edns-buffer-size: 1232
    max-udp-size: 1232
    # .example is reserved, and unbound answers it itself unless told otherwise
    local-zone: "example." transparent
remote-control:
    control-enable: no
stub-zone:
    name: "$TUNNEL_DOMAIN"
    stub-addr: $ROUTE_IP@53
    stub-prime: no
EOF
sudo chmod 644 /etc/unbound/coco-ci.conf
sudo unbound-checkconf /etc/unbound/coco-ci.conf
sudo sh -c 'nohup unbound -d -c /etc/unbound/coco-ci.conf > "$1" 2>&1 < /dev/null &' sh "$COCO_CI_DIR/unbound.log"
for _ in $(seq 20); do
    sudo ss -H -lun "sport = :$RESOLVER_PORT" | grep -q . && break
    sleep 0.5
done
sudo ss -H -lun "sport = :$RESOLVER_PORT" | grep -q . || { sudo cat "$COCO_CI_DIR/unbound.log"; echo "The resolver did not start" >&2; exit 1; }

cat > "$COCO_CI_DIR/env" <<EOF
SELF_HOSTED_SERVER_HOST_NAME=127.0.0.1
SELF_HOSTED_SERVER_SSH_PORT=$SSH_PORT
SELF_HOSTED_SERVER_USER_NAME=$SSH_USER
SELF_HOSTED_SERVER_PASSWORD=$PASSWORD
COCO_TEST_DNS_RESOLVER=udp:127.0.0.1:$RESOLVER_PORT
COCO_TEST_TARGET_ADDRESS=$TARGET_ADDRESS
COCO_TEST_SERVER_ADDRESS=$ROUTE_IP
EOF
echo "Ready"
