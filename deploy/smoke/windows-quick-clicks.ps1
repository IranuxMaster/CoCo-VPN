# Presses the button of the installed Windows app in quick succession, against a real XRay server on this machine, and
# checks that every round ends in one clear state with nothing left behind. windows-quick-clicks-guard.ps1 starts it, in a
# job of its own, because the machine is offline while the app is connected.
# Not covered: OpenVPN, IKEv2, a real sleep (only the notice Windows sends for it), a remote server, real mouse clicks (the
# button is pressed as a screen reader does).
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory,
    [ValidateSet('true', 'false')] [string]$KillSwitch = 'true', [string]$InstallRoot = 'C:\CoCo VPN smoke')
$ErrorActionPreference = 'Stop'

# For how long the app ignores a second press (client/ui/utils/pressGuard.h).
$ignoredPressMsec = 500

New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$report = Join-Path $OutputDirectory 'report.txt'
$failures = New-Object System.Collections.Generic.List[string]
$clock = [System.Diagnostics.Stopwatch]::StartNew()

# The log is public: no address, id or key.
function Hide([string]$text) {
    $text = $text -replace '\b\d{1,3}(\.\d{1,3}){3}\b', '<ip>' -replace '(?i)\b[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\b', '<id>'
    $text = $text -replace '(?i)(?<![\w:])(?!\d\d:\d\d:\d\d(?![0-9a-f:]))(?:(?:[0-9a-f]{1,4}:){2,}[0-9a-f:]*|(?:[0-9a-f]{1,4})?::[0-9a-f:]*[0-9a-f])', '<ip6>' -replace '[A-Za-z0-9+/_-]{32,}={0,2}', '<long>'
    return $text
}
function Note([string]$line) { $line = "[{0,6:n1}] {1}" -f $clock.Elapsed.TotalSeconds, (Hide $line); Write-Host $line; Add-Content -LiteralPath $report -Value $line }
function Check([bool]$passed, [string]$what) { if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) } }
. (Join-Path $PSScriptRoot 'windows-logs.ps1')
. (Join-Path $PSScriptRoot 'windows-service-ends.ps1')
. (Join-Path $PSScriptRoot 'windows-tunnel.ps1')
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class Mouse {
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
    public static void Click(int x, int y) {
        SetCursorPos(x, y); System.Threading.Thread.Sleep(100);
        mouse_event(2, 0, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(60); mouse_event(4, 0, 0, 0, UIntPtr.Zero);
    }
}
'@
$AE = [System.Windows.Automation.AutomationElement]
$invokePattern = [System.Windows.Automation.InvokePattern]::Pattern

$settings = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
$pageUrl = 'http://198.51.100.1/'   # a documentation address: only the test's XRay server answers for it
$states = 'Connect', 'Connecting...', 'Connected', 'Disconnecting...', 'Reconnecting...', 'Preparing...'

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

# What a connection leaves on the machine. The routes of XRay name no gateway, so the adapter tells whose they are.
function Get-TunnelRouteCount { @(Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceAlias -match '^tun2|CoCo' -or $_.DestinationPrefix -eq '128.0.0.0/1' }).Count }
# The service blocks IPv6 with routes to nowhere, and XRay runs inside the service: only its open port shows it.
function Get-Ipv6BlockCount { @(Get-NetRoute -DestinationPrefix 'fc00::/7', '2000::/4', '3000::/4' -ErrorAction SilentlyContinue).Count }
function Get-XrayPortCount {
    $ids = @(Get-Process -Name $serviceName -ErrorAction SilentlyContinue).Id
    return @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | Where-Object { $_.OwningProcess -in $ids -and $_.LocalAddress -eq '127.0.0.1' }).Count
}
function Get-Leftovers {
    $left = @(Get-Process -Name 'tun2socks', 'openvpn' -ErrorAction SilentlyContinue | ForEach-Object { "process $($_.Name)" })
    $services = @(Get-Process -Name $serviceName -ErrorAction SilentlyContinue).Count
    if ($services -ne 1) { $left += "$services service processes" }
    if ((Get-TunnelServiceCount) -gt 0) { $left += 'WireGuard tunnel service' }
    $left += @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^tun2|CoCo' -and ($_.Status -eq 'Up' -or -not $_.Hidden) } | ForEach-Object { "adapter $($_.Name)" })
    $routes = Get-TunnelRouteCount
    if ($routes) { $left += "$routes routes" }
    $blocks = Get-Ipv6BlockCount
    if ($blocks) { $left += "$blocks IPv6 blocks" }
    $ports = Get-XrayPortCount
    if ($ports) { $left += "$ports open ports of XRay in the service" }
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
function Start-App([string[]]$arguments) {
    $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
    $start.WorkingDirectory = $InstallRoot
    $arguments | ForEach-Object { $start.ArgumentList.Add($_) }
    # The app writes its log there too, with addresses and ids. Read, so that the app never waits, and thrown away.
    $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    $started = [System.Diagnostics.Process]::Start($start)
    $null = $started.StandardOutput.BaseStream.CopyToAsync([System.IO.Stream]::Null)
    $null = $started.StandardError.BaseStream.CopyToAsync([System.IO.Stream]::Null)
    return $started
}
# Past the tunnel, from the address of the machine's own adapter.
function Test-Direct([string]$ip) {
    $client = [System.Net.Sockets.TcpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Parse($localIp), 0))
    try { return $client.ConnectAsync($ip, 80).Wait(4000) -and $client.Connected } catch { return $false } finally { $client.Dispose() }
}
function Test-DirectTries([string]$ip) { foreach ($try in 1..3) { if (Test-Direct $ip) { return $true } }; return $false }
# GitHub gives a machine up that cannot report for about 100 s. While the app is connected it cannot, so between the rounds
# the machine is online for longer than the minute between two reports.
$sinceBreak = [System.Diagnostics.Stopwatch]::StartNew(); $breakSeconds = 65; $breaks = 0
function Wait-Break { if ($sinceBreak.Elapsed.TotalSeconds -gt 30) { Note '  a break'; Start-Sleep -Seconds $breakSeconds; $script:breaks++; $sinceBreak.Restart() } }
function Stop-App { Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force; Start-Sleep -Seconds 2 }

