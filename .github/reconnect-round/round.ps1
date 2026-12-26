# A reconnect in the installed app, while another program keeps asking for a page.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory, [string]$InstallRoot = 'C:\CoCo VPN smoke',
    [Parameter(Mandatory)] [ValidateSet('xray', 'dnstt')] [string]$Method, [Parameter(Mandatory)] [ValidateSet('on', 'off', 'strict')] [string]$KillSwitch,
    [Parameter(Mandatory)] [ValidateSet('reconnect', 'ends', 'again')] [string]$Part)
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$failures = New-Object System.Collections.Generic.List[string]
$clock = [System.Diagnostics.Stopwatch]::StartNew()
# The log is public: no address, id or key.
function Hide([string]$text) {
    $text = $text -replace '\b\d{1,3}(\.\d{1,3}){3}\b', '<ip>' -replace '(?i)\b[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\b', '<id>'
    return $text -replace '(?i)\b(?:[0-9a-f]{1,4}:){2,}[0-9a-f:]*', '<ip6>' -replace '[A-Za-z0-9+/_-]{32,}={0,2}', '<long>'
}
function Note([string]$line) { if ($Part -eq 'again' -and $line -notmatch '^(PASS|FAIL|RESULT)') { Mark $line; return }; Write-Host ('[{0,6:n1}] {1}' -f $clock.Elapsed.TotalSeconds, (Hide $line)) }
function Check([bool]$passed, [string]$what) { if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) } }
. (Join-Path $PSScriptRoot '..\..\deploy\smoke\windows-tunnel.ps1')
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$AE = [System.Windows.Automation.AutomationElement]
$invokePattern = [System.Windows.Automation.InvokePattern]::Pattern

$serviceName = 'CoCoVPN-service'; $appName = 'CoCoVPN'; $appExe = Join-Path $InstallRoot 'CoCoVPN.exe'
$appKey = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'; $serviceKey = 'HKLM:\Software\CoCoVPN\CoCoVPN'
$states = 'Connect', 'Connecting...', 'Connected', 'Disconnecting...', 'Reconnecting...', 'Preparing...'
$unblock = 'Disconnect and unblock the internet'   # the button of the app's notice
$token = [guid]::NewGuid().ToString('n')

$times = Join-Path $OutputDirectory 'times.txt'
function Mark([string]$what, [long]$at = (Get-Now)) { Add-Content -LiteralPath $times -Value "$at $what" }
function Get-Now { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
function Set-Option([string]$key, [string]$name, [string]$value) {
    if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
    New-ItemProperty $key -Name $name -Value $value -PropertyType String -Force | Out-Null
}
function Set-Strict([bool]$on) {
    foreach ($key in $appKey, $serviceKey) { Set-Option $key 'strictKillSwitchEnabled' "$on".ToLowerInvariant() }
    Restart-Service $serviceName -Force
    Start-Sleep -Seconds 3
}
function Start-App([string[]]$arguments) {
    $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
    $start.WorkingDirectory = $InstallRoot
    $arguments | ForEach-Object { $start.ArgumentList.Add($_) }
    return [System.Diagnostics.Process]::Start($start)
}
function Find-Button($app, [string[]]$names, [int]$seconds) {
    $ofApp = New-Object System.Windows.Automation.PropertyCondition ($AE::ProcessIdProperty), $app.Id
    $deadline = (Get-Date).AddSeconds($seconds)
    do {
        foreach ($window in $AE::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofApp)) {
            $hit = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) |
                Where-Object { $_.Current.Name -in $names -and -not $_.Current.IsOffscreen -and $_.GetSupportedPatterns() -contains $invokePattern } | Select-Object -First 1
            if ($hit) { return $hit }
        }
        Start-Sleep -Milliseconds 300
    } while ((Get-Date) -lt $deadline)
    throw "no button $($names -join ' / ')"
}
# Follows the button until it says $until. Gives the time (ms since 1970) of each text.
function Watch-Button($button, [string]$until, [int]$seconds, [switch]$Not) {
    $deadline = (Get-Date).AddSeconds($seconds); $last = ''
    while ((Get-Date) -lt $deadline) {
        $now = $button.Current.Name
        if ($now -ne $last) { Note "  the button says '$now'"; Mark "button $now"; $last = $now }
        if (($now -eq $until) -ne $Not) { return Get-Now }
        Start-Sleep -Milliseconds 40
    }
    return 0
}
function Get-BlockCount {
    return @(Get-ChildItem $env:ProgramData -Recurse -Filter "$serviceName*.log" -ErrorAction SilentlyContinue |
        ForEach-Object { Select-String -LiteralPath $_.FullName -SimpleMatch 'All traffic is blocked' }).Count
}

