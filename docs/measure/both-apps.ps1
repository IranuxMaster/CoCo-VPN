# Temporary, never merged: does the installed CoCo recognise a connection of the official AmneziaVPN app? Both apps connect
# only to servers on this machine (tunnel-peer for AmneziaWG, an XRay server). both-apps-guard.ps1 starts it.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory, [string]$InstallRoot = 'C:\CoCo VPN smoke')
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$report = Join-Path $OutputDirectory 'report.txt'
$failures = New-Object System.Collections.Generic.List[string]
$clock = [System.Diagnostics.Stopwatch]::StartNew()
$smoke = Join-Path $env:GITHUB_WORKSPACE 'deploy\smoke'

# The log is public: no address, id or key.
function Hide([string]$text) {
    $text = $text -replace '\b\d{1,3}(\.\d{1,3}){3}\b', '<ip>' -replace '(?i)\b[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\b', '<id>'
    return $text -replace '[A-Za-z0-9+/_-]{40,}={0,2}', '<long>'
}
function Note([string]$line) { $line = '[{0,6:n1}] {1}' -f $clock.Elapsed.TotalSeconds, (Hide $line); Write-Host $line; Add-Content -LiteralPath $report -Value $line }
function Check([bool]$passed, [string]$what) { if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) } }
. (Join-Path $smoke 'windows-tunnel.ps1')
# Takes over Save-Screenshot from the smoke test without running it.
$tree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $smoke 'windows-smoke.ps1'), [ref]$null, [ref]$null)
Invoke-Expression ($tree.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Save-Screenshot' }, $true).Extent.Text)

$serviceName = 'CoCoVPN-service'
$pageUrl = 'http://198.51.100.1/'   # a documentation address: only the test's XRay server answers for it
$token = [guid]::NewGuid().ToString('n')
$settings = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'

function Get-XrayPage([int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    do {
        try { if ([string](Invoke-WebRequest -Uri $pageUrl -TimeoutSec 4 -NoProxy).Content -eq $token) { return $true } } catch { }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    return $false
}
function Start-Program([string]$file, [string[]]$arguments) {
    $start = New-Object System.Diagnostics.ProcessStartInfo $file
    $start.WorkingDirectory = Split-Path $file
    $arguments | ForEach-Object { $start.ArgumentList.Add($_) }
    return [System.Diagnostics.Process]::Start($start)
}
function Stop-Program([string]$name) { Get-Process -Name $name -ErrorAction SilentlyContinue | Stop-Process -Force; Start-Sleep -Seconds 2 }
# What CoCo looks at (client/platforms/windows/daemon/amneziavpnwatch.cpp), and what is really there.
function Show-Tunnels([string]$when) {
    Note "  ${when}:"
    Get-CimInstance Win32_Service -Filter "Name LIKE '%Amnezia%' OR Name LIKE '%CoCo%'" | ForEach-Object { Note "    service $($_.Name) $($_.State)" }
    Get-CimInstance Win32_Process | Where-Object { $_.Name -match '^(openvpn|tun2socks|xray|AmneziaVPN|CoCoVPN).*\.exe$' } | ForEach-Object { Note "    process $($_.ExecutablePath)" }
}
function New-Profile($config, [string]$localIp) {
    $lines = @('[Interface]', "PrivateKey = $($config.clientPrivateKey)", "Address = $($config.clientIp)/32", 'DNS = 1.1.1.1, 1.0.0.1', 'MTU = 1280')
    $lines += $config.awg.PSObject.Properties | ForEach-Object { "$($_.Name) = $($_.Value)" }
    $lines += @('[Peer]', "PublicKey = $($config.peerPublicKey)", "PresharedKey = $($config.presharedKey)", "AllowedIPs = $($config.peerIp)/32", "Endpoint = ${localIp}:$($config.port)", 'PersistentKeepalive = 25')
    return $lines -join "`n"
}
function Stop-CoCo {
    Stop-Program 'CoCoVPN'
    try { $service = Connect-Service; Send-Service $service @{ type = 'deactivate' }; $null = Wait-TunnelGone; $service.Pipe.Dispose() } catch { Note "  cleaning up: $($_.Exception.Message)" }
}
# CoCo is asked to connect while the other app is connected.
function Test-Refusal([string]$round, [scriptblock]$isOtherUp) {
    $app = Start-Program $cocoExe @('--connect', '0')
    # The other tunnel answers on the same address, so one quick answer proves nothing: look for the whole 30 seconds.
    $connected = $false; $services = 0; $tries = 0; $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        try { if ([string](Invoke-WebRequest "http://$($own.Config.peerIp)/" -TimeoutSec 3 -NoProxy).Content -eq $own.Config.token) { $connected = $true } } catch { }
        $services = [Math]::Max($services, (Get-TunnelServiceCount)); $tries++
        Start-Sleep -Seconds 1
    }
    Check (-not $connected -and -not $app.HasExited) "${round}: CoCo runs and does not connect in 30 seconds ($tries looks)"
    $null = Save-Screenshot "refused-$($round -replace '\W', '').png" -InLog
    Check (Test-AppText $app 'AmneziaVPN is connected') "${round}: CoCo says that AmneziaVPN is connected"
    Check ($services -eq 0) "${round}: CoCo started no tunnel at any look"
    Check (& $isOtherUp) "${round}: AmneziaVPN's connection still works"
    Stop-CoCo
}
function Stop-Other([string]$round, $other) {
    $pressed = Invoke-AppButton $other 'Connected'
    Start-Sleep -Seconds 8
    Note "  ${round}: AmneziaVPN's own button pressed: $pressed"
    Stop-Program 'AmneziaVPN'
    Show-Tunnels "${round}, after AmneziaVPN disconnected"
}

$other = $null; $first = $null; $own = $null; $xray = $null; $target = $null
try {
    # The official public release, checked by hash and by signature.
    $setup = Join-Path $env:RUNNER_TEMP 'official-setup.exe'
    Invoke-WebRequest 'https://github.com/amnezia-vpn/amnezia-client/releases/download/5.1.1.10/AmneziaVPN_5.1.1.10_windows_x64.exe' -OutFile $setup
    Check ((Get-FileHash $setup -Algorithm SHA256).Hash -eq '58ecdebd470cf74b5db081d18f0ab310d618b17f6defb55ce07804493c129d19') 'the official installer has the expected hash'
    $signature = Get-AuthenticodeSignature $setup
    Note "  signature: $($signature.Status), $($signature.SignerCertificate.Subject)"
    if ($signature.Status -ne 'Valid' -or $failures.Count) { throw 'the official installer is not used' }
    $process = Start-Process $setup -PassThru -ArgumentList 'install', '--accept-licenses', '--confirm-command', '--accept-messages', '--auto-answer', 'installationErrorWithCancel=Ignore' `
        -RedirectStandardOutput "$OutputDirectory\other.log" -RedirectStandardError "$OutputDirectory\other.err"
    $done = $process.WaitForExit(300000)
    Note "  official installer: finished $done, exit code $($process.ExitCode)"
    if (-not $done) { $null = Save-Screenshot 'other-installer.png' -InLog; $process.Kill() }
    $path = (Get-CimInstance Win32_Service -Filter "Name = 'AmneziaVPN-service'").PathName
    Note "  its service: $path"
    if (-not $path) {
        Get-Content "$OutputDirectory\other.log", "$OutputDirectory\other.err" -ErrorAction SilentlyContinue | Select-Object -Last 25 | ForEach-Object { Note "    $_" }
        throw 'AmneziaVPN was not installed'
    }
    $otherDir = Split-Path ($path -replace '"', '' -replace '(?i)(\.exe).*$', '$1')
    $otherExe = Join-Path $otherDir 'AmneziaVPN.exe'
    Check (Test-Path $otherExe) 'the official app is installed'
    Note "  its service right after its own installation: $((Get-Service 'AmneziaVPN-service').Status)"
    if ((Get-Service 'AmneziaVPN-service').Status -ne 'Running') { Start-Service 'AmneziaVPN-service' }
    Start-Sleep -Seconds 10
    $serviceBefore = (Get-CimInstance Win32_Service -Filter "Name = 'AmneziaVPN-service'").ProcessId
    Check ($serviceBefore -gt 0) "AmneziaVPN's service runs before CoCo is installed"
    Stop-Program 'AmneziaVPN'
    # Its window asks its maker's servers for news and updates; this test leaves them alone.
    $null = New-NetFirewallRule -DisplayName 'measure: no contact' -Direction Outbound -Program $otherExe -RemoteAddress Internet -Action Block

    $process = Start-Process $InstallerPath -PassThru -ArgumentList 'install', '--root', "`"$InstallRoot`"", '--accept-licenses', '--default-answer', '--confirm-command' `
        -RedirectStandardOutput "$OutputDirectory\own.log" -RedirectStandardError "$OutputDirectory\own.err"
    Check ($process.WaitForExit(300000)) 'CoCo was installed beside it'
    $cocoExe = Join-Path $InstallRoot 'CoCoVPN.exe'
    if ((Get-Service $serviceName).Status -ne 'Running') { Start-Service $serviceName }
    Stop-Program 'CoCoVPN'
    Check ((Get-CimInstance Win32_Service -Filter "Name = 'AmneziaVPN-service'").ProcessId -eq $serviceBefore) "AmneziaVPN's service still runs, as the same process, after CoCo's installation"
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; StartTime = (Get-Date).AddMinutes(-5) } -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'Amnezia|CoCo' } | Sort-Object TimeCreated | ForEach-Object { Note "    $($_.TimeCreated.ToString('HH:mm:ss')) $($_.Id) $($_.Message -replace '\s+', ' ')" }
    Show-Tunnels 'both installed, none connected'

    $route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    $localIp = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
    $internetIp = Get-InternetIp
    $id = [guid]::NewGuid().ToString()
    $zip = Join-Path $env:RUNNER_TEMP 'xray.zip'; $xrayDir = Join-Path $env:RUNNER_TEMP 'xray-server'
    Invoke-WebRequest 'https://github.com/XTLS/Xray-core/releases/download/v26.3.27/Xray-windows-64.zip' -OutFile $zip
    if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne 'd004c39288ce9ada487c6f398c7c545f7d749e44bdfdd59dbc9f865afba4e1ad') { throw 'the XRay download has another hash' }
    Expand-Archive $zip $xrayDir -Force
    Rename-Item "$xrayDir\xray.exe" 'test-server.exe'
    Push-Location "$PSScriptRoot\xray-target"; & go build -o "$env:RUNNER_TEMP\xray-target.exe" . ; Pop-Location
    $peerExe = "$env:RUNNER_TEMP\tunnel-peer.exe"
    Push-Location "$smoke\tunnel-peer"; & go build -mod=readonly -o $peerExe . ; Pop-Location
    @{ log = @{ loglevel = 'none'; access = 'none'; error = 'none' }
       inbounds = @(@{ listen = '0.0.0.0'; port = 18443; protocol = 'vless'; settings = @{ clients = @(@{ id = $id }); decryption = 'none' } })
       outbounds = @(@{ protocol = 'freedom'; settings = @{ redirect = '127.0.0.1:18080' } }) } | ConvertTo-Json -Depth 8 | Set-Content "$xrayDir\server.json"
    $null = New-NetFirewallRule -DisplayName 'measure: server' -Direction Inbound -Protocol TCP -LocalPort 18443 -Action Allow
    $null = New-NetFirewallRule -DisplayName 'measure: peers' -Direction Inbound -Protocol UDP -LocalPort 51885, 51886 -Action Allow
    $target = Start-Process "$env:RUNNER_TEMP\xray-target.exe" -ArgumentList '-port', '18080', '-token', $token -PassThru -NoNewWindow
    $xray = Start-Process "$xrayDir\test-server.exe" -ArgumentList 'run', '-c', "`"$xrayDir\server.json`"" -PassThru -NoNewWindow -RedirectStandardOutput "$env:TEMP\x.out" -RedirectStandardError "$env:TEMP\x.err"
    $first = Start-Peer $peerExe 51885 $true    # for AmneziaVPN
    $own = Start-Peer $peerExe 51886 $true      # for CoCo

    # CoCo gets its profile, and connects while the other app is only installed.
    $app = Start-Program $cocoExe @('--import', (New-Profile $own.Config $localIp), '--connect', '0')
    Check ((Get-TunnelPage $own.Config.peerIp 60) -eq $own.Config.token) 'control: CoCo connects while AmneziaVPN is installed and not connected'
    Stop-CoCo
    New-ItemProperty $settings -Name appLanguage -Value 'en_US' -PropertyType String -Force | Out-Null

    $round = 'AmneziaWG'
    $other = Start-Program $otherExe @('--import', (New-Profile $first.Config $localIp), '--connect', '0')
    $isUp = (Get-TunnelPage $first.Config.peerIp 60) -eq $first.Config.token
    $null = Save-Screenshot 'other-awg.png' -InLog
    Check $isUp "${round}: the official AmneziaVPN is connected to the test server"
    Show-Tunnels "$round connected"
    if ($isUp) { Test-Refusal $round { (Get-TunnelPage $first.Config.peerIp 20) -eq $first.Config.token } }
    Stop-Other $round $other

    $round = 'XRay'
    $other = Start-Program $otherExe @('--import', "vless://$id@${localIp}:18443?type=tcp&security=none&encryption=none#Measure", '--connect', '1')
    $isUp = Get-XrayPage 60
    $null = Save-Screenshot 'other-xray.png' -InLog
    Check $isUp "${round}: the official AmneziaVPN is connected to the test server"
    Show-Tunnels "$round connected"
    if ($isUp) { Test-Refusal $round { Get-XrayPage 20 } }
    Stop-Other $round $other

    # Extra: the other app connects while CoCo is connected. Only for information, not part of the question.
    foreach ($killSwitch in 'true', 'false') {
        $round = "AmneziaVPN connects later, kill switch $killSwitch"
        New-ItemProperty $settings -Name killSwitchEnabled -Value $killSwitch -PropertyType String -Force | Out-Null
        $app = Start-Program $cocoExe @('--connect', '0')
        Note "  ${round}: CoCo connected first: $((Get-TunnelPage $own.Config.peerIp 60) -eq $own.Config.token)"
        $other = Start-Program $otherExe @('--connect', '0')
        Start-Sleep -Seconds 25
        $null = Save-Screenshot "later-$killSwitch.png" -InLog
        Note "  ${round}: says that both are connected: $(Test-AppText $app 'AmneziaVPN has connected too'); says that it disconnected: $(Test-AppText $app 'so CoCo VPN disconnected')"
        Show-Tunnels $round
        Stop-Other $round $other
        Stop-CoCo
    }
} catch {
    Check $false "stopped: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
    Stop-Program 'AmneziaVPN'; Stop-CoCo
    Stop-Peer $first; Stop-Peer $own
    $xray, $target | Where-Object { $_ -and -not $_.HasExited } | ForEach-Object { $_.Kill() }
}
if ($failures.Count) { Note "RESULT: FAILED ($($failures.Count)): $($failures -join '; ')"; exit 1 }
Note 'RESULT: PASSED'
