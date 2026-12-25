# Measuring run in the installed app. Never merged: it reports what it sees and fails only when it cannot measure.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory, [string]$InstallRoot = 'C:\CoCo VPN smoke',
    [Parameter(Mandatory)] [ValidateSet('window', 'connect', 'disconnect', 'cancel', 'wake', 'list', 'refusing', 'mute', 'stopped')] [string]$Part, [ValidateSet('true', 'false')] [string]$KillSwitch = 'true')
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$report = Join-Path $OutputDirectory 'measure.txt'
$failures = New-Object System.Collections.Generic.List[string]
$clock = [System.Diagnostics.Stopwatch]::StartNew()

# The log is public: no address, id or key.
function Hide([string]$text) {
    $text = $text -replace '\b\d{1,3}(\.\d{1,3}){3}\b', '<ip>' -replace '(?i)\b[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\b', '<id>'
    $text = $text -replace '(?i)\b(?:[0-9a-f]{1,4}:){2,}[0-9a-f:]*', '<ip6>' -replace '[A-Za-z0-9+/_-]{32,}={0,2}', '<long>'
    return ($text -replace '(?i)\b(?=\w*\d)(?=\w*[a-z])\w{16,}\b', '<long>')
}
function Note([string]$line) { $line = "[{0,6:n1}] {1}" -f $clock.Elapsed.TotalSeconds, (Hide $line); Write-Host $line; Add-Content -LiteralPath $report -Value $line }
function Check([bool]$passed, [string]$what) { if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) } }
. (Join-Path $PSScriptRoot 'windows-tunnel.ps1')
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$AE = [System.Windows.Automation.AutomationElement]
$invokePattern = [System.Windows.Automation.InvokePattern]::Pattern

$settings = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
$pageUrl = 'http://198.51.100.1/'   # a documentation address: only the test's XRay server answers for it
$states = 'Connect', 'Connecting...', 'Connected', 'Disconnecting...', 'Reconnecting...', 'Preparing...'

function Invoke-Session0([string]$action) {
    $out = Join-Path $env:TEMP "session0-$([guid]::NewGuid().ToString('n').Substring(0, 8)).txt"
    $servicePid = (Get-Process -Name $serviceName).Id
    $task = "CoCoTest$([guid]::NewGuid().ToString('n').Substring(0, 8))"
    $act = New-ScheduledTaskAction -Execute (Get-Process -Id $PID).Path -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\session0-windows.ps1`" -Action $action -ServicePid $servicePid -Out `"$out`""
    Register-ScheduledTask -TaskName $task -Action $act -User 'SYSTEM' -RunLevel Highest | Out-Null
    try {
        Start-ScheduledTask -TaskName $task
        for ($i = 0; $i -lt 120 -and -not (Test-Path -LiteralPath $out); $i++) { Start-Sleep -Milliseconds 250 }
        if (Test-Path -LiteralPath $out) { return @(Get-Content -LiteralPath $out) }
        return @('no answer from session 0')
    } finally { Unregister-ScheduledTask -TaskName $task -Confirm:$false }
}