# The end of a round: $wanted is 'Connect', 'Connected', or 'any' where the moment of the last press decides.
function Check-End([string]$round, [string]$wanted) {
    $end = Watch-State $button
    Check ($end -in 'Connect', 'Connected' -and $wanted -in 'any', $end) "${round}: ends as '$end' (expected: $wanted)"
    if ($end -eq 'Connected') { Check (Get-Page 10) "${round}: a page was fetched through the connection"; return }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        $left = @(Get-Leftovers); $sameDns = (Get-Dns) -eq $dnsBefore
        if ($left.Count -or -not $sameDns) { Start-Sleep -Milliseconds 500 }
    } while (($left.Count -or -not $sameDns) -and $watch.Elapsed.TotalSeconds -lt 15)
    Check ($left.Count -eq 0) "${round}: nothing is left behind$(if ($left.Count) { ": $($left -join ', ')" })"
    Check $sameDns "${round}: the DNS servers are as before"
    Check (Test-Online 15) "${round}: names and the internet work"
    Wait-Break
}
function Connect-First([string]$round) {
    if ($button.Current.Name -eq 'Connect') { $null = Press $button; $null = Watch-State $button }
    $ok = $button.Current.Name -eq 'Connected' -and (Get-Page 10)
    if (-not $ok) { Check $false "${round}: connected before the round" }
    return $ok
}
function Disconnect-First { if ($button.Current.Name -ne 'Connect') { $null = Press $button; $null = Watch-State $button }; Wait-Break }
function Wait-Text([string]$text, [int]$seconds) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $seconds) { if ($button.Current.Name -eq $text) { return $true }; Start-Sleep -Milliseconds 10 }
    return $false
}
# Two presses, and the least and the most time that can lie between them for the app: it counts from the moment it gets to a
# press, which this script cannot see. Reading the text makes the app answer, so the second press has been handled by then.
function Press-Twice([int]$gap) {
    $most = [System.Diagnostics.Stopwatch]::StartNew()
    $null = Press $button
    $least = [System.Diagnostics.Stopwatch]::StartNew()
    Start-Sleep -Milliseconds $gap
    $shown = $button.Current.Name
    $took = $least.ElapsedMilliseconds
    $null = Press $button
    $null = $button.Current.Name
    return [pscustomobject]@{ Least = $took; Most = $most.ElapsedMilliseconds; Shown = $shown }
}
# Near the limit both answers are right.
function Get-Expected($time, [string]$first, [string]$second) {
    if ($time.Most -lt $ignoredPressMsec - 50) { return $first }
    if ($time.Least -gt $ignoredPressMsec + 100) { return $second }
    return 'any'
}
# Opens the list of servers and picks $other. A real click, on the name of the current server: that area has no button a
# screen reader could press. It is just above the line "<method> | <address>".
function Select-Server([string]$round, [string]$method, [string]$other) {
    $line = Find-Button $app @("$method | $localIp") 5
    if ($line) {
        $area = $line.Current.BoundingRectangle
        [Mouse]::Click([int]($area.X + $area.Width / 2), [int]($area.Y - $area.Height / 2))
        Start-Sleep -Seconds 2
    }
    $row = Find-Button $app @($other) 5
    Check ($null -ne $row) "${round}: the list of servers is open"
    if ($row) { $null = Press $row; Start-Sleep -Milliseconds 500 } else { Show-Elements $app 'instead of the list of servers' }
}

