# Temporary: readings of the installed app with a DNS tunnel and different settings.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory, [string]$InstallRoot = 'C:\CoCo VPN smoke',
    [Parameter(Mandatory)] [ValidateSet('a', 'b', 'c', 'd')] [string]$Case)
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$failures = New-Object System.Collections.Generic.List[string]
$clock = [System.Diagnostics.Stopwatch]::StartNew()
function Note([string]$line) { Write-Host ('[{0,6:n1}] {1}' -f $clock.Elapsed.TotalSeconds, $line) }
function Check([bool]$passed, [string]$what) { if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) } }
. (Join-Path $PSScriptRoot '..\..\deploy\smoke\windows-tunnel.ps1')
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes

$serviceName = 'CoCoVPN-service'; $appName = 'CoCoVPN'; $appExe = Join-Path $InstallRoot 'CoCoVPN.exe'
$appKey = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
$serviceKey = 'HKLM:\Software\CoCoVPN\CoCoVPN'

function Get-Reading([string]$ip, [int]$tries = 3) {
    for ($i = 0; $i -lt $tries; $i++) {
        $udp = New-Object System.Net.Sockets.UdpClient
        try {
            $udp.Client.ReceiveTimeout = 1500
            $udp.Connect($ip, 53)
            $question = [byte[]](0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 1)
            $null = $udp.Send($question, $question.Length)
            $from = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
            if ($udp.Receive([ref]$from).Length -gt 0) { return $true }
        } catch { $script:lastResolverError = $_.Exception.GetBaseException().Message } finally { $udp.Dispose() }
    }
    return $false
}

function Set-Strict([bool]$on) {
    $value = "$on".ToLowerInvariant()
    foreach ($key in $appKey, $serviceKey) { if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null } }
    New-ItemProperty $appKey -Name strictKillSwitchEnabled -Value $value -PropertyType String -Force | Out-Null
    New-ItemProperty $serviceKey -Name strictKillSwitchEnabled -Value $value -PropertyType String -Force | Out-Null
    Restart-Service $serviceName -Force
    Start-Sleep -Seconds 3
}

function Start-App([string[]]$arguments) {
    $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
    $start.WorkingDirectory = $InstallRoot
    $arguments | ForEach-Object { $start.ArgumentList.Add($_) }
    return [System.Diagnostics.Process]::Start($start)
}

function Wait-Process([string]$name, [bool]$running, [int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    do {
        if ([bool](Get-Process -Name $name -ErrorAction SilentlyContinue) -eq $running) { return $true }
        Start-Sleep -Milliseconds 250
    } while ((Get-Date) -lt $deadline)
    return $false
}

function Wait-Text($app, [string]$text, [int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    $ofApp = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ProcessIdProperty), $app.Id
    do {
        $names = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofApp) | ForEach-Object {
            $_.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) } |
            Where-Object { -not $_.Current.IsOffscreen } | ForEach-Object { $_.Current.Name } | Where-Object { $_ })
        if ($names | Where-Object { $_.Contains($text) }) { return $true }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    Note "  no text '$text'; the app shows: $($names -join ' | ')"
    return $false
}

function New-DnsTunnelProfile([string]$resolver, [string]$publicKey, [string]$first, [string]$second) {
    $xray = @{
        log = @{ loglevel = 'error' }
        inbounds = @(@{ listen = '127.0.0.1'; port = 10808; protocol = 'socks'; settings = @{ udp = $true } })
        outbounds = @(@{ protocol = 'vless'; settings = @{ vnext = @(@{ address = '127.0.0.1'; port = 8053; users = @(@{ id = '00000000-0000-4000-8000-000000000001'; encryption = 'none' }) }) }
            streamSettings = @{ network = 'tcp'; security = 'none' } })
        dnstt = @{ domain = 't.coco-ci.example'; pubkey = $publicKey; resolvers = @("udp:${resolver}:53") }
    } | ConvertTo-Json -Depth 12 -Compress
    return @{
        containers = @(@{ container = 'amnezia-dnstt'; dnstt = @{ last_config = $xray; isThirdPartyConfig = $true; port = '53'; transport_proto = 'udp' } })
        defaultContainer = 'amnezia-dnstt'; description = 'Round'; hostName = '203.0.113.10'; dns1 = $first; dns2 = $second
    } | ConvertTo-Json -Depth 8 -Compress
}

