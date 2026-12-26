# For windows-repeat.yml, D: installing again and uninstalling while the tunnel is there and nothing has ended it before.
function Test-InstallWhileConnected {
    $name = 'installed while connected'
    Start-Round $name 900
    $internetIp = Get-InternetIp
    $peerExe = Join-Path $env:TEMP 'tunnel-peer.exe'
    $route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    $localIp = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
    $rule = New-NetFirewallRule -DisplayName 'CoCo VPN smoke test peer' -Direction Inbound -Protocol UDP -LocalPort 31892 -Action Allow
    $peer = $null
    try {
        Check (Install-ByHand 300) "${name}: the installer finished"
        $script:InstallRoot = $cocoDir
        $script:appExe = Join-Path $cocoDir "$appName.exe"
        foreach ($step in 'installing again', 'uninstalling') {
            for ($i = 0; $i -lt 30 -and -not (Get-Process -Name $appName -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Seconds 1 }
            Start-Sleep -Seconds 5
            Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
            $peer = Start-Peer $peerExe 31892 $true
            $app = Start-AppForService $peer.Config $localIp 'en_US' $true
            Check ((Get-TunnelPage $peer.Config.peerIp 60) -eq $peer.Config.token) "${name}, ${step}: the app connected"
            Start-Sleep -Seconds 3
            Note "  state: '$((Get-CimInstance Win32_SystemDriver -Filter "Name = 'CoCoVPNSplitTunnel'").State)', $("$((Get-ItemProperty -LiteralPath 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf').appsSplitTunnelingEnabled)" -eq 'true')"
            $app.Kill(); Wait-Exit $app
            if ($step -eq 'installing again') { Check (Install-ByHand 300) "${name}, ${step}: finished" }
            else { Check ((Run 'uninstall-connected' (Join-Path $cocoDir 'maintenancetool.exe') @('purge', '--default-answer', '--confirm-command') 300) -eq 0) "${name}, ${step}: finished" }
            Check (Wait-Internet $internetIp 30) "${name}, ${step}: the internet is open at the end"
            Stop-Peer $peer; $peer = $null
        }
    } catch {
        Check $false "${name}: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
    } finally {
        Stop-Peer $peer
        Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
        $rule | Remove-NetFirewallRule
    }
}
