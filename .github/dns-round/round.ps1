# Temporary: readings of the installed app with a DNS tunnel and different settings.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory, [string]$InstallRoot = 'C:\CoCo VPN smoke',
    [Parameter(Mandatory)] [ValidateSet('a', 'b', 'c', 'd')] [string]$Case)
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$failures = New-Object System.Collections.Generic.List[string]
$clock = [System.Diagnostics.Stopwatch]::StartNew()
$report = New-Object System.Collections.Generic.List[string]
# Details go only into the encrypted report at the end.
function Note([string]$line) {
    $text = '[{0,6:n1}] {1}' -f $clock.Elapsed.TotalSeconds, $line
    $report.Add($text)
    if ($line -match '^(PASS|FAIL|RESULT)') { Write-Host $text }
}
function Check([bool]$passed, [string]$what) { if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) } }
. (Join-Path $PSScriptRoot '..\..\deploy\smoke\windows-tunnel.ps1')
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes

$serviceName = 'CoCoVPN-service'; $appName = 'CoCoVPN'; $appExe = Join-Path $InstallRoot 'CoCoVPN.exe'
$appKey = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
$serviceKey = 'HKLM:\Software\CoCoVPN\CoCoVPN'

function Save-Screenshot([string]$name, [switch]$InLog) {
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $bitmap = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        $graphics.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
        $path = Join-Path $OutputDirectory $name
        $bitmap.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
        if ($InLog) {
            $small = New-Object System.Drawing.Bitmap $bitmap, ([int]($bounds.Width * 0.75)), ([int]($bounds.Height * 0.75))
            $stream = New-Object System.IO.MemoryStream
            $small.Save($stream, [System.Drawing.Imaging.ImageFormat]::Jpeg)
            $report.Add("PIC $name $([Convert]::ToBase64String($stream.ToArray()))")
            $small.Dispose(); $stream.Dispose()
        }
        $graphics.Dispose(); $bitmap.Dispose()
        Note "  screenshot $name ($($bounds.Width)x$($bounds.Height))"
        return $true
    } catch {
        Note "  screenshot $name failed: $($_.Exception.Message)"
        return $false
    }
}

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
        # In total just below the app's own route (26), or the lowest there is.
        Set-NetIPInterface -InterfaceIndex $outside -AddressFamily IPv4 -InterfaceMetric 25
        $adapterMetric, $routeMetric = if ($Case -in 'a', 'b') { 24, 0 } else { 1, 0 }
        Set-NetIPInterface -InterfaceIndex $adapter -AddressFamily IPv4 -InterfaceMetric $adapterMetric
        New-NetRoute -DestinationPrefix "$address/32" -InterfaceIndex $adapter -NextHop 0.0.0.0 -RouteMetric $routeMetric -PolicyStore ActiveStore | Out-Null
        $first, $second = switch ($Case) { 'a' { '1.1.1.1', '1.0.0.1' } 'd' { '1.1.1.1', $address } default { $address, '1.0.0.1' } }
        $data = New-DnsTunnelProfile $address $key.Trim() $first $second
        $program = 'dnstt-client'
    if (-not (Get-Reading $address)) { Get-Content "$OutputDirectory\peer.*" | ForEach-Object { Note "  server: $_" }; throw 'the test server is not ready' }
    $watchdog = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-Command',
        "`"Start-Sleep $(if ($Case -in 'a', 'b') { 1200 } else { 330 }); Set-ItemProperty '$serviceKey' strictKillSwitchEnabled false; Get-Process -Name '$serviceName' | Stop-Process -Force`"")
    # Both settings as a new installation has them.
    $conf = if (Test-Path $appKey) { Get-ItemProperty $appKey } else { $null }
    $service = if (Test-Path $serviceKey) { Get-ItemProperty $serviceKey } else { $null }
    Note "settings: app killSwitchEnabled='$($conf.killSwitchEnabled)' strictKillSwitchEnabled='$($conf.strictKillSwitchEnabled)' service strictKillSwitchEnabled='$($service.strictKillSwitchEnabled)' (empty: the default)"
    Check ("$($conf.killSwitchEnabled)" -in '', 'true') 'the first setting is on'
    Check (("$($conf.strictKillSwitchEnabled)" -in '', 'false') -and ("$($service.strictKillSwitchEnabled)" -in '', 'false')) 'the second setting is off'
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

    # --- a long pause of the server (a), or its restart (b)
    if ($Case -in 'a', 'b') {
        function Get-Shown {
            $ofApp = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ProcessIdProperty), $app.Id
            $names = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofApp) | ForEach-Object {
                $_.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) } |
                Where-Object { -not $_.Current.IsOffscreen } | ForEach-Object { $_.Current.Name } | Where-Object { $_ -match '^(Connect|Disconnect|Reconnect)' })
            return $names -join '|'
        }
        function Watch-App([string]$part, [int]$seconds) {
            $end = (Get-Date).AddSeconds($seconds)
            do {
                $page = [int]((Get-Page) -eq $token)
                Note "SERIES case $Case $part page=$page shown='$(Get-Shown)' client=$(@(Get-Process -Name $program -ErrorAction SilentlyContinue).Id -join ',')"
                Start-Sleep -Seconds 15
            } while ((Get-Date) -lt $end)
        }
        function Wait-Page([int]$seconds) {
            $end = (Get-Date).AddSeconds($seconds)
            do { if ((Get-Page) -eq $token) { return $true }; Start-Sleep -Seconds 3 } while ((Get-Date) -lt $end)
            return $false
        }
        if ($Case -eq 'a') {
            & wsl.exe -d tunnelpeer -u root touch /tmp/hold
            Watch-App 'pause' 270
            Check (Test-AppText $app 'Reconnecting') 'during the pause the page says that it reconnects'
            Check (Test-AppText $app 'Your internet is blocked until the VPN is back') 'and why there is no internet'
            $null = Save-Screenshot 'reconnecting.png' -InLog
            & wsl.exe -d tunnelpeer -u root rm /tmp/hold
        } else {
            & wsl.exe -d tunnelpeer -u root killall dnstt-server
            Watch-App 'restart' 250
        }
        Check (Wait-Page 90) 'the page comes through the tunnel again, without a hand on the app'
        Check (Wait-Text $app 'Connected' 10) 'and the app says so'
        Check (-not (Test-AppText $app 'Your internet is blocked until')) 'the notice is gone'
        if ($Case -eq 'b') {
            & wsl.exe -d tunnelpeer -u root touch /tmp/hold
            Check (Wait-Text $app 'Reconnecting' 280) 'the app notices the silence'
            Check (Wait-Text $app 'Your internet is blocked until the VPN is back' 20) 'the notice comes'
            Check (Invoke-AppButton $app 'Reconnecting...') 'one press on the main button'
            $press = [System.Diagnostics.Stopwatch]::StartNew()
            # The tunnel's own program answers for every address, so the internet counts only after the tunnel is gone.
            Check (Wait-Process $program $false 15) "$program has ended"
            Check (Wait-Process 'tun2socks' $false 15) 'tun2socks has ended'
            Check (Wait-Internet $internetIp 15) 'the internet is back'
            Check ($press.Elapsed.TotalSeconds -le 15) "within 15 seconds: $([math]::Round($press.Elapsed.TotalSeconds, 1))"
            & wsl.exe -d tunnelpeer -u root rm /tmp/hold
            Start-Sleep -Seconds 1   # the app ignores a second press within half a second (client/ui/utils/pressGuard.h)
            Check (Invoke-AppButton $app 'Connect') 'connect again'
            Start-Sleep -Milliseconds 400; Note "after the press: '$(Get-Shown)'"
            Check (Wait-Text $app 'Connected' 60) 'connected again'
        }
    }

    # --- the user ends it
    Check (Invoke-AppButton $app 'Connected') 'disconnect'
    Check (Wait-Process $program $false 20) "after disconnecting: $program has ended"
    Start-Sleep -Seconds 2
    Check (-not $watchdog.HasExited) 'all of this without the watchdog'

    $app.Kill(); $app.WaitForExit(); $app = $null
    Check (Wait-Internet $internetIp 15) 'the internet is back'
} catch {
    Check $false "round: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
    if ($app -and -not $app.HasExited) { $app.Kill() }
    Set-Strict $false
    if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
    if ($wsl) { & wsl.exe --terminate tunnelpeer | Out-Null }
}
Set-Content "$env:TEMP\all.log" $report -Encoding utf8
& 'C:\Program Files\Git\usr\bin\openssl.exe' cms -encrypt -binary -aes256 -outform PEM -in "$env:TEMP\all.log" -out "$env:TEMP\all.pem" "$PSScriptRoot\report.pem"
Get-Content "$env:TEMP\all.pem" | ForEach-Object { Write-Host $_ }
if ($failures.Count) { Note "RESULT: $($failures.Count) not as expected"; exit 1 }
Note 'RESULT: PASSED'
