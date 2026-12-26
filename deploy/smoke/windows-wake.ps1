# The wake-up round of windows-tunnel.ps1, which loads this file: does the app reconnect when the service is told that the
# computer woke up? The runner cannot sleep, so this sends the message to the service's own window. Not covered: that
# Windows gives the service this notice after a real sleep.

function Invoke-PowerWindow([switch]$Resume) {
    $out = Join-Path $env:TEMP "power-window-$([guid]::NewGuid().ToString('n')).txt"
    $task = 'CoCo VPN smoke test power window'
    $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $PSScriptRoot 'session0-windows.ps1')`" -ServicePid $((Get-CimInstance Win32_Service -Filter "Name = '$serviceName'").ProcessId) -Out `"$out`""
    if ($Resume) { $arguments += ' -Resume' }
    $action = New-ScheduledTaskAction -Execute (Get-Process -Id $PID).Path -Argument $arguments
    Register-ScheduledTask -TaskName $task -Action $action -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
    try {
        Start-ScheduledTask -TaskName $task
        for ($i = 0; $i -lt 120 -and -not (Test-Path -LiteralPath $out); $i++) { Start-Sleep -Milliseconds 250 }
        if (Test-Path -LiteralPath $out) { return [string](Get-Content -LiteralPath $out -Raw).Trim() }
        return 'no answer'
    } finally {
        Unregister-ScheduledTask -TaskName $task -Confirm:$false
        Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue
    }
}

function Get-TunnelProcessId { [int](Get-CimInstance Win32_Service -Filter "$tunnelServiceFilter AND State = 'Running'" | Select-Object -First 1).ProcessId }

# After the round of the app, which imported the first server.
function Test-WakeUp([string]$name, [string]$peerExe, [string]$localIp, [int]$port) {
    Note "Tunnel round: $name"
    $peer = $null
    $app = $null
    $watchdog = $null
    try {
        Note "  Wi-Fi service of this computer: $((Get-Service -Name 'wlansvc' -ErrorAction SilentlyContinue).Status)"
        $watchdog = Start-Watchdog 240
        $peer = Start-Peer $peerExe $port $true
        $config = $peer.Config
        $lines = @('[Interface]', "PrivateKey = $($config.clientPrivateKey)", "Address = $($config.clientIp)/32", 'DNS = 1.1.1.1, 1.0.0.1', 'MTU = 1280')
        $lines += $config.awg.PSObject.Properties | ForEach-Object { "$($_.Name) = $($_.Value)" }
        $lines += @('[Peer]', "PublicKey = $($config.peerPublicKey)", "PresharedKey = $($config.presharedKey)",
            "AllowedIPs = $($config.peerIp)/32", "Endpoint = ${localIp}:$($config.port)", 'PersistentKeepalive = 25')
        $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
        $start.WorkingDirectory = $InstallRoot
        @('--import', ($lines -join "`n"), '--connect', '1') | ForEach-Object { $start.ArgumentList.Add($_) }
        $app = [System.Diagnostics.Process]::Start($start)
        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: the app connected"
        Start-Sleep -Seconds 3
        $before = Get-TunnelProcessId

        $answer = Invoke-PowerWindow -Resume
        Check ($answer -eq 'windows: 1, sent: True') "${name}: the service has its window for wake-up notices ($answer)"
        for ($i = 0; $i -lt 60 -and (Get-TunnelProcessId) -in 0, $before; $i++) { Start-Sleep -Milliseconds 500 }
        Check ($before -ne 0 -and (Get-TunnelProcessId) -notin 0, $before) "${name}: the app started the tunnel again"
        Check ((Get-TunnelPage $config.peerIp 20) -eq $config.token) "${name}: a page was fetched through the new tunnel"
        Check (-not $app.HasExited) "${name}: the app is still running"
        Check (Invoke-AppButton $app 'Connected') "${name}: the app shows that it is connected, and can be disconnected"
        Check (Wait-TunnelGone) "${name}: disconnecting removes the tunnel"
        Check (Wait-Lookup 10) "${name}: names can be looked up after that"
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($app -and -not $app.HasExited) { $app.Kill() }
        if ($peer -and -not $peer.Process.HasExited) { $peer.Process.Kill() }
        if (-not (Wait-Internet (Get-InternetIp) 15)) {
            Note '  the internet did not come back: ending the service'
            Get-Process -Name $serviceName -ErrorAction SilentlyContinue | Stop-Process -Force
        }
        if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
    }
}