function Get-Page([int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    do {
        try { if ([string](Invoke-WebRequest -Uri $pageUrl -TimeoutSec 3 -NoProxy).Content -eq $token) { return $true } } catch { $script:pageError = $_.Exception.Message }
        Start-Sleep -Milliseconds 300
    } while ((Get-Date) -lt $deadline)
    return $false
}

# A page only the internet has: while the tunnel is up, the test's own server answers every address.
function Test-Online([int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    do {
        try { if ([string](Invoke-WebRequest -Uri 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 3 -NoProxy).Content -eq 'Microsoft Connect Test') { return $true } } catch { }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    return $false
}

function Get-Leftovers {
    $left = @(Get-Process -Name 'tun2socks', 'openvpn' -ErrorAction SilentlyContinue | ForEach-Object { "process $($_.Name)" })
    if ((Get-TunnelServiceCount) -gt 0) { $left += 'AmneziaWG tunnel service' }
    $left += @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^tun2|CoCo|Amnezia' -and $_.Status -eq 'Up' } | ForEach-Object { "adapter $($_.Name)" })
    $routes = @(Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object NextHop -eq '10.33.0.2').Count
    if ($routes) { $left += "$routes routes" }
    return $left
}
function Get-Dns { (Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object { $_.ServerAddresses } | ForEach-Object { "$($_.InterfaceAlias)=$($_.ServerAddresses -join '+')" } | Sort-Object) -join ';' }

function Get-Window([System.Diagnostics.Process]$app) {
    $ofApp = New-Object System.Windows.Automation.PropertyCondition ($AE::ProcessIdProperty), $app.Id
    return @($AE::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofApp))
}
function Find-Button([System.Diagnostics.Process]$app, [string[]]$names, [int]$seconds = 30) {
    $deadline = (Get-Date).AddSeconds($seconds)
    do {
        foreach ($window in (Get-Window $app)) {
            $hit = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) |
                Where-Object { $_.Current.Name -in $names -and -not $_.Current.IsOffscreen -and $_.GetSupportedPatterns() -contains $invokePattern } | Select-Object -First 1
            if ($hit) { return $hit }
        }
        Start-Sleep -Milliseconds 300
    } while ((Get-Date) -lt $deadline)
    return $null
}
function Show-Elements([System.Diagnostics.Process]$app, [string]$title) {
    Note "  elements: $title"
    foreach ($window in (Get-Window $app)) {
        $window.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name } | ForEach-Object {
            Note "    $($_.Current.ControlType.ProgrammaticName -replace '^ControlType\.', '') '$($_.Current.Name)' offscreen $($_.Current.IsOffscreen) [$(($_.GetSupportedPatterns() | ForEach-Object { $_.ProgrammaticName -replace 'PatternIdentifiers\.Pattern', '' }) -join ' ')]"
        }
    }
}
function Press($button) { $w = [System.Diagnostics.Stopwatch]::StartNew(); $button.GetCurrentPattern($invokePattern).Invoke(); return [int]$w.Elapsed.TotalMilliseconds }

# Follows the button's text until it has shown 'Connect' or 'Connected' for $quiet ms.
function Watch-State($button, [int]$seconds = 60, [int]$quiet = 3000) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew(); $seen = @(); $last = ''; $since = 0; $slowest = 0
    while ($watch.Elapsed.TotalSeconds -lt $seconds) {
        $before = $watch.ElapsedMilliseconds
        $now = $button.Current.Name
        $slowest = [Math]::Max($slowest, $watch.ElapsedMilliseconds - $before)
        if ($now -ne $last) { $seen += "$now@$($watch.ElapsedMilliseconds)"; $last = $now; $since = $watch.ElapsedMilliseconds }
        if ($now -in 'Connect', 'Connected' -and $watch.ElapsedMilliseconds - $since -ge $quiet) { break }
        Start-Sleep -Milliseconds 15
    }
    Note "    states: $($seen -join ' > '); slowest answer $slowest ms"
    return $last
}
function Connect-First($button) {
    if ($button.Current.Name -eq 'Connected') { return $true }
    $null = Press $button
    return (Watch-State $button) -eq 'Connected' -and (Get-Page 10)
}
function Show-End($button, [string]$end) {
    if ($end -eq 'Connected') {
        Note "    end: connected, page through the tunnel: $(Get-Page 10)"
        return
    }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    do { $left = @(Get-Leftovers); $same = (Get-Dns) -eq $dnsBefore; if ($left.Count -or -not $same) { Start-Sleep -Milliseconds 500 } } while (($left.Count -or -not $same) -and $watch.Elapsed.TotalSeconds -lt 15)
    Note "    end: '$end', clean after $([int]$watch.Elapsed.TotalSeconds) s: left [$($left -join ', ')], DNS as before $same, names $(Wait-Lookup 10), internet $(Test-Online 10), page still reachable $(Get-Page 1)"
}
function Start-App([string[]]$arguments) {
    $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
    $start.WorkingDirectory = $InstallRoot
    $arguments | ForEach-Object { $start.ArgumentList.Add($_) }
    return [System.Diagnostics.Process]::Start($start)
}
function Stop-App { Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force; Start-Sleep -Seconds 2 }

