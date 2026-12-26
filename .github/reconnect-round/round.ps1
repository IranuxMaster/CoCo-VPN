# A reconnect in the installed app, while another program keeps asking for a page.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory, [string]$InstallRoot = 'C:\CoCo VPN smoke',
    [Parameter(Mandatory)] [ValidateSet('xray', 'dnstt')] [string]$Method, [Parameter(Mandatory)] [ValidateSet('on', 'off', 'strict')] [string]$KillSwitch,
    [Parameter(Mandatory)] [ValidateSet('reconnect', 'ends', 'again', 'question', 'reopened', 'closed', 'starts')] [string]$Part, [switch]$AllowServer)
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
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class Mouse {
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int how);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool PostMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowExW(IntPtr p, IntPtr after, string c, string t);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, System.Text.StringBuilder s, int n);
    public static void Click(int x, int y) {
        SetCursorPos(x, y); System.Threading.Thread.Sleep(100);
        mouse_event(2, 0, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(60); mouse_event(4, 0, 0, 0, UIntPtr.Zero);
    }
    public static void Front(IntPtr h) { SetForegroundWindow(h); }
    public static void Minimise(IntPtr h) { ShowWindow(h, 6); }
    public static void Restore(IntPtr h) { ShowWindow(h, 9); }
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    public static void Close(IntPtr h) { PostMessageW(h, 0x10, IntPtr.Zero, IntPtr.Zero); }
    // What Windows sends the app after a right click on its icon.
    public static string OpenTrayMenu(int app) {
        string seen = "";
        for (int i = 0; i < 2; i++) {
            IntPtr h = IntPtr.Zero;
            while ((h = FindWindowExW(i == 0 ? IntPtr.Zero : new IntPtr(-3), h, null, null)) != IntPtr.Zero) {
                uint pid; GetWindowThreadProcessId(h, out pid);
                if (pid != app) continue;
                var name = new System.Text.StringBuilder(200); GetClassNameW(h, name, 200);
                seen += name + ";";
                if (name.ToString().Contains("TrayIconMessageWindow")) {
                    PostMessageW(h, 0x8000 + 101, new IntPtr((500 << 16) | 500), new IntPtr(0x7B));
                    return "sent to " + name;
                }
            }
        }
        return "no window among " + seen;
    }
}
'@
$AE = [System.Windows.Automation.AutomationElement]
$invokePattern = [System.Windows.Automation.InvokePattern]::Pattern