# --- install, with the internet still there
$p = Start-Process -FilePath $InstallerPath -ArgumentList @('install', '--root', "`"$InstallRoot`"", '--accept-licenses', '--default-answer', '--confirm-command') -PassThru -RedirectStandardOutput "$OutputDirectory\install.log" -RedirectStandardError "$OutputDirectory\install.err"
Check ($p.WaitForExit(600000) -and $p.ExitCode -eq 0) 'installed'
if ((Get-Service $serviceName).Status -ne 'Running') { Start-Service $serviceName }
Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
$internetIp = Get-InternetIp
$app = $null; $wsl = $null; $watchdog = $null

try {
        $token = [guid]::NewGuid().ToString('n')
        & wsl.exe --import tunnelpeer "$env:RUNNER_TEMP\tunnelpeer" "$env:RUNNER_TEMP\rootfs.tar.gz" --version 2 | Out-Null
        Check ($LASTEXITCODE -eq 0) 'the machine for the test server exists'
        $bin = (& wsl.exe -d tunnelpeer -u root wslpath -a ("$env:RUNNER_TEMP\peer" -replace '\\', '/')).Trim()
        & wsl.exe -d tunnelpeer -u root sh -c "cp $bin/* /tmp/ && chmod 755 /tmp/peer /tmp/dnstt-server"
        # Only on this address: another DNS server listens on the machine's own ones.
        $address = ((& wsl.exe -d tunnelpeer -u root ip -4 -o addr show eth0) -join ' ' | Select-String 'inet (\d+(\.\d+){3})').Matches[0].Groups[1].Value
        $wsl = Start-Process wsl.exe -ArgumentList '-d', 'tunnelpeer', '-u', 'root', '/tmp/peer', '-token', $token, '-udp', "${address}:53" -PassThru -WindowStyle Hidden -RedirectStandardOutput "$OutputDirectory\peer.out" -RedirectStandardError "$OutputDirectory\peer.err"
        $key = ''
        for ($i = 0; $i -lt 30 -and -not $key; $i++) {
            Start-Sleep -Seconds 1
            $key = "$(@(Get-Content "$OutputDirectory\peer.out") | Where-Object { $_ -match '^pubkey ' } | Select-Object -First 1)" -replace '^pubkey ', ''
        }
        if (-not $key) {
            & wsl.exe -d tunnelpeer -u root sh -c "ls -l $bin /tmp; uname -a" 2>&1 | ForEach-Object { Note "  $_" }
            Get-Content "$OutputDirectory\peer.out", "$OutputDirectory\peer.err" | ForEach-Object { Note "  server: $_" }
            throw "the test server did not start (ended: $($wsl.HasExited))"
        }
        $adapter = (Find-NetRoute -RemoteIPAddress $address | Select-Object -First 1).InterfaceIndex
        $outside = (Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1).InterfaceIndex
        # Metrics as on a usual computer (25 for the adapter, one more for the route) or the lowest ones.
        Set-NetIPInterface -InterfaceIndex $outside -AddressFamily IPv4 -InterfaceMetric 25
        $adapterMetric, $routeMetric = if ($Case -in 'a', 'b') { 25, 25 } else { 1, 0 }
        Set-NetIPInterface -InterfaceIndex $adapter -AddressFamily IPv4 -InterfaceMetric $adapterMetric
        New-NetRoute -DestinationPrefix "$address/32" -InterfaceIndex $adapter -NextHop 0.0.0.0 -RouteMetric $routeMetric -PolicyStore ActiveStore | Out-Null
        $first, $second = switch ($Case) { 'a' { '1.1.1.1', '1.0.0.1' } 'd' { '1.1.1.1', $address } default { $address, '1.0.0.1' } }
        $data = New-DnsTunnelProfile $address $key.Trim() $first $second
        $program = 'dnstt-client'
    if (-not (Get-Reading $address)) { Get-Content "$OutputDirectory\peer.*" | ForEach-Object { Note "  server: $_" }; throw 'the test server is not ready' }
    $watchdog = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-Command',
        "`"Start-Sleep 330; Set-ItemProperty '$serviceKey' strictKillSwitchEnabled false; Get-Process -Name '$serviceName' | Stop-Process -Force`"")
    Set-Strict $true
    # --- the first connection
    $app = Start-App @('--import', $data, '--connect', '0')
    Check (Wait-Process $program $true 60) "the app started $program"

    $isShown = Wait-Text $app 'Connected' 60
    function Get-Page { try { return [string](Invoke-WebRequest -Uri 'http://198.51.100.1/' -TimeoutSec 10 -NoProxy).Content } catch { Note "  page: $($_.Exception.Message)"; return '' } }
    function Read-Page { for ($i = 0; $i -lt 3; $i++) { if ((Get-Page) -eq $token) { return 1 } }; return 0 }
    Start-Sleep -Seconds 2
    $routes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix "$address/32" | ForEach-Object { "$($_.InterfaceAlias) $($_.RouteMetric)+$($_.InterfaceMetric)" }) -join ', '
    $best = (Find-NetRoute -RemoteIPAddress $address | Select-Object -Last 1).InterfaceAlias
    $r1 = Read-Page
    $r2 = 0; for ($i = 0; $i -lt 8; $i++) { $r2 += [int](Get-Reading $address 1) }
    $r3 = Read-Page
    Note "READINGS case $Case shown=$([int]$isShown) r1=$r1 r2=$r2 r3=$r3 best='$best' routes=[$routes]"

    # --- the user ends it
    Check (Invoke-AppButton $app 'Connected') 'disconnect'
    Check (Wait-Process $program $false 20) "after disconnecting: $program has ended"
    Start-Sleep -Seconds 2
    Check (-not $watchdog.HasExited) 'all of this without the watchdog'

    $app.Kill(); $app.WaitForExit(); $app = $null
    Set-Strict $false
    Check (Wait-Internet $internetIp 15) 'the internet is back'
} catch {
    Check $false "round: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
    if ($app -and -not $app.HasExited) { $app.Kill() }
    Set-Strict $false
    if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
    if ($wsl) { & wsl.exe --terminate tunnelpeer | Out-Null }
}
if ($failures.Count) { Note "RESULT: $($failures.Count) not as expected"; exit 1 }
Note 'RESULT: PASSED'
