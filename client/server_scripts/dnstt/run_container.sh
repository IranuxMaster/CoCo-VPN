# The app runs every line of this file in a shell of its own (SshSession::runScript), so everything that shares a
# variable or has to stop the rest is one command: each line ends with a backslash, and there are no comments inside.
#
# DNS tunnel: publish UDP 53 on the address of the default route only (not 0.0.0.0), so systemd-resolved's stub on
# 127.0.0.53 keeps working and nothing on the host's DNS setup is changed. Behind cloud NAT this is the private
# address the provider forwards to, which is what DNS queries arrive on.
#
# Another DNS server on that address or on all addresses (bind, dnsmasq, unbound, a dnstt set up outside CoCo) stops
# the install. One that listens elsewhere, such as on 127.0.0.x, is fine. "[::]" is IPv6 only; ss writes "*" for both.
#
# The app reads the standard output, not the errors or the exit code: "address already in use" and "invalid publish" are texts it knows
# (InstallController::runContainerWorker).
DNSTT_LISTEN_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}');\
if [ -z "$DNSTT_LISTEN_IP" ]; then\
  echo "DNS tunnel: invalid publish address, this server has no IPv4 default route";\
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