$serviceName = 'CoCoVPN-service'; $appName = 'CoCoVPN'; $appExe = Join-Path $InstallRoot 'CoCoVPN.exe'
$appKey = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'; $serviceKey = 'HKLM:\Software\CoCoVPN\CoCoVPN'
$states = 'Connect', 'Connecting...', 'Connected', 'Disconnecting...', 'Reconnecting...', 'Preparing...'
$unblock = 'Disconnect and unblock the internet'   # the button of the app's notice
$question = 'Keep blocked'   # the question's main button; its text has no name that this script could read
$ovpnAddress = '10.66.0.1'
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
$serviceLog = Join-Path $env:ProgramData "CoCoVPN\log\$serviceName.log"
# Waits for the next line about the block. Reads only what is new, because the block can be over within a second.
function Wait-Block([long]$from, [int]$seconds) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $file = [System.IO.File]::Open($serviceLog, 'Open', 'Read', 'ReadWrite, Delete'); $null = $file.Seek($from, 'Begin')
    $reader = New-Object System.IO.StreamReader $file; $text = ''
    try {
        while ($watch.Elapsed.TotalSeconds -lt $seconds) {
            $text += $reader.ReadToEnd()
            if ($text.Contains('All traffic is blocked')) { return $true }
            Start-Sleep -Milliseconds 5
        }
    } finally { $reader.Dispose() }
    return $false
}
function Get-BlockCount {
    return @(Select-String -LiteralPath $serviceLog -SimpleMatch 'All traffic is blocked' -ErrorAction SilentlyContinue).Count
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

function New-OpenVpnIdentity([string]$name) {
    $key = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new("CN=$name", $key, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    $certificate = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(1))
    $hash = $certificate.GetCertHashString([System.Security.Cryptography.HashAlgorithmName]::SHA256)
    return [pscustomobject]@{
        Text = "<cert>`n$($certificate.ExportCertificatePem())`n</cert>`n<key>`n$($key.ExportPkcs8PrivateKeyPem())`n</key>"
        Fingerprint = ($hash -split '(..)' | Where-Object { $_ }) -join ':'
    }
}

function Start-OpenVpnServer([string]$directory, [string]$config) {
    $path = Join-Path $directory 'server.conf'
    Set-Content -LiteralPath $path -Value $config -Encoding ascii
    return Start-Process -FilePath (Join-Path $directory 'openvpn-server.exe') -ArgumentList '--config', "`"$path`"" -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $directory 'server.log')
}

function Reset-OpenVpnAddress([string]$address) {
    Get-NetRoute -DestinationPrefix "$address/32" -ErrorAction SilentlyContinue | ForEach-Object {
        Note "  route to the server: next hop $($_.NextHop), interface $($_.InterfaceIndex), metric $($_.RouteMetric)"
        $_ | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
    }
    Remove-NetIPAddress -IPAddress $address -Confirm:$false -ErrorAction SilentlyContinue
    $null = New-NetIPAddress -IPAddress $address -PrefixLength 32 -InterfaceAlias 'Loopback Pseudo-Interface 1' -PolicyStore ActiveStore
    for ($i = 0; $i -lt 20 -and (Get-NetIPAddress -IPAddress $address).AddressState -ne 'Preferred'; $i++) { Start-Sleep -Milliseconds 500 }
}

# What the screen shows, for the encrypted report only.
Add-Type -AssemblyName System.Drawing, System.Windows.Forms
function Save-Picture([string]$name) {
    $all = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $full = New-Object System.Drawing.Bitmap $all.Width, $all.Height
    [System.Drawing.Graphics]::FromImage($full).CopyFromScreen($all.Location, [System.Drawing.Point]::Empty, $all.Size)
    $stream = New-Object System.IO.MemoryStream
    $full.Save($stream, [System.Drawing.Imaging.ImageFormat]::Jpeg)
    [System.IO.File]::WriteAllBytes((Join-Path $OutputDirectory "$name.jpg"), $stream.ToArray())
    Add-Content -LiteralPath (Join-Path $OutputDirectory 'zpictures.txt') -Value "PIC $name $([Convert]::ToBase64String($stream.ToArray()))"
}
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
        # The folder with a short name in its path, as in the other rounds.
        $xrayDir = Join-Path $env:TEMP 'xray-server'; Copy-Item -Recurse -Force (Join-Path $env:RUNNER_TEMP 'xray-server') $xrayDir; Mark "folder $xrayDir"
        @{ log = @{ loglevel = 'none'; access = 'none'; error = 'none' }
           inbounds = @(@{ listen = '0.0.0.0'; port = 18443; protocol = 'vless'; settings = @{ clients = @(@{ id = $id }); decryption = 'none' } })
           outbounds = @(@{ protocol = 'freedom'; settings = @{ redirect = '127.0.0.1:18080' } }) } | ConvertTo-Json -Depth 8 | Set-Content "$xrayDir\server.json"
        New-NetFirewallRule -DisplayName 'CoCo VPN test server' -Direction Inbound -Protocol TCP -LocalPort 18443 -Action Allow | Out-Null
        $servers += Start-Process "$env:RUNNER_TEMP\xray-target.exe" -ArgumentList '-port', '18080', '-token', $token -PassThru -WindowStyle Hidden
        $servers += Start-XrayServer
        Start-Sleep -Seconds 2
        if ($AllowServer) {
            $servers += Start-Process "$env:RUNNER_TEMP\allow.exe" -ArgumentList '-program', "`"$xrayDir\xray.exe`"" -PassThru -WindowStyle Hidden -RedirectStandardOutput "$env:TEMP\allow.out" -RedirectStandardError "$env:TEMP\allow.err"
            Start-Sleep -Seconds 2
            Check ("$(Get-Content "$env:TEMP\allow.out")" -eq 'allowed') 'the helper says that the test server may be reached at any time'
            Mark "helper: $(Get-Content "$env:TEMP\allow.err")"
            Mark "server: $((Get-Process -Name 'xray').Path)"
        }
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

    if ($Part -eq 'question') {
        $directory = Join-Path $env:TEMP 'openvpn-server'
        $program = @(Get-ChildItem -LiteralPath $InstallRoot -Recurse -Filter 'openvpn.exe')[0]
        Copy-Item -LiteralPath $program.DirectoryName -Destination $directory -Recurse -Force
        Move-Item -LiteralPath (Join-Path $directory 'openvpn.exe') -Destination (Join-Path $directory 'openvpn-server.exe') -Force
        $serverIdentity = New-OpenVpnIdentity 'server'; $clientIdentity = New-OpenVpnIdentity 'client'
        New-NetFirewallRule -DisplayName 'CoCo VPN test OpenVPN server' -Direction Inbound -Protocol UDP -LocalPort 31886 -Action Allow | Out-Null
        Reset-OpenVpnAddress $ovpnAddress
        $servers += Start-OpenVpnServer $directory (@('dev null', 'proto udp', 'lport 31886', 'mode server', 'tls-server', 'dh none', 'topology net30', 'push "topology net30"',
            'ifconfig 10.77.0.1 10.77.0.2', 'ifconfig-pool 10.77.0.4 10.77.0.251', 'keepalive 2 8', "peer-fingerprint $($clientIdentity.Fingerprint)", $serverIdentity.Text, '') -join "`n")
        $ovpn = @('client', 'dev tun', 'proto udp', "remote $ovpnAddress 31886", 'nobind', 'persist-key', 'persist-tun', 'redirect-private local',
            "peer-fingerprint $($serverIdentity.Fingerprint)", $clientIdentity.Text, '') -join "`n"
        $app = Start-App @('--import', $ovpn); $null = Find-Button $app $states 60; Start-Sleep -Seconds 3
        $app.Kill(); $app.WaitForExit()
    }
    $index = if ($Part -eq 'question') { '1' } else { '0' }

    $asker = Start-Asker 'before'; Mark 'before'; Start-Sleep -Seconds 4; $asker.Process.Kill()
    $app = Start-App @('--import', $data, '--connect', $index)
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
        $length = (Get-Item -LiteralPath $serviceLog).Length
        Check ((Invoke-PowerWindow -Resume) -eq 'windows: 1, sent: True True') 'app ended while reconnecting: the notice was sent'
        $isBlocked = Wait-Block $length 20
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
        $connected = Watch-Button $button 'Connected' 45
        Note "  the first try after that connects: $($connected -gt 0)"
        if (-not $connected) { Press $button; $connected = Watch-Button $button 'Connected' 45 }
        Check ($connected -gt 0) 'after that the app connects again'
    }

    if ($Part -eq 'starts') {
        for ($i = 1; $i -le 15; $i++) {
            if ($button.Current.Name -ne 'Connect') {
                Press $button
                if (-not (Watch-Button $button 'Connect' 30)) { Check $false "start ${i}: the app was disconnected before it"; break }
            }
            Start-Sleep -Seconds 1
            $pressed = Get-Now; Press $button
            $connected = Watch-Button $button 'Connected' 45
            Check ($connected -gt 0) "start ${i}: the app is connected (after $(if ($connected) { [Math]::Round(($connected - $pressed) / 1000, 1) } else { 'more than 45' }) s)"
            if (-not $connected) {
                Mark "start ${i}: programs $(@(Get-Process -Name 'tun2socks' -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Id) $($_.StartTime.ToUniversalTime().ToString('HH:mm:ss.fff')) cpu $($_.CPU)" }) -join ', ')"
                Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object Name -match 'tun' | ForEach-Object { Mark "adapter $($_.Name) $($_.Status) $($_.ifIndex)" }
            }
        }
    }

    if ($Part -eq 'ends') {
        $isStrict = $KillSwitch -eq 'strict'
        & auditpol.exe /set /subcategory:"{0CCE9226-69AE-11D9-BED3-505054503030}" /failure:enable | Out-Null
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
        # Which program was refused, and in which direction (events 5157: blocked connection).
        & auditpol.exe /set /subcategory:"{0CCE9226-69AE-11D9-BED3-505054503030}" /failure:disable | Out-Null
        Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 5157, 5152; StartTime = (Get-Date).AddSeconds(-70) } -ErrorAction SilentlyContinue |
            ForEach-Object { $x = [xml]$_.ToXml(); $d = @{}; $x.Event.EventData.Data | ForEach-Object { $d[$_.Name] = $_.'#text' }
                "$($_.Id) $([System.IO.Path]::GetFileName($d.Application)) $($d.Direction) $($d.SourceAddress):$(if ([int]$d.SourcePort -lt 49152) { $d.SourcePort } else { 'x' }) $($d.DestAddress):$(if ([int]$d.DestPort -lt 49152) { $d.DestPort } else { 'x' }) $($d.Protocol)" } |
            Group-Object | Sort-Object Count -Descending | Select-Object -First 80 | ForEach-Object { Mark "refused $($_.Count) $($_.Name)" }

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

    if ($Part -eq 'closed') {
        # The app was ended, its server went away, and the app is opened again: is there a way out for the user?
        $asker = Start-Asker 'closed'; $servicePid = (Get-CimInstance Win32_Service -Filter "Name='$serviceName'").ProcessId
        Start-Sleep -Seconds 2
        $app.Kill(); $app.WaitForExit(); Mark 'app ended'
        Stop-Server
        Start-Sleep -Seconds 5
        $app = Start-App @(); $button = Find-Button $app $states 60
        Start-Sleep -Seconds 5; $app.Refresh()
        Save-Picture 'opened-again'
        Check ($null -ne $button -and $app.Responding) "opened again: the app's window answers, the button says '$($button.Current.Name)'"
        $from = Get-Now; Press $button
        $null = Watch-Button $button 'Connect' 5 -Not
        $deadline = (Get-Date).AddSeconds(120)
        while ($button.Current.Name -notin 'Connect', 'Connected' -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
        $failed = Get-Now; Start-Sleep -Seconds 4; $app.Refresh()
        Save-Picture 'after-the-failed-start'
        Check ($button.Current.Name -eq 'Connect') "no server: the start ends after $([int](($failed - $from) / 1000)) s, the button says '$($button.Current.Name)'"
        Check ($app.Responding) "no server: the app's window answers"
        if (Wait-AppText $app 'ErrorCode' 1) { $close = Find-Button $app @('Close') 5; if ($close) { Press $close; Start-Sleep -Seconds 1; Save-Picture 'message-closed' } }
        $leave = Find-Button $app @($unblock) 10
        Check ($null -ne $leave) 'no server: the notice with its button is there'
        $during = Get-Answers $asker $from (Get-Now)
        Check ($during.Asked -gt 0 -and $during.Other.Count -eq 0) "no server: nothing from outside reached the other program from the press on ($($during.Asked) questions)"
        $service = Get-CimInstance Win32_Service -Filter "Name='$serviceName'"
        Check ($service.State -eq 'Running' -and $service.ProcessId -eq $servicePid) 'no server: the service runs, as the same process'
        $length = (Get-Item -LiteralPath $serviceLog).Length; $pressed = Get-Now
        if ($leave) { Press $leave }
        Check (Wait-Internet $internetIp 15) 'the button opens the internet'
        Start-Sleep -Seconds 3; $app.Refresh(); $service = Get-CimInstance Win32_Service -Filter "Name='$serviceName'"
        Save-Picture 'after-the-button'
        Check ((Get-Item -LiteralPath $serviceLog).Length -gt $length -and $service.State -eq 'Running' -and $service.ProcessId -eq $servicePid) 'the service answered: it did what the button asked'
        Check ((Get-Answers $asker $pressed (Get-Now)).Other.Count -gt 0) 'the other program gets its page'
        Check ($app.Responding -and $button.Current.Name -eq 'Connect' -and (Wait-AppText $app $unblock 3 -Not)) "the notice is gone and the app's window answers"
        $left = @(Get-Process -Name 'tun2socks', 'dnstt-client' -ErrorAction SilentlyContinue | ForEach-Object Name) + @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^tun2' } | ForEach-Object Name)
        Check ($left.Count -eq 0) "nothing of the connection is left$(if ($left) { ": $($left -join ', ')" })"
        $asker.Process.Kill()
    }

    if ($Part -eq 'reopened') {
        function Get-Left { @(Get-Process -Name 'tun2socks', 'dnstt-client', 'openvpn' -ErrorAction SilentlyContinue | ForEach-Object Name) + @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^tun2' } | ForEach-Object Name) + @(Get-NetRoute -ErrorAction SilentlyContinue | Where-Object { $_.DestinationPrefix -in '2000::/4', '1.0.0.0/8', '128.0.0.0/1' } | ForEach-Object DestinationPrefix) }
        $asker = Start-Asker 'reopened'
        Start-Sleep -Seconds 2
        $app.Kill(); $app.WaitForExit(); Mark "app ended, left: $((Get-Left) -join ', ')"
        Start-Sleep -Seconds 5
        $app = Start-App @(); $button = Find-Button $app $states 60
        Start-Sleep -Seconds 3
        foreach ($try in 1..3) {
            $pressed = Get-Now; Press $button
            $null = Watch-Button $button 'Connect' 5 -Not
            $deadline = (Get-Date).AddSeconds(75)
            while ($button.Current.Name -notin 'Connect', 'Connected' -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
            $state = $button.Current.Name
            $ended = Get-Now; Start-Sleep -Seconds 5
            if ($try -eq 1) { Check ($state -eq 'Connected') 'app opened again: the first press connects' }
            if ($try -eq 1) {
                # What the firewall refused since the press, for the encrypted report.
                & netsh.exe wfp show netevents file="$env:TEMP\events.xml" timewindow=$([int](((Get-Now) - $pressed) / 1000) + 5) | Out-Null
                $events = [xml](Get-Content "$env:TEMP\events.xml" -Raw)
                @($events.SelectNodes('//item[header/appId/asString]')) | ForEach-Object {
                    $name = (($_.header.appId.asString) -replace '\.(?=.)', '') -replace '\s', ''
                    "$($_.type) $name $($_.header.localAddrV4):$(if ([int]$_.header.localPort -lt 49152) { $_.header.localPort } else { 'x' }) $($_.header.remoteAddrV4):$(if ([int]$_.header.remotePort -lt 49152) { $_.header.remotePort } else { 'x' }) $($_.classifyDrop.msFwpDirection) filter $($_.classifyDrop.filterId) layer $($_.classifyDrop.layerId)"
                } | Group-Object | Sort-Object Count -Descending | Select-Object -First 80 | ForEach-Object { Mark "refused $($_.Count) $($_.Name)" }
            }
            Note "  press ${try}: the button says '$state'; left: $((Get-Left) -join ', ')"
            if ($state -eq 'Connected') {
                $taking = Get-Answers $asker $pressed $ended
                Check ($taking.Asked -gt 0 -and $taking.Other.Count -eq 0) "app opened again: nothing from outside reached the other program while it connected ($($taking.Asked) questions)"
                break
            }
            # The block is held now. The app ends, and later opens again: when is the internet back, and what does the service say?
            Start-Sleep -Seconds 5; $held = Get-Answers $asker $pressed (Get-Now)
            Check ($held.Asked -gt 0 -and $held.Other.Count -eq 0) "failed start: nothing from outside reached the other program ($($held.Asked) questions)"
            $app.Kill(); $app.WaitForExit(); $killed = Get-Now; Mark 'app ended while the internet was blocked'
            Start-Sleep -Seconds 3
            $app = Start-App @(); Mark 'app opened'; $button = Find-Button $app $states 60; Start-Sleep -Seconds 20
            $after = @((Get-Answers $asker $killed (Get-Now)).Other)
            Mark "answers from outside after the end of the app: $($after.Count), first $(if ($after) { $after[0].Time }), last $(if ($after) { $after[-1].Time })"
            break
        }
        Check ($state -eq 'Connected') 'app opened again: it connects'
        $app.Refresh(); Save-Picture 'opened-again'; Check ($app.Responding) "app opened again: the app's window answers"
        if ($state -eq 'Connected') { Check ((Get-Answers $asker $ended (Get-Now)).Tunnel -gt 0) 'app opened again: the other program gets its page through the tunnel' }
        if ($state -eq 'Connected') { Press $button; Check ((Watch-Button $button 'Connect' 30) -gt 0) 'app opened again: it disconnects' }
        for ($i = 0; $i -lt 20 -and @(Get-Left).Count; $i++) { Start-Sleep -Milliseconds 500 }
        Check (@(Get-Left).Count -eq 0) "app opened again: nothing is left after that$(if (@(Get-Left).Count) { ": $((Get-Left) -join ', ')" })"
        $asker.Process.Kill()
    }

    if ($Part -eq 'question') {
        $asker = Start-Asker 'question'; $from = Get-Now
        Start-Sleep -Seconds 2
        $null = Stop-Tunnel
        Start-Sleep -Seconds 3
        if (Wait-AppText $app 'ErrorCode' 2) { $close = Find-Button $app @('Close') 5; $close.GetCurrentPattern($invokePattern).Invoke(); Start-Sleep -Seconds 1 }
        Check (Wait-AppText $app $unblock 3) 'the app shows its notice'

        # The list of servers opens with a real click on the name of the current one, just above the line "<method> | <address>".
        $area = (Find-Button $app @("XRay | $localIp") 5).Current.BoundingRectangle
        [Mouse]::Click([int]($area.X + $area.Width / 2), [int]($area.Y - $area.Height / 2)); Start-Sleep -Seconds 2
        (Find-Button $app @('Server 1') 5).GetCurrentPattern($invokePattern).Invoke(); Start-Sleep -Seconds 1
        [System.Windows.Forms.SendKeys]::SendWait('{ESC}'); Start-Sleep -Seconds 1
        Check (Wait-AppText $app "OpenVPN | $ovpnAddress" 5) 'the OpenVPN server is chosen'

        function Test-Question([string]$case) {
            Check (Wait-AppText $app $question 8) "${case}: the app asks"
            Start-Sleep -Seconds 3
            Check (Wait-AppText $app $question 1) "${case}: the question stays"
        }
        function Test-StillBlocked([string]$case) {
            Start-Sleep -Seconds 2
            Check ((Wait-AppText $app $question 3 -Not) -and (Wait-AppText $app $unblock 3) -and $button.Current.Name -eq 'Connect') "${case}: the question is gone, the notice is still there"
            Check ((Get-Process -Name 'openvpn' -ErrorAction SilentlyContinue).Count -eq 0) "${case}: OpenVPN was not started"
            Check ((Get-Answers $asker $from (Get-Now)).Other.Count -eq 0) "${case}: nobody answers the other program"
        }
        Press $button; Test-Question 'button'
        (Find-Button $app @('Keep blocked') 5).GetCurrentPattern($invokePattern).Invoke(); Test-StillBlocked 'Keep blocked'
        Press $button; Test-Question 'button again'
        [System.Windows.Forms.SendKeys]::SendWait('{ESC}'); Test-StillBlocked 'Escape'

        $window = (Get-Process -Id $app.Id).MainWindowHandle
        foreach ($case in 'window not active', 'window hidden', 'window minimised') {
            switch ($case) {
                'window not active' { $other = Start-Process notepad.exe -PassThru; Start-Sleep -Seconds 3; [Mouse]::Front($other.MainWindowHandle) }
                'window minimised' { [Mouse]::Minimise($window) }
                'window hidden' { [Mouse]::Close($window) }
            }
            Start-Sleep -Seconds 2
            Mark "tray: $([Mouse]::OpenTrayMenu($app.Id))"
            $item = $null
            $byName = New-Object System.Windows.Automation.PropertyCondition ($AE::NameProperty), 'Connect'
            $isItem = New-Object System.Windows.Automation.PropertyCondition ($AE::ControlTypeProperty), ([System.Windows.Automation.ControlType]::MenuItem)
            for ($i = 0; $i -lt 10 -and -not $item; $i++) {
                Start-Sleep -Milliseconds 300
                $item = $AE::RootElement.FindFirst([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.AndCondition $byName, $isItem))
            }
            Check ($null -ne $item) "${case}: the tray menu has Connect"
            if ($item) {
                $area = $item.Current.BoundingRectangle
                [Mouse]::Click([int]($area.X + $area.Width / 2), [int]($area.Y + $area.Height / 2))
                if ($case -eq 'window minimised') {
                    Start-Sleep -Seconds 3; $isSmall = [Mouse]::IsIconic($window)
                    Mark "minimised after the tray menu: $isSmall, in front: $([System.Windows.Automation.AutomationElement]::FocusedElement.Current.Name)"
                    Check (-not $isSmall) 'window minimised, tray menu: the window comes up'
                    if ($isSmall) { [Mouse]::Restore($window); Start-Sleep -Seconds 1 }
                }
                Test-Question "${case}, tray menu"
                try { (Find-Button $app @('Keep blocked') 5).GetCurrentPattern($invokePattern).Invoke() } catch { Note "  $($_.Exception.Message)" }
                Test-StillBlocked "${case}, tray menu"
            } else { [System.Windows.Forms.SendKeys]::SendWait('{ESC}') }
            if ($other -and -not $other.HasExited) { $other.Kill() }
        }

        $button = Find-Button $app $states 10
        Press $button; Test-Question 'button at last'
        (Find-Button $app @('Connect anyway') 5).GetCurrentPattern($invokePattern).Invoke()
        Check ((Watch-Button $button 'Connected' 60) -gt 0) 'Connect anyway: the app is connected through OpenVPN'
        Check (@(Get-NetIPAddress -IPAddress '10.77.0.*' -ErrorAction SilentlyContinue).Count -eq 1) 'Connect anyway: the tunnel has its address'
        Check (Wait-AppText $app $unblock 5 -Not) 'Connect anyway: the notice is gone'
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
    # The service must never end by itself (7031 and 7034: unexpected end), and neither it nor the app may crash.
    $ends = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; Id = 7031, 7034; StartTime = (Get-Date).AddMinutes(-20) } -ErrorAction SilentlyContinue | Where-Object { $_.Message -match 'CoCo' }) +
        @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; StartTime = (Get-Date).AddMinutes(-20) } -ErrorAction SilentlyContinue | Where-Object { $_.Message -match 'CoCoVPN|tun2socks|dnstt' })
    Check ($ends.Count -eq 0) "no unexpected end of the service and no crash ($($ends.Count))"
    $ends | ForEach-Object { Mark "event $($_.TimeCreated.ToUniversalTime().ToString('HH:mm:ss')) $($_.Id): $(($_.Message -split "`n")[0..3] -join ' ')" }
    # Every single time and answer, for the people who run this. Encrypted: the log is public and holds only the checks.
    Get-ChildItem $env:ProgramData -Recurse -Filter "$serviceName*.log" -ErrorAction SilentlyContinue | ForEach-Object {
        Get-Content -LiteralPath $_.FullName | Where-Object { $_ -notmatch 'Filter added' } | Set-Content "$OutputDirectory\service.txt" }
    Get-Content -LiteralPath (Join-Path $env:APPDATA 'CoCoVPN\CoCoVPN\log\CoCoVPN.log') -ErrorAction SilentlyContinue | Select-String 'Xray|tun2|Reconnect|Failed|closed|answer|Connection' | Set-Content "$OutputDirectory\app.txt"
    $all = Get-ChildItem $OutputDirectory -Filter *.txt | ForEach-Object { "## $($_.Name)"; Get-Content -LiteralPath $_.FullName }
    Set-Content -LiteralPath "$env:TEMP\all.log" -Value $all
    Compress-Archive -LiteralPath "$env:TEMP\all.log" -DestinationPath "$env:TEMP\all.zip" -Force
    & 'C:\Program Files\Git\usr\bin\openssl.exe' cms -encrypt -binary -aes256 -outform PEM -in "$env:TEMP\all.zip" -out "$env:TEMP\all.pem" "$PSScriptRoot\report.pem"
    Get-Content "$env:TEMP\all.pem" | ForEach-Object { Write-Host $_ }
}
if ($failures.Count) { Note "RESULT: $($failures.Count) not as expected"; exit 1 }
Note 'RESULT: PASSED'