$process = Start-Process -FilePath $InstallerPath -ArgumentList @('install', '--root', "`"$InstallRoot`"", '--accept-licenses', '--default-answer', '--confirm-command') -PassThru `
    -RedirectStandardOutput "$OutputDirectory\install.log" -RedirectStandardError "$OutputDirectory\install.err"
Check ($process.WaitForExit(600000)) 'the app was installed'
$serviceName = 'CoCoVPN-service'; $appName = 'CoCoVPN'; $appExe = Join-Path $InstallRoot 'CoCoVPN.exe'
Enable-ServiceDumps
if ((Get-Service $serviceName).Status -ne 'Running') { Start-Service $serviceName }
Stop-App
$dnsBefore = Get-Dns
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
Push-Location "$PSScriptRoot\allow-program"; & go build -mod=readonly -o "$env:RUNNER_TEMP\allow-program.exe" . ; Pop-Location
@{ log = @{ loglevel = 'none'; access = 'none'; error = 'none' }
   inbounds = @(@{ listen = '0.0.0.0'; port = 18443; protocol = 'vless'; settings = @{ clients = @(@{ id = $id }); decryption = 'none' } })
   outbounds = @(@{ protocol = 'freedom'; settings = @{ redirect = '127.0.0.1:18080' } }) } | ConvertTo-Json -Depth 8 | Set-Content "$xrayDir\server.json"
$rule = New-NetFirewallRule -DisplayName 'CoCo VPN test server' -Direction Inbound -Protocol TCP -LocalPort 18443 -Action Allow
$rule2 = New-NetFirewallRule -DisplayName 'CoCo VPN test peer' -Direction Inbound -Protocol UDP -LocalPort 31883 -Action Allow
$target = Start-Process "$env:RUNNER_TEMP\xray-target.exe" -ArgumentList '-port', '18080', '-token', $token -PassThru -NoNewWindow
$xray = Start-Process "$xrayDir\xray.exe" -ArgumentList 'run', '-c', "`"$xrayDir\server.json`"" -PassThru -NoNewWindow -RedirectStandardOutput "$env:TEMP\x.out" -RedirectStandardError "$env:TEMP\x.err"
$awg = (Start-Peer "$env:RUNNER_TEMP\tunnel-peer.exe" 31883 $true)
# While the app reconnects it blocks the internet, and the server on this computer with it. A real server is elsewhere.
$allow = Start-Process "$env:RUNNER_TEMP\allow-program.exe" -ArgumentList '-program', "`"$xrayDir\xray.exe`"" -PassThru -NoNewWindow -RedirectStandardOutput "$env:TEMP\allow.out" -RedirectStandardError "$env:TEMP\allow.err"
Start-Sleep -Seconds 2
Note "  servers run: xray $(-not $xray.HasExited), target $(-not $target.HasExited), may be reached at any time $(-not $allow.HasExited)"

$link = "vless://$id@${localIp}:18443?type=tcp&security=none&encryption=none#QuickXray"
$c = $awg.Config
# Nothing listens on this port, so the app stays at 'Connecting...'.
$conf = (@('[Interface]', "PrivateKey = $($c.clientPrivateKey)", "Address = $($c.clientIp)/32", 'DNS = 1.1.1.1, 1.0.0.1', 'MTU = 1280') +
    @($c.awg.PSObject.Properties | ForEach-Object { "$($_.Name) = $($_.Value)" }) +
    @('[Peer]', "PublicKey = $($c.peerPublicKey)", "PresharedKey = $($c.presharedKey)", "AllowedIPs = $($c.peerIp)/32", "Endpoint = ${localIp}:31899", 'PersistentKeepalive = 25')) -join "`n"

try {
    # The first start creates the settings, the second one reads them. Without the date the app switches its log off again.
    $app = Start-App @('--import', $conf); $null = Find-Button $app $states 60; Start-Sleep -Seconds 3; Stop-App
    New-ItemProperty $settings -Name killSwitchEnabled -Value $KillSwitch -PropertyType String -Force | Out-Null
    New-ItemProperty $settings -Name saveLogs -Value 'true' -PropertyType String -Force | Out-Null
    New-ItemProperty $settings -Name logEnableDate -Value (Get-Date -Format s) -PropertyType String -Force | Out-Null
    Check (@(Get-Leftovers).Count -eq 0) 'nothing of a connection is there before the first one'
    $directIp = [string](Resolve-DnsName 'www.msftconnecttest.com' -Type A | Where-Object IPAddress | Select-Object -First 1).IPAddress
    Check (Test-DirectTries $directIp) 'the internet answers without a connection'
    $app = Start-App @('--import', $link, '--connect', '1')
    $button = Find-Button $app $states 60
    Check ((Watch-State $button) -eq 'Connected' -and (Get-Page 10)) "the app connected through XRay, kill switch $KillSwitch"
    # The check for leftovers must see what it looks for.
    $now = @(Get-Leftovers)
    Check ($now -match 'process tun2socks' -and $now -match 'adapter' -and $now -match 'routes' -and $now -match 'IPv6 blocks' -and $now -match 'open ports') "the check for leftovers sees a running connection: $($now -join ', ')"

    $direct = Test-DirectTries $directIp
    Check ($direct -eq ($KillSwitch -eq 'false')) "the way past the tunnel is $(if ($direct) { 'open' } else { 'closed' }), kill switch $KillSwitch"

    foreach ($gap in 0, 50, 200, 800) {
        if (-not (Connect-First "disconnect pressed twice, $gap ms")) { continue }
        $time = Press-Twice $gap
        # On a slow machine the first disconnect is still running, and the second press belongs to it.
        $expected = Get-Expected $time 'Connect' $(if ($time.Shown -eq 'Connect') { 'Connected' } else { 'any' })
        Check-End "disconnect pressed twice, $gap ms ($($time.Least) to $($time.Most))" $expected
    }
    foreach ($gap in 0, 50, 200, 800, 1500) {
        Disconnect-First; Start-Sleep -Milliseconds 700
        $time = Press-Twice $gap
        Check-End "connect, then pressed again after $gap ms ($($time.Least) to $($time.Most))" (Get-Expected $time 'Connected' 'Connect')
    }
    Disconnect-First; Start-Sleep -Milliseconds 700
    1..8 | ForEach-Object { $null = Press $button; Start-Sleep -Milliseconds 150 }
    Check-End 'eight presses, 150 ms apart' 'any'

    $round = 'disconnect during a download'
    if (Connect-First $round) {
        # The bytes are counted outside the job: its last read can wait for long after the connection has gone.
        $flow = @{ bytes = 0; error = '' }
        $null = Start-ThreadJob -ArgumentList $pageUrl, $flow -ScriptBlock {
            param($url, $flow)
            # Without the search for a proxy: it asks the local network, which the kill switch blocks, and waits for seconds.
            $handler = New-Object System.Net.Http.HttpClientHandler; $handler.UseProxy = $false
            $client = New-Object System.Net.Http.HttpClient $handler
            try { $s = $client.GetStreamAsync("${url}big").Result; $buffer = New-Object byte[] 65536; while (($n = $s.Read($buffer, 0, $buffer.Length)) -gt 0) { $flow.bytes += $n } } catch { $flow.error = $_.Exception.GetBaseException().Message }
        }
        $started = [System.Diagnostics.Stopwatch]::StartNew()
        while ($flow.bytes -le 1MB -and -not $flow.error -and $started.Elapsed.TotalSeconds -lt 15) { Start-Sleep -Milliseconds 100 }
        Check ($flow.bytes -gt 1MB) "${round}: data is flowing ($([int]($flow.bytes / 1KB)) KB after $([Math]::Round($started.Elapsed.TotalSeconds, 1)) s$(if ($flow.error) { ", $($flow.error)" }))"
        $before = $breaks
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $time = Press-Twice 0
        Check-End $round (Get-Expected $time 'Connect' 'Connected')
        $took = [int]($watch.Elapsed.TotalSeconds - ($breaks - $before) * $breakSeconds)
        Check ($took -lt 35) "${round}: finished after $took s"
    }

    $round = 'another server while connected'
    if (Connect-First $round) {
        Select-Server $round 'XRay' 'Server 1'
        Check (Test-AppText $app 'Unable change server while there is an active connection') "${round}: the app refuses and says why"
        Check ($button.Current.Name -eq 'Connected' -and (Get-Page 10)) "${round}: the connection still works"
    }
    Disconnect-First
    Stop-App; Start-Sleep -Seconds 3

    # The wake-up notice (windows-wake.ps1), and a press while the app reconnects.
    $app = Start-App @('--connect', '1'); $button = Find-Button $app $states 60
    $null = Watch-State $button
    $round = 'wake-up'
    if (Connect-First $round) {
        Check ((Invoke-PowerWindow -Resume) -eq 'windows: 1, sent: True True') "${round}: the service got the message"
        Check (Wait-Text 'Reconnecting...' 15) "${round}: the app reconnects"
        Check-End $round 'Connected'
        $round = 'disconnect while reconnecting'
        $null = Invoke-PowerWindow -Resume
        Check (Wait-Text 'Reconnecting...' 15) "${round}: the app reconnects"
        $null = Press $button
        Check-End $round 'Connect'
    }
    Stop-App; Start-Sleep -Seconds 3

    # AmneziaWG, and nothing answers: the app is surely still connecting when the button is pressed.
    $round = 'cancelling a server that does not answer'
    $app = Start-App @('--connect', '0'); $button = Find-Button $app $states 60
    Check (Wait-Text 'Connecting...' 20) "${round}: the app is connecting"
    Start-Sleep -Seconds 3
    $null = Press-Twice 0
    Check-End $round 'Connect'

    $round = 'another server while connecting'
    $null = Press $button
    Check (Wait-Text 'Connecting...' 10) "${round}: the app is connecting"
    Select-Server $round 'AWG' 'QuickXray'
    Disconnect-First
    Check-End $round 'Connect'
    # The chosen server is the one the app now connects to: the other one does not answer.
    $null = Press $button
    Check-End "${round}, then connecting" 'Connected'
    Disconnect-First
    Check-End "${round}, the end" 'Connect'

    $app.Refresh()
    Check (-not $app.HasExited -and $app.Responding) 'the app is running and answers'
    $log = Join-Path $env:APPDATA 'CoCoVPN\CoCoVPN\log\CoCoVPN.log'
    $count = { param($text) @(Select-String -LiteralPath $log -SimpleMatch $text -ErrorAction SilentlyContinue).Count }
    Check ((& $count 'XrayProtocol::start()') -gt 0) 'the app wrote its log'
    # How often a request really met a running one. A report, not a condition: it depends on the speed of the machine.
    foreach ($known in 'a request waits for the running operation', 'a repeated disconnect joins the running one', 'Reconnect triggered. Reconnecting') { Note "  $(& $count $known) x $known" }
    # 'Failed to stop xray' and 'Failed to start routing ipv6' are not here: every disconnect writes them. What they are
    # about is looked at after each round (Get-Leftovers).
    foreach ($bad in 'Tun2socks process', 'Failed to start xray', 'Failed to restore resolvers', 'Failed to disable killswitch') {
        $times = & $count $bad
        Check ($times -eq 0) "not in the app's log: $bad ($times)"
    }
    $crashes = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; StartTime = (Get-Date).AddMinutes(-30) } -ErrorAction SilentlyContinue | Where-Object { $_.Message -match 'CoCoVPN|tun2socks' })
    Check ($crashes.Count -eq 0) 'Windows recorded no crash'
} catch {
    Check $false "stopped: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
    Stop-App
    if ($failures.Count) { Note '  the end of the app''s log'; Get-Content -LiteralPath "$env:APPDATA\CoCoVPN\CoCoVPN\log\CoCoVPN.log" -Tail 400 -ErrorAction SilentlyContinue | ForEach-Object { Note "    $_" } }
    try { Test-ServiceEnds 'during the rounds' } catch { Check $false "the service's ends: $($_.Exception.Message)" }
    $xray, $target, $allow, $awg.Process | Where-Object { $_ -and -not $_.HasExited } | ForEach-Object { $_.Kill() }
    $rule, $rule2 | Remove-NetFirewallRule
}
if ($failures.Count) { Note "RESULT: FAILED ($($failures.Count)): $($failures -join '; ')"; exit 1 }
Note 'RESULT: PASSED'