function Press($button) { Mark 'press'; $button.GetCurrentPattern($invokePattern).Invoke() }
# Waits until one of the app's visible texts contains $text, or with -Not until none does.
function Wait-AppText($app, [string]$text, [int]$seconds, [switch]$Not) {
    $ofApp = New-Object System.Windows.Automation.PropertyCondition ($AE::ProcessIdProperty), $app.Id
    $deadline = (Get-Date).AddSeconds($seconds)
    do {
        $seen = [bool]@($AE::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofApp) | ForEach-Object {
            $_.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) } |
            Where-Object { $_.Current.Name -and $_.Current.Name.Contains($text) -and -not $_.Current.IsOffscreen })
        if ($seen -ne $Not) { return $true }
        Start-Sleep -Milliseconds 300
    } while ((Get-Date) -lt $deadline)
    return $false
}
# Ends the program that carries the tunnel, again when it is started again, until the app has given up.
function Stop-Tunnel {
    Mark 'tunnel program ended'
    $deadline = (Get-Date).AddSeconds(40)
    while ($button.Current.Name -ne 'Connect' -and (Get-Date) -lt $deadline) {
        Get-Process -Name $(if ($wsl) { 'dnstt-client' } else { 'tun2socks' }) -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 100
    }
    Mark "after that the button says $($button.Current.Name)"
    return Get-Now
}
function Stop-Server { Mark 'server stopped'; if ($wsl) { & wsl.exe -d tunnelpeer -u root killall dnstt-server peer 2>&1 | Out-Null } else { $servers[1].Kill(); $servers[1].WaitForExit() } }
function Start-XrayServer { Start-Process "$xrayDir\xray.exe" -ArgumentList 'run', '-c', "`"$xrayDir\server.json`"" -PassThru -WindowStyle Hidden }

# --- the other program
function Start-Asker([string]$name) {
    $file = Join-Path $OutputDirectory "asker-$name.txt"
    $process = Start-Process "$env:RUNNER_TEMP\asker.exe" -ArgumentList '-ip', $pageIp, '-card', $localIp, '-token', $token, '-out', "`"$file`"" -PassThru -WindowStyle Hidden
    return @{ Process = $process; File = $file }
}
function Get-Answers($asker, [long]$from, [long]$to) {
    $stream = New-Object System.IO.StreamReader ([System.IO.File]::Open($asker.File, 'Open', 'Read', 'ReadWrite'))
    try { $lines = $stream.ReadToEnd() -split "`n" } finally { $stream.Dispose() }
    $all = @($lines | Where-Object { $_ -match '^\d+ \w+ \w+\s*$' } | ForEach-Object { $t, $k, $r = $_.Trim() -split ' '; [pscustomobject]@{ Time = [long]$t; Kind = $k; Result = $r } } |
        Where-Object { $_.Kind -in 'address', 'name' -and $_.Time -ge $from -and $_.Time -le $to })
    return @{ Asked = $all.Count; Tunnel = @($all | Where-Object Result -eq 'tunnel').Count; Other = @($all | Where-Object Result -eq 'other'); None = @($all | Where-Object Result -eq 'none').Count }
}