# --- install
$p = Start-Process -FilePath $InstallerPath -ArgumentList @('install', '--root', "`"$InstallRoot`"", '--accept-licenses', '--default-answer', '--confirm-command') -PassThru -RedirectStandardOutput "$OutputDirectory\install.log" -RedirectStandardError "$OutputDirectory\install.err"
Check ($p.WaitForExit(900000)) 'installed'
$serviceName = 'CoCoVPN-service'; $appName = 'CoCoVPN'; $appExe = Join-Path $InstallRoot 'CoCoVPN.exe'
if ((Get-Service $serviceName).Status -ne 'Running') { Start-Service $serviceName }
Stop-App
$internetIp = Get-InternetIp
$dnsBefore = Get-Dns
Set-Content -LiteralPath (Join-Path $OutputDirectory 'installed') -Value 'yes'

# --- 1. the hidden window
Note 'MEASURE 1: Power Monitor window'
Note "  OS: $((Get-CimInstance Win32_OperatingSystem).Caption); wlansvc: $((Get-Service wlansvc -ErrorAction SilentlyContinue).Status)"
if ($Part -in 'window', 'wake') { Invoke-Session0 'list' | ForEach-Object { Note "  $_" } }

if ($Part -eq 'window') { exit 0 }

# --- 2. servers
Note 'MEASURE 2: XRay server and app'
$route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
$localIp = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
$token = [guid]::NewGuid().ToString('n'); $id = [guid]::NewGuid().ToString()
$zip = Join-Path $env:RUNNER_TEMP 'xray.zip'
Invoke-WebRequest 'https://github.com/XTLS/Xray-core/releases/download/v26.3.27/Xray-windows-64.zip' -OutFile $zip
if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne 'd004c39288ce9ada487c6f398c7c545f7d749e44bdfdd59dbc9f865afba4e1ad') { throw 'the XRay download has another hash' }
$xrayDir = Join-Path $env:RUNNER_TEMP 'xray-server'
Expand-Archive $zip $xrayDir -Force
Push-Location "$PSScriptRoot\xray-target"; & go build -o "$env:RUNNER_TEMP\xray-target.exe" . ; Pop-Location
Push-Location "$PSScriptRoot\tunnel-peer"; & go build -mod=readonly -o "$env:RUNNER_TEMP\tunnel-peer.exe" . ; Pop-Location
@{ log = @{ loglevel = 'none'; access = 'none'; error = 'none' }
   inbounds = @(@{ listen = '0.0.0.0'; port = 18443; protocol = 'vless'; settings = @{ clients = @(@{ id = $id }); decryption = 'none' } })
   outbounds = @(@{ protocol = 'freedom'; settings = @{ redirect = '127.0.0.1:18080' } }) } | ConvertTo-Json -Depth 8 | Set-Content "$xrayDir\server.json"
$rule = New-NetFirewallRule -DisplayName 'CoCo VPN test server' -Direction Inbound -Protocol TCP -LocalPort 18443 -Action Allow
$rule2 = New-NetFirewallRule -DisplayName 'CoCo VPN test peer' -Direction Inbound -Protocol UDP -LocalPort 51883 -Action Allow
$target = Start-Process "$env:RUNNER_TEMP\xray-target.exe" -ArgumentList '-port', '18080', '-token', $token -PassThru -NoNewWindow
$xray = Start-Process "$xrayDir\xray.exe" -ArgumentList 'run', '-c', "`"$xrayDir\server.json`"" -PassThru -NoNewWindow -RedirectStandardOutput "$env:TEMP\x.out" -RedirectStandardError "$env:TEMP\x.err"
$awg = (Start-Peer "$env:RUNNER_TEMP\tunnel-peer.exe" 51883 $true)
Start-Sleep -Seconds 2
Note "  servers run: xray $(-not $xray.HasExited), target $(-not $target.HasExited)"

$link = "vless://$id@${localIp}:18443?type=tcp&security=none&encryption=none#QuickXray"
$c = $awg.Config
# Nothing listens on this port, so the app stays at 'Connecting...'.
$conf = (@('[Interface]', "PrivateKey = $($c.clientPrivateKey)", "Address = $($c.clientIp)/32", 'DNS = 1.1.1.1, 1.0.0.1', 'MTU = 1280') +
    @($c.awg.PSObject.Properties | ForEach-Object { "$($_.Name) = $($_.Value)" }) +
    @('[Peer]', "PublicKey = $($c.peerPublicKey)", "PresharedKey = $($c.presharedKey)", "AllowedIPs = $($c.peerIp)/32", "Endpoint = ${localIp}:51899", 'PersistentKeepalive = 25')) -join "`n"

try {
    $app = Start-App @('--import', $conf); $null = Find-Button $app $states 60; Start-Sleep -Seconds 3; Stop-App
    $app = Start-App @('--import', $link); $button = Find-Button $app $states 60; Start-Sleep -Seconds 3
    Note "  registry: $((Get-Item 'HKCU:\Software\CoCoVPN\CoCoVPN').GetSubKeyNames() -join ', '); Conf: $(((Get-Item $settings).GetValueNames() | ForEach-Object { "$_ ($((Get-Item $settings).GetValueKind($_)))" }) -join ', ')"
    Show-Elements $app 'start page, two servers'
    Stop-App

    # Looks every second whether the internet and the page behind the test's server can be reached, beside the main thread.
    function Start-Probe {
        $list = [System.Collections.Concurrent.ConcurrentQueue[string]]::new(); $stop = @{ now = $false }
        $job = Start-ThreadJob -ArgumentList $list, $stop, $pageUrl, $token -ScriptBlock {
            param($list, $stop, $url, $token)
            $w = [System.Diagnostics.Stopwatch]::StartNew()
            while (-not $stop.now) {
                $at = [Math]::Round($w.Elapsed.TotalSeconds, 1)
                $net = $false; $page = $false
                try { $net = [string](Invoke-WebRequest 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 2 -NoProxy).Content -eq 'Microsoft Connect Test' } catch { }
                try { $page = [string](Invoke-WebRequest $url -TimeoutSec 2 -NoProxy).Content -eq $token } catch { }
                $list.Enqueue("$at|$net|$page"); Start-Sleep -Milliseconds 700
            }
        }
        return @{ list = $list; stop = $stop; job = $job }
    }
    function Stop-Probe($probe) {
        $probe.stop.now = $true; $null = $probe.job | Wait-Job -Timeout 10
        $last = ''; $tries = 0; $net = 0; $page = 0
        foreach ($line in $probe.list.ToArray()) {
            $at, $n, $g = $line -split '\|'; $tries++; $net += $n -eq 'True'; $page += $g -eq 'True'
            if ("$n $g" -ne $last) { Note "    probe from $at s: internet $n, page through the tunnel $g"; $last = "$n $g" }
        }
        Note "    probe: $tries looks, internet reached $net, page reached $page"
    }
    function Get-TunnelRoutes { @(Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceAlias -match '^tun2' -or $_.DestinationPrefix -eq '128.0.0.0/1' }).Count }
    # The button's text with times, until it shows $until or the time is over.
    function Watch-Button([int]$seconds, [string]$until = '') {
        $watch = [System.Diagnostics.Stopwatch]::StartNew(); $last = ''
        while ($watch.Elapsed.TotalSeconds -lt $seconds) {
            $now = $button.Current.Name
            if ($now -ne $last) { Note "    after $([Math]::Round($watch.Elapsed.TotalSeconds, 1)) s the button says '$now'; routes on the tunnel $(Get-TunnelRoutes)"; $last = $now }
            if ($until -and $now -eq $until) { return $true }
            Start-Sleep -Milliseconds 100
        }
        return -not $until
    }
    function Start-Server { Start-Process "$xrayDir\xray.exe" -ArgumentList 'run', '-c', "`"$xrayDir\server.json`"" -PassThru -NoNewWindow -RedirectStandardOutput "$env:TEMP\x.out" -RedirectStandardError "$env:TEMP\x.err" }
    if ($Part -in 'refusing', 'mute', 'stopped') {
        Note "PART: $Part, kill switch $KillSwitch"
        New-ItemProperty $settings -Name killSwitchEnabled -Value $KillSwitch -PropertyType String -Force | Out-Null
        New-ItemProperty $settings -Name saveLogs -Value 'true' -PropertyType String -Force | Out-Null
        New-ItemProperty $settings -Name logEnableDate -Value (Get-Date -Format s) -PropertyType String -Force | Out-Null
        if ($Part -eq 'stopped') {
            # The service has its window for wake-up notices only when the Wi-Fi service runs.
            Set-Service wlansvc -StartupType Manual -ErrorAction SilentlyContinue; Start-Service wlansvc -ErrorAction SilentlyContinue
            foreach ($pause in 0, 15, 30) {
                Start-Sleep -Seconds $pause
                Restart-Service $serviceName -Force; Start-Sleep -Seconds 5
                $hasWindow = [bool]((Invoke-Session0 'list') -match 'PowerMonitorClass')
                Note "  service started again after $pause s more: window $hasWindow, processes $(@(Get-Process -Name $serviceName).Count), up for $([int]((Get-Date) - (Get-Process -Name $serviceName).StartTime).TotalSeconds) s"
                if ($hasWindow) { break }
            }
            Note "  Wi-Fi service: $((Get-Service wlansvc -ErrorAction SilentlyContinue).Status)"
            Invoke-Session0 'list' | ForEach-Object { Note "    $_" }
            $app = Start-App @('--connect', '1'); $button = Find-Button $app $states 60
            Note "  first connection, server running: connected $(Watch-Button 60 'Connected'), page $(Get-Page 10)"
            Start-Sleep -Seconds 3
            $xray.Kill(); $xray.WaitForExit()
            Note '  the server is stopped now'
            $probe = Start-Probe; $null = Watch-Button 30; Stop-Probe $probe
            Note '  the app gets the wake-up notice, the server is still stopped'
            $probe = Start-Probe
            Invoke-Session0 'resume' | ForEach-Object { Note "    $_" }
            $null = Watch-Button 75; Stop-Probe $probe
            Show-Elements $app 'server still stopped'
            $xray = Start-Server
            Note '  the server runs again'
            Note "  connected again: $(Watch-Button 60 'Connected'), page $(Get-Page 10)"
        } else {
            $xray.Kill(); $xray.WaitForExit(); Start-Sleep -Seconds 1
            $listener = $null
            if ($Part -eq 'mute') { $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Any), 18443; $listener.Start(200) }
            $probe = Start-Probe
            $app = Start-App @('--connect', '1'); $button = Find-Button $app $states 60
            $null = Watch-Button 20 'Connecting...'
            Note "  ends by itself: $(Watch-Button 80 'Connect')"
            Show-Elements $app 'right after it'
            Start-Sleep -Seconds 5; Stop-Probe $probe
            Show-End $button $button.Current.Name
            Note "  routes left: $(Get-TunnelRoutes)"
            Stop-App
            Note '  a second try, cancelled after 8 s'
            $app = Start-App @('--connect', '1'); $button = Find-Button $app $states 60
            $null = Watch-Button 20 'Connecting...'; Start-Sleep -Seconds 8
            $null = Press $button
            Note "  cancelled: $(Watch-Button 15 'Connect')"
            Show-End $button $button.Current.Name
            if ($listener) { $listener.Stop() }
            $xray = Start-Server; Start-Sleep -Seconds 1
            Note '  the server runs again, the button is pressed'
            $null = Press $button
            Note "  connected: $(Watch-Button 60 'Connected'), page $(Get-Page 10)"
        }
        if ($button.Current.Name -ne 'Connect') { $null = Press $button }
        Show-End $button (Watch-State $button)
        Note "  routes left: $(Get-TunnelRoutes)"
        $log = Join-Path $env:APPDATA 'CoCoVPN\CoCoVPN\log\CoCoVPN.log'
        Note "  app log lines: $(@(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue).Count)"
        foreach ($file in Get-ChildItem $env:ProgramData -Recurse -Filter 'CoCoVPN-service*.log' -ErrorAction SilentlyContinue) {
            Get-Content -LiteralPath $file.FullName | Select-String -Pattern 'NetworkWatcher|WLAN|wlan|callback' | Select-Object -First 20 | ForEach-Object { Note "    service: $($_.Line)" }
        }
        Get-Content -LiteralPath $log -ErrorAction SilentlyContinue | Select-String -Pattern 'XrayProtocol|Reconnect triggered|Reconnect skipped|network has changed|Failed to|crashed' | Select-Object -First 60 | ForEach-Object { Note "    $($_.Line)" }
        if ($failures.Count) { exit 1 }
        exit 0
    }

    Note "MEASURE 3: part $Part, kill switch $KillSwitch"
    New-ItemProperty $settings -Name killSwitchEnabled -Value $KillSwitch -PropertyType String -Force | Out-Null
    New-ItemProperty $settings -Name saveLogs -Value 'true' -PropertyType String -Force | Out-Null
    $app = Start-App @('--connect', '1')   # also makes the XRay server the selected one
    $button = Find-Button $app $states 60
    $ok = (Watch-State $button) -eq 'Connected' -and (Get-Page 10)
    Note "  selected server is XRay: $($null -ne (Find-Button $app @('QuickXray') 3)); button '$($button.Current.Name)'"
    Note "  first connection, page fetched: $ok (last error: $script:pageError)"
    Note "  while connected: internet $(Test-Online 2), adapters $((Get-NetAdapter | Where-Object Status -eq 'Up' | ForEach-Object Name) -join ', '), 10.33 routes $(@(Get-NetRoute -AddressFamily IPv4 | Where-Object NextHop -eq '10.33.0.2').Count)"
    if (-not $ok) { Show-Elements $app 'after a failed connection' }

    Note "  routes on the tunnel's adapter while connected: $(@(Get-NetRoute -AddressFamily IPv4 | Where-Object { $_.InterfaceAlias -match '^tun2' }).Count)"
    if ($Part -eq 'connect') {
        Start-Sleep -Seconds 20
        Note "    page still fetched after 20 s: $(Get-Page 5)"
        $null = Press $button
        Show-End $button (Watch-State $button)
    }

    if ($Part -eq 'disconnect') {
        foreach ($gap in 0, 50, 200, 600) {
            Note "  round: disconnect twice, gap $gap ms"
            if (-not (Connect-First $button)) { Note '    could not connect first'; continue }
            $a = Press $button; Start-Sleep -Milliseconds $gap; $b = Press $button
            Note "    clicks took $a and $b ms"
            Show-End $button (Watch-State $button)
        }
    }

    if ($Part -eq 'cancel') {
        foreach ($gap in 0, 50, 200, 600, 1500) {
            Note "  round: connect, then cancel after $gap ms"
            if ($button.Current.Name -eq 'Connected') { $null = Press $button; $null = Watch-State $button }
            $a = Press $button; Start-Sleep -Milliseconds $gap; $b = Press $button
            Show-End $button (Watch-State $button)
        }
        Note '  round: five clicks, 100 ms apart'
        1..5 | ForEach-Object { $null = Press $button; Start-Sleep -Milliseconds 100 }
        Show-End $button (Watch-State $button)
    }

    if ($Part -eq 'disconnect') {
        Note '  round: disconnect during a download'
        if (Connect-First $button) {
            $download = Start-ThreadJob -ArgumentList $pageUrl -ScriptBlock {
                param($url)
                $client = New-Object System.Net.Http.HttpClient; $total = 0
                try { $s = $client.GetStreamAsync("${url}big").Result; $buf = New-Object byte[] 65536; while (($n = $s.Read($buf, 0, $buf.Length)) -gt 0) { $total += $n } } catch { }
                $total
            }
            Start-Sleep -Seconds 3
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $null = Press $button; $null = Press $button
            $end = Watch-State $button
            Note "    settled after $([int]$watch.Elapsed.TotalSeconds) s (3 s of it waiting); downloaded $([int](($download | Wait-Job -Timeout 20 | Receive-Job) / 1MB)) MB"
            Show-End $button $end
        }
    }

    if ($Part -eq 'wake') {
        Note '  round: wake-up message while connected, then disconnect'
        if (Connect-First $button) {
            Invoke-Session0 'resume' | ForEach-Object { Note "    $_" }
            $null = Watch-State $button
            Invoke-Session0 'resume' | ForEach-Object { Note "    $_" }
            $null = Press $button
            Show-End $button (Watch-State $button)
        }
    }

    if ($button.Current.Name -ne 'Connect') { $null = Press $button; $null = Watch-State $button }

    if ($Part -eq 'list') {
        Note '  round: cancel a server that does not answer'
        $row = Find-Button $app @('QuickXray') 3
        if ($row) {
            $null = Press $row; Start-Sleep -Seconds 2
            Show-Elements $app 'server list open'
        }
        Stop-App
        $app = Start-App @('--connect', '0')
        $button = Find-Button $app $states 60
        Note "    button '$($button.Current.Name)'"
        Start-Sleep -Seconds 3
        Note "    button '$($button.Current.Name)'"
        $null = Press $button; $null = Press $button
        Show-End $button (Watch-State $button)
        Stop-App
        Start-Sleep -Seconds 3
        $app = Start-App @('--connect', '1'); $button = Find-Button $app $states 60; $null = Watch-State $button; Show-Elements $app 'connected through --connect 1'
        if ($button.Current.Name -eq 'Connected') { $null = Press $button; $null = Watch-State $button }
        Stop-App
    }

    Note 'MEASURE 4: known log lines (counts only)'
    $log = Join-Path $env:APPDATA 'CoCoVPN\CoCoVPN\log\CoCoVPN.log'
    Note "  app log exists: $(Test-Path $log)"
    if (Test-Path $log) {
        foreach ($known in 'XrayProtocol::start()', 'XrayProtocol::stop()', '~XrayProtocol', 'Reconnect triggered. Reconnecting', 'during inappropriate state', 'Failed to disable killswitch',
            'Failed to restore resolvers', 'Failed to delete tun', 'Failed to stop xray', 'Failed to start xray', 'Failed to start routing ipv6', 'Failed to assign IP address', 'Failed to set DNS resolvers',
            'Failed to enable killswitch', 'Failed to set routes', 'Failed to enable peer traffic', 'Failed to get adapter indexes', 'Tun2socks process') {
            Note "  $(@(Select-String -LiteralPath $log -SimpleMatch $known).Count) x $known"
        }
    }
    Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; StartTime = (Get-Date).AddMinutes(-40) } -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'CoCoVPN' } | ForEach-Object { Note "  crash event: $(($_.Message -split "`n")[0..1] -join ' | ')" }
} catch {
    Check $false "measuring: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
    Stop-App
    $xray, $target, $awg.Process | Where-Object { $_ -and -not $_.HasExited } | ForEach-Object { $_.Kill() }
    $rule, $rule2 | Remove-NetFirewallRule
}
if ($failures.Count) { exit 1 }
