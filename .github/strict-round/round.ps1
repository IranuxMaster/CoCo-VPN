# The strict kill switch in the installed app: what the firewall lets through before, during and after a connection.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory, [string]$InstallRoot = 'C:\CoCo VPN smoke',
    [Parameter(Mandatory)] [ValidateSet('silent', 'working', 'openvpn')] [string]$Part)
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

# A question for the root name from this script, which is not a part of the app. Any answer counts.
function Test-Resolver([string]$ip, [int]$tries = 3) {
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

function Test-Port([string]$ip, [int]$port, [int]$ms = 3000) {
    $client = New-Object System.Net.Sockets.TcpClient
    try { return ($client.ConnectAsync($ip, $port).Wait($ms) -and $client.Connected) } catch { return $false } finally { $client.Dispose() }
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

function New-DnsTunnelProfile([string]$resolver, [string]$publicKey) {
    $xray = @{
        log = @{ loglevel = 'error' }
        inbounds = @(@{ listen = '127.0.0.1'; port = 10808; protocol = 'socks'; settings = @{ udp = $true } })
        outbounds = @(@{ protocol = 'vless'; settings = @{ vnext = @(@{ address = '127.0.0.1'; port = 8053; users = @(@{ id = '00000000-0000-4000-8000-000000000001'; encryption = 'none' }) }) }
            streamSettings = @{ network = 'tcp'; security = 'none' } })
        dnstt = @{ domain = 't.coco-ci.example'; pubkey = $publicKey; resolvers = @("udp:${resolver}:53") }
    } | ConvertTo-Json -Depth 12 -Compress
    return @{
        containers = @(@{ container = 'amnezia-dnstt'; dnstt = @{ last_config = $xray; isThirdPartyConfig = $true; port = '53'; transport_proto = 'udp' } })
        defaultContainer = 'amnezia-dnstt'; description = 'Strict round'; hostName = '203.0.113.10'; dns1 = '1.1.1.1'; dns2 = '1.0.0.1'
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
    # --- the profile and the address it needs
    if ($Part -eq 'silent') {
        $address = '8.8.8.8'
        $data = New-DnsTunnelProfile $address ('0123456789abcdef' * 4)
        $program = 'dnstt-client'
    } elseif ($Part -eq 'working') {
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
        # The app sends its resolver through the network's gateway. This one is on a network inside this computer.
        $adapter = (Find-NetRoute -RemoteIPAddress $address | Select-Object -First 1).InterfaceIndex
        Set-NetIPInterface -InterfaceIndex $adapter -AddressFamily IPv4 -InterfaceMetric 1
        New-NetRoute -DestinationPrefix "$address/32" -InterfaceIndex $adapter -NextHop 0.0.0.0 -RouteMetric 0 -PolicyStore ActiveStore | Out-Null
        $data = New-DnsTunnelProfile $address $key.Trim()
        $program = 'dnstt-client'
    } else {
        $address = '1.1.1.1'
        $openssl = 'C:\Program Files\Git\usr\bin\openssl.exe'
        & $openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=strict-round' -keyout "$env:RUNNER_TEMP\k.pem" -out "$env:RUNNER_TEMP\c.pem" 2>$null
        $cert = (Get-Content "$env:RUNNER_TEMP\c.pem") -join "`n"; $private = (Get-Content "$env:RUNNER_TEMP\k.pem") -join "`n"
        $data = @('client', 'dev tun', 'proto tcp-client', "remote $address 443", 'nobind', 'persist-key', 'persist-tun', 'cipher AES-256-GCM', 'verb 3',
            '<ca>', $cert, '</ca>', '<cert>', $cert, '</cert>', '<key>', $private, '</key>') -join "`n"
        $program = 'openvpn'
    }
    $isReachable = if ($Part -eq 'openvpn') { { Test-Port $address 443 } } else { { Test-Resolver $address } }

    $isReady = & $isReachable
    Check $isReady 'before: the address answers this script'
    if (-not $isReady) { Get-Content "$OutputDirectory\peer.*" -ErrorAction SilentlyContinue | ForEach-Object { Note "  server: $_" }; throw 'nothing to compare with' }
    $watchdog = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-Command',
        "`"Start-Sleep 330; Set-ItemProperty '$serviceKey' strictKillSwitchEnabled false; Get-Process -Name '$serviceName' | Stop-Process -Force`"")
    Set-Strict $true
    Check (-not (Test-Internet $internetIp)) 'strict kill switch on: no internet without a connection'
    Check (-not (& $isReachable)) 'strict kill switch on: the address does not answer this script'

    # --- the first connection
    $app = Start-App @('--import', $data, '--connect', '0')
    Check (Wait-Process $program $true 60) "the app started $program"

    if ($Part -eq 'silent') {
        Check (Wait-Text $app 'Connecting' 20) 'the app is connecting'
        Check (-not (Test-Resolver $address 8)) 'while connecting: the resolver does not answer this script'
        Check (Wait-Text $app 'did not answer' 75) 'the app says that the server did not answer'
        Check (Wait-Process $program $false 10) "after the failed connection: $program has ended"
        Check (-not (Test-Resolver $address 4)) 'after the failed connection: the resolver does not answer this script'
        Check (-not (Test-Internet $internetIp)) 'after the failed connection: no internet'
        # A moment with the internet, so that GitHub does not lose this machine.
        $app.Kill(); $app.WaitForExit()
        Set-Strict $false
        Check (Wait-Internet $internetIp 15) 'the internet is back in between'
        Start-Sleep -Seconds 15
        Set-Strict $true
        Check (-not (Test-Resolver $address)) 'strict kill switch on again: the resolver does not answer this script'
        $app = Start-App @('--connect', '0')
        Check (Wait-Process $program $true 30) "the app started $program again"
        Start-Sleep -Seconds 2
    }
    if ($Part -eq 'working') {
        Check (Wait-Text $app 'Connected' 60) 'the app says that it is connected'
        function Get-Page { try { return [string](Invoke-WebRequest -Uri 'http://198.51.100.1/' -TimeoutSec 15 -NoProxy).Content } catch { Note "  page: $($_.Exception.Message)"; return '' } }
        $page = ''; for ($i = 0; $i -lt 4 -and $page -ne $token; $i++) { $page = Get-Page }
        Check ($page -eq $token) 'connected: a page came through the tunnel'
        Check (-not (Test-Resolver $address 8)) 'connected: the resolver does not answer this script'
        $page = ''; for ($i = 0; $i -lt 4 -and $page -ne $token; $i++) { $page = Get-Page }
        Check ($page -eq $token) 'connected: a page still came through the tunnel after that'
    }
    if ($Part -eq 'openvpn') {
        $isAllowed = $false
        for ($i = 0; $i -lt 20 -and -not $isAllowed; $i++) { $isAllowed = Test-Port $address 443 1000 }
        Check $isAllowed 'while connecting: the address of the server is allowed'
    }

    # --- the user ends it
    # OpenVPN itself starts again after a while without an answer, and the button then says so.
    $button = if ($Part -eq 'working') { 'Connected' } elseif ($Part -eq 'openvpn' -and (Wait-Text $app 'Reconnecting...' 15)) { 'Reconnecting...' } else { 'Connecting...' }
    Check (Invoke-AppButton $app $button) 'disconnect'
    Check (Wait-Process $program $false 20) "after disconnecting: $program has ended"
    Start-Sleep -Seconds 2
    Check (-not (& $isReachable)) 'after disconnecting: the address does not answer this script'
    Check (-not (Test-Internet $internetIp)) 'after disconnecting: no internet'
    Check (-not $watchdog.HasExited) 'all of this without the watchdog'

    $app.Kill(); $app.WaitForExit(); $app = $null
    Set-Strict $false
    Check (Wait-Internet $internetIp 15) 'strict kill switch off: the internet is back'
    Check (& $isReachable) 'strict kill switch off: the address answers this script again'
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
