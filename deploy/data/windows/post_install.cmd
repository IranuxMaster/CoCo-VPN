rem CoCo VPN only: other VPN apps must stay as they are.
sc stop AmneziaWGTunnel$CoCoVPN
sc delete AmneziaWGTunnel$CoCoVPN
taskkill /IM "CoCoVPN-service.exe" /F
taskkill /IM "CoCoVPN.exe" /F
exit /b 0
