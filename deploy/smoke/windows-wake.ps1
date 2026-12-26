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

# How often the service's log says that Windows will tell it about a wake-up. It says so when the app has switched the log on.
function Get-WakeUpLogLineCount([int]$wanted) {
    $lines = 0
    for ($i = 0; $i -lt 20 -and $lines -lt $wanted; $i++) {
        if ($i) { Start-Sleep -Milliseconds 500 }
        $lines = @(Get-ChildItem -LiteralPath $env:ProgramData -Recurse -Filter "$serviceName*.log" -ErrorAction SilentlyContinue |
            ForEach-Object { Select-String -LiteralPath $_.FullName -SimpleMatch 'The notice for wake-ups is registered' }).Count
    }
    return $lines
}

function Test-WakeUp([string]$name, [string]$peerExe, [string]$localIp, [int]$port) {
    Start-Round $name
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
        # Earlier rounds leave their servers, and the app in Persian; the texts below are English.
        $settings = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
        Remove-Item -LiteralPath 'HKCU:\Software\CoCoVPN\CoCoVPN\Servers' -Recurse -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $settings)) { New-Item -Path $settings -Force | Out-Null }
        @{ appLanguage = 'en_US'; saveLogs = 'true'; logEnableDate = (Get-Date -Format s) }.GetEnumerator() |
            ForEach-Object { New-ItemProperty -LiteralPath $settings -Name $_.Key -PropertyType String -Value $_.Value -Force | Out-Null }
        $logged = Get-WakeUpLogLineCount 1
        $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
        $start.WorkingDirectory = $InstallRoot
        @('--import', ($lines -join "`n"), '--connect', '0') | ForEach-Object { $start.ArgumentList.Add($_) }
        $app = [System.Diagnostics.Process]::Start($start)
        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: the app connected"
        Check ((Get-WakeUpLogLineCount ($logged + 1)) -gt $logged) "${name}: the service's log says that the notice is registered"
        Start-Sleep -Seconds 3
        $before = Get-TunnelProcessId

        $answer = Invoke-PowerWindow -Resume
        Check ($answer -eq 'windows: 1, sent: True True') "${name}: the service has its window for wake-up notices ($answer)"
        # Every start of the tunnel has a process of its own. Watched for long enough to see a second reconnect.
        $tunnels = @()
        for ($i = 0; $i -lt 50; $i++) { $tunnels += @(Get-TunnelProcessId | Where-Object { $_ -notin 0, $before }); Start-Sleep -Milliseconds 300 }
        $tunnels = @($tunnels | Sort-Object -Unique)
        Check ($before -ne 0 -and $tunnels.Count -eq 1) "${name}: the app started the tunnel again, once (new tunnels: $($tunnels.Count))"
        Check ((Get-TunnelPage $config.peerIp 20) -eq $config.token) "${name}: a page was fetched through the new tunnel"
        Check (-not $app.HasExited) "${name}: the app is still running"
        Check (Invoke-AppButton $app 'Connected') "${name}: the app shows that it is connected, and can be disconnected"
        Check (Wait-TunnelGone) "${name}: disconnecting removes the tunnel"
        Check (Wait-Lookup 10) "${name}: names can be looked up after that"

        $app.Kill(); Wait-Exit $app
        $logged = Get-WakeUpLogLineCount 1
        Restart-Service -Name $serviceName -Force
        $start.ArgumentList.Clear()
        $app = [System.Diagnostics.Process]::Start($start)
        Check ((Get-WakeUpLogLineCount ($logged + 1)) -gt $logged) "${name}: it says so again after the service has started again"
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($app -and -not $app.HasExited) { $app.Kill() }
        if ($peer -and -not $peer.Process.HasExited) { $peer.Process.Kill() }
        if (-not (Wait-Internet (Get-InternetIp) 15)) {
            Note '  the internet did not come back: ending the service'
            Stop-ServiceProcesses
        }
        if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
    }
}

# The server goes silent while the app is connected, with the kill switch off, and the computer wakes up: the app connects
# again, gets no answer and gives up. It must say in Persian that the VPN protects nothing any more, and leave nothing.
# Only the address of the test server goes through this tunnel, so the internet is there all the time.
function Test-LostServer([string]$name, [string]$peerExe, [string]$localIp, [int]$port) {
    Start-Round $name
    $peer = $null; $app = $null; $silent = $null
    $internetIp = Get-InternetIp
    try {
        $peer = Start-Peer $peerExe $port $true
        $config = $peer.Config
        $app = Start-AppForService $config $localIp 'fa_IR' $false
        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: the app connected"
        Start-Sleep -Seconds 3
        $before = Get-TunnelProcessId
        $service = [int](Get-CimInstance Win32_Service -Filter "Name = '$serviceName'").ProcessId

        $peer.Process.Kill()
        Wait-Exit $peer.Process
        $silent = [System.Net.Sockets.UdpClient]::new($port) # keeps the port open, so that nothing at all comes back
        Check (Test-AppText $app 'متصل') "${name}: the app still shows the connection"
        $answer = Invoke-PowerWindow -Resume
        Check ($answer -eq 'windows: 1, sent: True True') "${name}: the service was told about the wake-up ($answer)"
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        for ($i = 0; $i -lt 60 -and (Get-TunnelProcessId) -in 0, $before; $i++) { Start-Sleep -Milliseconds 300 }
        Check ((Get-TunnelProcessId) -notin 0, $before) "${name}: the app tries to connect again"
        Check (Wait-AppText $app 'دیگر از اینترنت شما محافظت نمی‌کند' 75) "${name}: it says in Persian that the VPN protects nothing any more"
        Note "  MEASURE seconds from the wake-up to the message: $([int]$watch.Elapsed.TotalSeconds)"
        $null = Save-Screenshot 'lost-server-fa.png' -InLog
        Check ($silent.Available -gt 0) "${name}: it had asked the server"
        Check (Wait-TunnelGone) "${name}: no tunnel is left"
        Check (Test-Internet $internetIp) "${name}: the internet is open"
        Check (Wait-Lookup 10) "${name}: names can be looked up"
        Check (Invoke-AppButton $app 'بستن') "${name}: the message can be closed"
        Start-Sleep -Seconds 2
        Check (-not (Test-AppText $app 'دیگر از اینترنت شما محافظت نمی‌کند')) "${name}: the message is gone"
        Check ([int](Get-CimInstance Win32_Service -Filter "Name = '$serviceName'").ProcessId -eq $service) "${name}: the service is still the same process"
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($silent) { $silent.Dispose() }
        Clear-BlockedApp $app $peer $internetIp
    }
}