# --- install, with the internet still there
$p = Start-Process -FilePath $InstallerPath -ArgumentList @('install', '--root', "`"$InstallRoot`"", '--accept-licenses', '--default-answer', '--confirm-command') -PassThru -RedirectStandardOutput "$env:TEMP\install.log" -RedirectStandardError "$env:TEMP\install.err"
Check ($p.WaitForExit(600000) -and $p.ExitCode -eq 0) 'installed'
if ((Get-Service $serviceName).Status -ne 'Running') { Start-Service $serviceName }
Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
$internetIp = Get-InternetIp
$pageIp = ([System.Net.Dns]::GetHostAddresses('www.msftconnecttest.com') | Where-Object AddressFamily -eq 'InterNetwork' | Select-Object -First 1).IPAddressToString
$route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
$localIp = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
$app = $null; $wsl = $null; $watchdog = $null; $asker = $null; $servers = @()

try {
    if ($Method -eq 'xray') {
        $id = [guid]::NewGuid().ToString()
        $xrayDir = Join-Path $env:RUNNER_TEMP 'xray-server'
        @{ log = @{ loglevel = 'none'; access = 'none'; error = 'none' }
           inbounds = @(@{ listen = '0.0.0.0'; port = 18443; protocol = 'vless'; settings = @{ clients = @(@{ id = $id }); decryption = 'none' } })
           outbounds = @(@{ protocol = 'freedom'; settings = @{ redirect = '127.0.0.1:18080' } }) } | ConvertTo-Json -Depth 8 | Set-Content "$xrayDir\server.json"
        New-NetFirewallRule -DisplayName 'CoCo VPN test server' -Direction Inbound -Protocol TCP -LocalPort 18443 -Action Allow | Out-Null
        $servers += Start-Process "$env:RUNNER_TEMP\xray-target.exe" -ArgumentList '-port', '18080', '-token', $token -PassThru -WindowStyle Hidden
        $servers += Start-XrayServer
        Start-Sleep -Seconds 2
        Check (-not ($servers | Where-Object HasExited)) 'the test server runs'
        $hostPart = if ($Part -eq 'again') { ($localIp -replace '\.', '-') + '.sslip.io' } else { $localIp }
        $data = "vless://$id@${hostPart}:18443?type=tcp&security=none&encryption=none#QuickXray"
    } else {
        & wsl.exe --import tunnelpeer "$env:RUNNER_TEMP\tunnelpeer" "$env:RUNNER_TEMP\rootfs.tar.gz" --version 2 | Out-Null
        Check ($LASTEXITCODE -eq 0) 'the machine for the test server exists'
        $bin = (& wsl.exe -d tunnelpeer -u root wslpath -a ("$env:RUNNER_TEMP\peer" -replace '\\', '/')).Trim()
        & wsl.exe -d tunnelpeer -u root sh -c "cp $bin/* /tmp/ && chmod 755 /tmp/peer /tmp/dnstt-server"
        $address = ((& wsl.exe -d tunnelpeer -u root ip -4 -o addr show eth0) -join ' ' | Select-String 'inet (\d+(\.\d+){3})').Matches[0].Groups[1].Value
        $wsl = Start-Process wsl.exe -ArgumentList '-d', 'tunnelpeer', '-u', 'root', '/tmp/peer', '-token', $token, '-udp', "${address}:53" -PassThru -WindowStyle Hidden -RedirectStandardOutput "$env:TEMP\peer.out" -RedirectStandardError "$env:TEMP\peer.err"
        $key = ''
        for ($i = 0; $i -lt 30 -and -not $key; $i++) {
            Start-Sleep -Seconds 1
            $key = "$(@(Get-Content "$env:TEMP\peer.out") | Where-Object { $_ -match '^pubkey ' } | Select-Object -First 1)" -replace '^pubkey ', ''
        }
        if (-not $key) { throw 'the test server did not start' }
        # The app sends its resolver through the network's gateway. This one is on a network inside this computer.
        $adapter = (Find-NetRoute -RemoteIPAddress $address | Select-Object -First 1).InterfaceIndex
        Set-NetIPInterface -InterfaceIndex $adapter -AddressFamily IPv4 -InterfaceMetric 1
        New-NetRoute -DestinationPrefix "$address/32" -InterfaceIndex $adapter -NextHop 0.0.0.0 -RouteMetric 0 -PolicyStore ActiveStore | Out-Null
        $tunnel = @{
            log = @{ loglevel = 'error' }
            inbounds = @(@{ listen = '127.0.0.1'; port = 10808; protocol = 'socks'; settings = @{ udp = $true } })
            outbounds = @(@{ protocol = 'vless'; settings = @{ vnext = @(@{ address = '127.0.0.1'; port = 8053; users = @(@{ id = '00000000-0000-4000-8000-000000000001'; encryption = 'none' }) }) }
                streamSettings = @{ network = 'tcp'; security = 'none' } })
            dnstt = @{ domain = 't.coco-ci.example'; pubkey = $key.Trim(); resolvers = @("udp:${address}:53") }
        } | ConvertTo-Json -Depth 12 -Compress
        $data = @{
            containers = @(@{ container = 'amnezia-dnstt'; dnstt = @{ last_config = $tunnel; isThirdPartyConfig = $true; port = '53'; transport_proto = 'udp' } })
            defaultContainer = 'amnezia-dnstt'; description = 'Reconnect round'; hostName = '203.0.113.10'; dns1 = '1.1.1.1'; dns2 = '1.0.0.1'
        } | ConvertTo-Json -Depth 8 -Compress
    }

    $watchdog = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-Command',
        "`"Start-Sleep 540; Set-ItemProperty '$serviceKey' strictKillSwitchEnabled false; Get-Process -Name '$serviceName' | Stop-Process -Force`"")
    Set-Option $appKey 'appLanguage' 'en_US'
    Set-Option $appKey 'saveLogs' 'true'
    Set-Option $appKey 'logEnableDate' (Get-Date -Format s)
    Set-Option $appKey 'killSwitchEnabled' $(if ($KillSwitch -eq 'off') { 'false' } else { 'true' })
    Set-Strict ($KillSwitch -eq 'strict')

    $asker = Start-Asker 'before'; Mark 'before'; Start-Sleep -Seconds 4; $asker.Process.Kill()
    $app = Start-App @('--import', $data, '--connect', '0')
    $button = Find-Button $app $states 60
    $isConnected = (Watch-Button $button 'Connected' 60) -gt 0
    if ($Part -eq 'again') { Mark "first connection $isConnected" } else { Check $isConnected 'the app is connected' }
    Start-Sleep -Seconds 3

    if ($Part -eq 'reconnect') {
        foreach ($round in 1..$(if ($KillSwitch -eq 'strict') { 2 } else { 3 })) {
            $asker = Start-Asker $round
            $from = Get-Now
            Start-Sleep -Seconds 3
            $answers = Get-Answers $asker $from (Get-Now)
            Check ($answers.Tunnel -gt 0) "reconnect ${round}: the other program gets its page through the tunnel before it"
            $blocks = Get-BlockCount
            Mark "notice $round"
            $sent = Invoke-PowerWindow -Resume
            Check ($sent -eq 'windows: 1, sent: True True') "reconnect ${round}: the notice was sent"
            $started = Watch-Button $button 'Connected' 25 -Not
            $ended = Watch-Button $button 'Connected' 60
            Check ($started -gt 0 -and $ended -gt 0) "reconnect ${round}: the app reconnected"
            Start-Sleep -Seconds 4
            $to = Get-Now
            $during = Get-Answers $asker $started $ended; $after = Get-Answers $asker $ended $to; $whole = Get-Answers $asker $from $to
            Note "  reconnecting for $([Math]::Round(($ended - $started) / 1000, 1)) s; asked $($during.Asked) times meanwhile, $($after.Asked) times after it"
            if ($KillSwitch -ne 'off') {
                Check ($during.Asked -gt 0 -and $whole.Other.Count -eq 0) "reconnect ${round}: only the tunnel answered the other program, before, during and after"
            }
            Check ($after.Tunnel -gt 0) "reconnect ${round}: the other program gets its page through the tunnel again"
            $new = (Get-BlockCount) - $blocks
            Check ($new -eq $(if ($KillSwitch -eq 'on') { 1 } else { 0 })) "reconnect ${round}: the service's log has the line about its block $new times"
            $asker.Process.Kill()
        }
    }

    if ($Part -eq 'reconnect' -and $KillSwitch -eq 'on') {
        # The app is ended as soon as the block is there.
        $asker = Start-Asker 'ended'
        $from = Get-Now
        Start-Sleep -Seconds 2
        $blocks = Get-BlockCount
        Check ((Invoke-PowerWindow -Resume) -eq 'windows: 1, sent: True True') 'app ended while reconnecting: the notice was sent'
        for ($i = 0; $i -lt 300 -and (Get-BlockCount) -eq $blocks; $i++) { Start-Sleep -Milliseconds 30 }
        $isBlocked = (Get-BlockCount) -gt $blocks
        $app.Kill(); $app.WaitForExit(); $killed = Get-Now; Mark 'app ended'
        Check $isBlocked 'app ended while reconnecting: the block was there'
        $first = $null
        for ($i = 0; $i -lt 60 -and -not $first; $i++) { Start-Sleep -Seconds 1; $first = (Get-Answers $asker $killed (Get-Now)).Other | Select-Object -First 1 }
        $seconds = if ($first) { [Math]::Round(($first.Time - $killed) / 1000, 1) } else { 'more than 60' }
        Check ($null -ne $first -and $first.Time - $killed -le 35000) "app ended while reconnecting: the internet came back by itself within about 30 s ($seconds s)"
        $asker.Process.Kill()
        $app = Start-App @(); $button = Find-Button $app $states 60
        Note "  the app was opened again; the button says '$($button.Current.Name)'"
        if ($button.Current.Name -ne 'Connected') { $button.GetCurrentPattern($invokePattern).Invoke() }
        Check ((Watch-Button $button 'Connected' 60) -gt 0) 'after that the app connects again'
    }

    if ($Part -eq 'ends') {
        $isStrict = $KillSwitch -eq 'strict'
        $asker = Start-Asker 'ends'; $from = Get-Now
        Start-Sleep -Seconds 2
        $null = Stop-Tunnel
        Start-Sleep -Seconds $(if ($wsl -or $isStrict) { 10 } else { 60 })
        if (-not $isStrict) { Check (Wait-AppText $app $unblock 3) 'tunnel ended: the app shows its notice with the button to disconnect' }
        Check ((Get-Answers $asker $from (Get-Now)).Other.Count -eq 0) 'tunnel ended: nobody outside the tunnel answers the other program'

        $pressed = Get-Now; Press $button
        $connected = Watch-Button $button 'Connected' 60
        Check ($connected -gt 0) 'connect again: the app is connected'
        Start-Sleep -Seconds 4
        Check ((Get-Answers $asker $pressed (Get-Now)).Other.Count -eq 0) 'connect again: only the tunnel answers the other program'
        Check ((Get-Answers $asker $connected (Get-Now)).Tunnel -gt 0) 'connect again: the other program gets its page through the tunnel'
        if (-not $isStrict) { Check (Wait-AppText $app $unblock 5 -Not) 'connect again: the notice is gone' }

        if (-not $wsl) {
            $null = Stop-Tunnel
            Stop-Server
            $pressed = Get-Now; Press $button
            Check (Wait-AppText $app 'did not answer' 60) "server stopped: the app says that the server did not answer (after $([int](((Get-Now) - $pressed) / 1000)) s)"
            $null = Watch-Button $button 'Connect' 10
            Start-Sleep -Seconds 5
            if (-not $isStrict) { Check (Wait-AppText $app $unblock 3) 'server stopped: the app shows its notice' }
            Check ((Get-Answers $asker $pressed (Get-Now)).Other.Count -eq 0) 'server stopped: nobody outside the tunnel answers the other program'
            if (-not $isStrict) {
                $leave = Find-Button $app @($unblock) 5; $pressed = Get-Now; Press $leave
                Check (Wait-Internet $internetIp 15) 'disconnected: the internet is back'
                Start-Sleep -Seconds 3
                Check ((Get-Answers $asker $pressed (Get-Now)).Other.Count -gt 0) 'disconnected: the other program gets its page'
            }
            $servers += Start-XrayServer; Start-Sleep -Seconds 2
            Press $button
            Check ((Watch-Button $button 'Connected' 60) -gt 0) 'server running again: the app is connected'
        }
        if (-not $isStrict) {
            $null = Stop-Tunnel; Start-Sleep -Seconds 3
            $app.Kill(); $app.WaitForExit(); $killed = Get-Now; Mark 'app ended'
            $first = $null
            for ($i = 0; $i -lt 40 -and -not $first; $i++) { Start-Sleep -Milliseconds 500; $first = (Get-Answers $asker $killed (Get-Now)).Other | Select-Object -First 1 }
            Check ($null -ne $first) "app ended: the internet is back by itself (after $(if ($first) { [Math]::Round(($first.Time - $killed) / 1000, 1) } else { 'more than 20' }) s)"
            $app = Start-App @(); $button = Find-Button $app $states 60
        }
        $asker.Process.Kill()
    }

    if ($Part -eq 'again') {
        # No conditions: every time and state goes to the report.
        $asker = Start-Asker 'again'
        Start-Sleep -Seconds 2
        Clear-DnsClientCache; $null = Invoke-PowerWindow -Resume
        $null = Watch-Button $button 'Connected' 25 -Not; Mark "reconnected $(Watch-Button $button 'Connected' 60)"
        Start-Sleep -Seconds 3
        Stop-Server; Clear-DnsClientCache; $null = Invoke-PowerWindow -Resume
        $null = Watch-Button $button 'Connected' 25 -Not; $null = Watch-Button $button 'Connect' 60
        Mark "notice shown $(Wait-AppText $app $unblock 3)"
        $servers += Start-XrayServer; Start-Sleep -Seconds 2; Clear-DnsClientCache
        if ($button.Current.Name -ne 'Connected') { Press $button }
        Mark "connected after the server came back $(Watch-Button $button 'Connected' 60)"
        Start-Sleep -Seconds 3
        if ($button.Current.Name -eq 'Connected') { Press $button; $null = Watch-Button $button 'Connect' 30 }
        Start-Sleep -Seconds 3; Clear-DnsClientCache; Press $button
        Mark "connected after a disconnect $(Watch-Button $button 'Connected' 60)"
        Start-Sleep -Seconds 3
        $asker.Process.Kill()
    }

    if ($button.Current.Name -ne 'Connect') { $button.GetCurrentPattern($invokePattern).Invoke() }
    Check ((Watch-Button $button 'Connect' 30) -gt 0) 'the app disconnects'
    if ($KillSwitch -eq 'strict') { Check (-not (Test-Internet $internetIp)) 'strict kill switch: no internet without a connection' ; Set-Strict $false }
    Check (Wait-Internet $internetIp 15) 'the internet is there after that'
    Check (-not $watchdog.HasExited) 'all of this without the watchdog'
} catch {
    Check $false "round: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
    if ($app -and -not $app.HasExited) { $app.Kill() }
    if ($asker -and -not $asker.Process.HasExited) { $asker.Process.Kill() }
    try { Set-Strict $false } catch { Note "  $($_.Exception.Message)" }
    if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
    $servers | Where-Object { -not $_.HasExited } | ForEach-Object { $_.Kill() }
    if ($wsl) { & wsl.exe --terminate tunnelpeer | Out-Null }
    # Every single time and answer, for the people who run this. Encrypted: the log is public and holds only the checks.
    Get-ChildItem $env:ProgramData -Recurse -Filter "$serviceName*.log" -ErrorAction SilentlyContinue | ForEach-Object {
        Get-Content -LiteralPath $_.FullName | Select-String 'blocked|allow|reconnect|kill|firewall|wake' | Set-Content "$OutputDirectory\service.txt" }
    Get-Content -LiteralPath (Join-Path $env:APPDATA 'CoCoVPN\CoCoVPN\log\CoCoVPN.log') -ErrorAction SilentlyContinue | Select-String 'Xray|Reconnect|Failed|closed|answer|Connection' | Set-Content "$OutputDirectory\app.txt"
    $all = Get-ChildItem $OutputDirectory -Filter *.txt | ForEach-Object { "## $($_.Name)"; Get-Content -LiteralPath $_.FullName }
    Set-Content -LiteralPath "$env:TEMP\all.log" -Value $all
    Compress-Archive -LiteralPath "$env:TEMP\all.log" -DestinationPath "$env:TEMP\all.zip" -Force
    & 'C:\Program Files\Git\usr\bin\openssl.exe' cms -encrypt -binary -aes256 -outform PEM -in "$env:TEMP\all.zip" -out "$env:TEMP\all.pem" "$PSScriptRoot\report.pem"
    Get-Content "$env:TEMP\all.pem" | ForEach-Object { Write-Host $_ }
}
if ($failures.Count) { Note "RESULT: $($failures.Count) not as expected"; exit 1 }
Note 'RESULT: PASSED'
