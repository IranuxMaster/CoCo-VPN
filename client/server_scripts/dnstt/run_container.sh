# The app runs every line of this file in a shell of its own (SshSession::runScript), so everything that shares a
# variable or has to stop the rest is one command: each line ends with a backslash, and there are no comments inside.
#
# DNS tunnel: publish UDP 53 on one address of the server only (not 0.0.0.0), so systemd-resolved's stub on
# 127.0.0.53 keeps working and nothing on the host's DNS setup is changed. The first of these that exists:
# 1. The address the app connects to, when it is one of the server's own.
# 2. The address of the default route in the main table. Behind cloud NAT this is the private address the provider
#    forwards to, which is what DNS queries arrive on.
# 3. The address the server's own traffic leaves from. Not earlier: on a server that sends its traffic through
#    another VPN this is that VPN's address, where no DNS query arrives.
#
# Another DNS server on that address or on all addresses (bind, dnsmasq, unbound, a dnstt set up outside CoCo) stops
# the install. One that listens elsewhere, such as on 127.0.0.x, is fine. "[::]" is IPv6 only; ss writes "*" for both.
#
# The app reads the standard output, not the errors or the exit code: "address already in use" and "invalid publish" are texts it knows
# (InstallController::runContainerWorker).
DNSTT_LISTEN_IP=$(ip -4 -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}' | grep -xF -e "$SERVER_IP_ADDRESS" | head -n 1);\
if [ -z "$DNSTT_LISTEN_IP" ]; then\
  DNSTT_ROUTE=$(ip -4 route show table main default 2>/dev/null);\
  DNSTT_LISTEN_IP=$(echo "$DNSTT_ROUTE" | head -n 1 | awk '{for (i = 1; i <= NF; i++) if ($i == "src") print $(i + 1)}');\
  DNSTT_DEV=$(echo "$DNSTT_ROUTE" | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i + 1); exit}}');\
  if [ -z "$DNSTT_LISTEN_IP" ] && [ -n "$DNSTT_DEV" ]; then\
    DNSTT_LISTEN_IP=$(ip -4 -o addr show dev "$DNSTT_DEV" scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4; exit}');\
  fi;\
fi;\
if [ -z "$DNSTT_LISTEN_IP" ]; then\
  DNSTT_LISTEN_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}');\
fi;\
if [ -z "$DNSTT_LISTEN_IP" ]; then\
  echo "DNS tunnel: invalid publish address, this server has no IPv4 address";\
  exit 1;\
fi;\
if sudo ss -H -lun 'sport = :53' 2>/dev/null | awk '{sub(/%.*/, "", $4); sub(/:53$/, "", $4); print $4}' | grep -qxF -e "$DNSTT_LISTEN_IP" -e 0.0.0.0 -e '*'; then\
  echo "DNS tunnel: UDP port 53 on $DNSTT_LISTEN_IP: address already in use by another DNS server";\
  exit 1;\
fi;\
if sudo docker run -d \
--log-driver none \
--restart always \
--cap-add=NET_ADMIN \
-p "$DNSTT_LISTEN_IP:53:53/udp" \
--name $CONTAINER_NAME $CONTAINER_NAME 2>&1; then\
  sudo docker network connect amnezia-dns-net $CONTAINER_NAME;\
else\
  sudo docker rm $CONTAINER_NAME > /dev/null 2>&1;\
fi
