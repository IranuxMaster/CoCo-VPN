# DNS in the installed app with the kill switch on, for one connection method: names and pages work through the tunnel at the
# first connection, in reconnects and after the network was off, while another program asks all the time.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory, [string]$InstallRoot = 'C:\CoCo VPN smoke',
    [Parameter(Mandatory)] [ValidateSet('wireguard', 'awg', 'xray', 'xray-name', 'dnstt', 'openvpn')] [string]$Method,
    [ValidateSet('public', 'router')] [string]$Dns = 'public',
    [int]$CardMetric = 0, <# 0: as Windows set it #> [switch]$ProfileAsOwnServer, [ValidateSet('profile', 'server', 'none', 'export')] [string]$DnsFrom = 'profile',
    [string]$AllowedDns = '',   # an entry in the kill switch's list of allowed DNS servers
    [ValidateSet('all', 'open', 'open-slow', 'sites', 'same', 'other')] [string]$Case = 'all',
    # 'short': all of it, the connection for less than a minute. 'long': as the first rounds, where the recordings are read
    # while connected. Then this in parts: 'questions', 'adapter' and 'reading', each with a connection of its own, and
    # 'network', the second connection. 'control': without the app, Windows' firewall holds everything back.
    [ValidateSet('short', 'long', 'questions', 'adapter', 'reading', 'network', 'control', 'linux')] [string]$Part = 'short')
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$failures = New-Object System.Collections.Generic.List[string]
$clock = [System.Diagnostics.Stopwatch]::StartNew()
# The log is public: no address, id or key.
function Hide([string]$text) {
    $text = $text -replace '\b\d{1,3}(\.\d{1,3}){3}\b', '<ip>' -replace '(?i)\b[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\b', '<id>'
    return $text -replace '(?i)\b(?:[0-9a-f]{1,4}:){2,}[0-9a-f:]*', '<ip6>' -replace '[A-Za-z0-9+/_-]{32,}={0,2}', '<long>'
}
function Note([string]$line) { Mark $line;  }
# A measurement: the results are only in the encrypted report.
function Check([bool]$passed, [string]$what) { Mark "$(if ($passed) { 'PASS' } else { 'FAIL' }) $what" }
function Save-State([string]$when) {
    $file = Join-Path $OutputDirectory "state-$when.txt"
    & {
        Get-NetIPInterface | Format-Table ifIndex, InterfaceAlias, AddressFamily, AutomaticMetric, InterfaceMetric, ConnectionState | Out-String -Width 200
        Get-DnsClientServerAddress | Format-Table InterfaceIndex, InterfaceAlias, AddressFamily, ServerAddresses | Out-String -Width 200
        Get-NetRoute -AddressFamily IPv4 | Format-Table ifIndex, DestinationPrefix, NextHop, RouteMetric | Out-String -Width 200
        Get-DnsClientGlobalSetting | Out-String
        & netsh.exe wfp show netevents file="$env:TEMP\events-$when.xml" timewindow=90 | Out-Null
        & netsh.exe wfp show filters file="$env:TEMP\filters-$when.xml" | Out-Null
    } *>&1 | Out-File -LiteralPath $file -Encoding utf8
}
# Reading them takes half a minute, so it waits until the machine is online again.
function Read-State([string]$when) {
    $file = Join-Path $OutputDirectory "state-$when.txt"; $events = "$env:TEMP\events-$when.xml"; $rules = "$env:TEMP\filters-$when.xml"
    & {
        $drops = ([xml](Get-Content -LiteralPath $events -Raw)).SelectNodes('//item[header/remotePort="53"]')
        "drops on port 53: $($drops.Count)"
        $drops | ForEach-Object { "$($_.type) $($_.header.ipProtocol) $($_.header.localAddrV4)->$($_.header.remoteAddrV4) $(Split-Path -Leaf "$($_.header.appId.asString)") filter $($_.classifyDrop.filterId) layer $($_.classifyDrop.layerId)" } |
            Group-Object | Sort-Object Count -Descending | Select-Object -First 40 | ForEach-Object { "$($_.Count) x $($_.Name)" }
        $drops | Select-Object -First 2 | ForEach-Object { $_.OuterXml }
        Remove-Item -LiteralPath $events
        $ids = @($drops | ForEach-Object { $_.classifyDrop.filterId } | Sort-Object -Unique)
        ([xml](Get-Content -LiteralPath $rules -Raw)).SelectNodes('//filters/item') | Where-Object { $_.filterId -in $ids -or $_.displayData.name -like 'Allow DNS-Server*' } |
            ForEach-Object { "rule $($_.filterId) $($_.displayData.name) | $($_.layerKey) | $(@($_.filterCondition.item | ForEach-Object { "$($_.fieldKey)=$($_.conditionValue.InnerText)" }) -join '; ')" }
        Remove-Item -LiteralPath $rules
    } *>&1 | Out-File -LiteralPath $file -Encoding utf8 -Append
}
# What CoCo could leave behind: its filters by the names in its log, a rule for port 53, routes, DNS servers of the cards.
function Save-Cards([string]$when) {
    foreach ($card in Get-NetIPInterface -AddressFamily IPv4) {
        $of = @{ InterfaceIndex = $card.ifIndex; ErrorAction = 'SilentlyContinue' }
        $addresses = Get-NetIPAddress @of -AddressFamily IPv4 | ForEach-Object { "$($_.IPAddress) $($_.AddressState) $($_.PrefixOrigin)/$($_.SuffixOrigin)" }
        $routes = Get-NetRoute @of | ForEach-Object { "$($_.DestinationPrefix)>$($_.NextHop)" }
        $dns = Get-DnsClientServerAddress @of | Where-Object ServerAddresses | ForEach-Object { "$($_.AddressFamily): $($_.ServerAddresses -join ',')" }
        Mark "cards, ${when}: $($card.InterfaceAlias) | $($card.ConnectionState) | $((Get-NetAdapter @of -IncludeHidden).Status) | IPv4 $($addresses -join '; ') | DNS $($dns -join '; ') | routes $($routes -join ' ')"
    }
}
# What Windows itself shows for IPv6 on a card without a DNS server.
$placeholders = 'fec0:0:0:ffff::1,fec0:0:0:ffff::2,fec0:0:0:ffff::3'
# OpenVPN's card stays installed. After a disconnect nothing of the connection may be on it.
function Test-OpenVpnCard([string]$when) {
    $card = Get-NetIPInterface -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object InterfaceAlias -like 'Local Area Connection*' | Select-Object -First 1
    if (-not $card) { Mark "${when}: no OpenVPN card"; return }
    $of = @{ InterfaceIndex = $card.ifIndex; ErrorAction = 'SilentlyContinue' }
    Check ("$($card.ConnectionState)" -eq 'Disconnected') "${when}: OpenVPN's card is not connected"
    Check (@(Get-NetIPAddress @of -AddressFamily IPv4 | Where-Object IPAddress -notlike '169.254.*').Count -eq 0) "${when}: OpenVPN's card has no IPv4 address but one that Windows gave it"
    Check (@(Get-DnsClientServerAddress @of | Where-Object { $_.ServerAddresses -and ($_.ServerAddresses -join ',') -ne $placeholders }).Count -eq 0) "${when}: OpenVPN's card has no DNS server"
    Check (@(Get-NetRoute @of | Where-Object DestinationPrefix -notmatch '^(169\.254\.|224\.|255\.|fe80|ff00)').Count -eq 0) "${when}: no route leads to OpenVPN's card"
}
function Get-Left {
    $rules = "$env:TEMP\filters-left.xml"; & netsh.exe wfp show filters file="$rules" | Out-Null
    $titles = @(Get-ChildItem $env:ProgramData -Recurse -Filter "$serviceName*.log" -ErrorAction SilentlyContinue | Select-String -Pattern 'Filter added:\s+(.+?) : ' | ForEach-Object { $_.Matches[0].Groups[1].Value } | Sort-Object -Unique)
    $items = @(([xml](Get-Content -LiteralPath $rules -Raw)).SelectNodes('//filters/item'))
    Remove-Item -LiteralPath $rules
    [pscustomobject]@{
        Titles  = $titles.Count
        Filters = @($items | Where-Object { "$($_.displayData.name)".Trim() -in $titles } | ForEach-Object { "filter $($_.displayData.name)" })
        Port53  = @($items | Where-Object { @($_.filterCondition.item | Where-Object { $_.fieldKey -eq 'FWPM_CONDITION_IP_REMOTE_PORT' -and $_.conditionValue.InnerText -match '(^|\D)53$' }).Count } | ForEach-Object { "port 53 $($_.displayData.name)" } | Sort-Object)
        Routes  = @(Get-NetRoute | Where-Object { $_.DestinationPrefix -notmatch '^(127\.|224\.|255\.|fe80|ff00|::1)' -and $_.InterfaceAlias -notlike 'vEthernet*' } | ForEach-Object { "route $($_.DestinationPrefix) $($_.InterfaceAlias) $($_.NextHop) $($_.RouteMetric)" } | Sort-Object -Unique)
        Dns     = @(Get-DnsClientServerAddress | Where-Object { $_.ServerAddresses -and $_.InterfaceAlias -notlike 'vEthernet*' -and $_.InterfaceAlias -notlike 'Loopback*' -and ($_.ServerAddresses -join ',') -ne $placeholders } | ForEach-Object { "dns $($_.InterfaceAlias) $($_.AddressFamily) $($_.ServerAddresses -join ',')" } | Sort-Object)
    }
}
foreach ($file in 'windows-logs.ps1', 'windows-tunnel.ps1', 'windows-wake.ps1') { . (Join-Path $PSScriptRoot "..\..\deploy\smoke\$file") }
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
$token = [guid]::NewGuid().ToString('n')

$times = Join-Path $OutputDirectory 'times.txt'
function Mark([string]$what, [long]$at = (Get-Now)) { Add-Content -LiteralPath $times -Value "$at $what" }
function Get-Now { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
function Set-Option([string]$key, [string]$name, [string]$value) {
    if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
    New-ItemProperty $key -Name $name -Value $value -PropertyType String -Force | Out-Null
}
function Start-App([string[]]$arguments) {
    $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
    $start.WorkingDirectory = $InstallRoot; $start.UseShellExecute = $false; $start.RedirectStandardError = $true; $start.RedirectStandardOutput = $true
    $arguments | ForEach-Object { $start.ArgumentList.Add($_) }
    $process = [System.Diagnostics.Process]::Start($start); $process.BeginErrorReadLine(); $process.BeginOutputReadLine(); return $process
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

# --- the other program
function Start-Asker([string]$name, [switch]$Spot, [switch]$Names) {
    $file = Join-Path $OutputDirectory "asker-$name.txt"
    $arguments = @('-dns', '1.1.1.1,1.0.0.1', '-card', $localIp, '-carddns', $cardDns, '-token', $token, '-out', "`"$file`"")
    if ($wsl -and $Method -eq 'dnstt') { $arguments += '-resolver', $address }
    if ($Spot) { $arguments += '-spot' }
    if ($Names) { $arguments += '-names' }
    $process = Start-Process "$env:RUNNER_TEMP\asker.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    return @{ Process = $process; File = $file }
}
# How often each kind of question was asked, and who answered it: $counts['card1'].other
function Get-Counts($asker, [long]$from, [long]$to) {
    $stream = New-Object System.IO.StreamReader ([System.IO.File]::Open($asker.File, 'Open', 'Read', 'ReadWrite'))
    try { $lines = $stream.ReadToEnd() -split "`n" } finally { $stream.Dispose() }
    $counts = @{}
    foreach ($line in $lines) {
        if ($line -notmatch '^(\d+) (\w+) (tunnel|other|none)( \d+)?\s*$') { continue }
        $time, $kind, $result = [long]$Matches[1], $Matches[2], $Matches[3]
        if ($time -lt $from -or $time -gt $to) { continue }
        if (-not $counts[$kind]) { $counts[$kind] = @{ tunnel = 0; other = 0; none = 0; all = 0 } }
        $counts[$kind][$result]++; $counts[$kind].all++
    }
    return $counts
}
# In a part of the round where the app is connected: names and pages work through the tunnel, and nobody else answers.
function Test-Works([string]$when, [long]$from) {
    $counts = Get-Counts $asker $from (Get-Now)
    foreach ($kind in 'lookup', 'page', 'dns1') { Check ($counts[$kind].tunnel -ge 2) "${when}: '$kind' is answered through the tunnel" }
    Test-Alone $when $from
}
function Test-Alone([string]$when, [long]$from) {
    Start-Sleep -Seconds 4   # the last questions have ended
    $counts = Get-Counts $asker $from ((Get-Now) - 4000)
    foreach ($kind in $counts.Keys) { Mark "$when ${kind}: $($counts[$kind].tunnel)/$($counts[$kind].other)/$($counts[$kind].none)" }
    $isAsked = @($kinds | Where-Object { $counts[$_].all -lt 3 }).Count -eq 0
    $isAlone = @($counts.Keys | Where-Object { $counts[$_].other -gt 0 -or ($_ -match '^(card|resolver)' -and $counts[$_].tunnel -gt 0) }).Count -eq 0
    Check ($isAsked -and $isAlone) "${when}: the count of the answers"
}
# The rules that Windows has now: those for the DNS servers name the tunnel's adapter, the one for the tunnel's program names
# its resolver.
function Test-Rules([string]$when) {
    $file = Join-Path $env:TEMP 'filters.xml'
    & netsh.exe wfp show filters file="$file" | Out-Null
    $filters = ([xml](Get-Content -LiteralPath $file -Raw)).SelectNodes('//filters/item')
    Remove-Item -LiteralPath $file
    $byName = { param($name) @($filters | Where-Object { $_.displayData.name -like $name }) }
    $keys = { param($filter) @($filter.filterCondition.item | ForEach-Object fieldKey) }
    $dns = & $byName 'Allow DNS-Server*'
    Check ($dns.Count -ge 2 -and @($dns | Where-Object { (& $keys $_) -notcontains 'FWPM_CONDITION_INTERFACE_INDEX' }).Count -eq 0) "${when}: the rules for the DNS servers"
    if ($Method -eq 'dnstt') {
        $client = & $byName 'Allow the DNS tunnel client*'
        Check ($client.Count -ge 2 -and @($client | Where-Object { (& $keys $_) -notcontains 'FWPM_CONDITION_IP_REMOTE_ADDRESS' }).Count -eq 0) "${when}: the rules for the tunnel's program"
    }
}
function Wait-Connected([string]$when, [int]$seconds = 90) {
    $at = Watch-Button $button 'Connected' $seconds
    Check ($at -gt 0) "${when}: the app is connected"
    if (-not $at) { throw "not connected: $when" }
    Start-Sleep -Seconds 2
    return Get-Now
}
function Register-SwitchOn([int]$seconds) {
    $command = "Enable-NetAdapter -Name '$($adapterName.Replace("'", "''"))' -Confirm:`$false"
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -EncodedCommand $([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command)))"
    Register-ScheduledTask -TaskName $switchOnTask -Action $action -Trigger (New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds($seconds)) -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
}
# A machine inside this one for the servers. It has a network of its own, which stays when the network card is switched off.
function Start-Machine {
    Mark "Linux is set up"
    & wsl.exe --import tunnelpeer "$env:RUNNER_TEMP\tunnelpeer" "$env:RUNNER_TEMP\rootfs.tar.gz" --version 2 | Out-Null
    Check ($LASTEXITCODE -eq 0) 'the machine for the test server exists'
    Mark 'Linux starts'
    $script:keeper = Start-Process wsl.exe -ArgumentList '-d', 'tunnelpeer', '-u', 'root', 'sleep', '3600' -PassThru -WindowStyle Hidden
    $bin = (& wsl.exe -d tunnelpeer -u root wslpath -a ("$env:RUNNER_TEMP\peer" -replace '\\', '/')).Trim()
    Mark 'Linux runs'
    & wsl.exe -d tunnelpeer -u root sh -c "cp $bin/* /tmp/ && chmod 755 /tmp/*" | Out-Null
    return ((& wsl.exe -d tunnelpeer -u root ip -4 -o addr show eth0) -join ' ' | Select-String 'inet (\d+(\.\d+){3})').Matches[0].Groups[1].Value
}

# Every question on port 53 at the network cards, with its time. Which card: see cards.txt.
function Start-Recording([string]$name) {
    & pktmon.exe start --capture --comp nics --pkt-size 0 --file-name "$env:TEMP\$name.etl" | Out-Null
    Mark "recording $name starts"
}
function Stop-Recording([string]$name) {
    & pktmon.exe stop | Out-Null
    Mark "recording $name ends"
    & pktmon.exe etl2txt "$env:TEMP\$name.etl" --out "$env:TEMP\$name.txt" | Out-Null
    $time = ''; $card = ''; $rows = New-Object System.Collections.Generic.List[string]; $tunnel = 0
    foreach ($line in [System.IO.File]::ReadLines("$env:TEMP\$name.txt")) {
        if ($line -match '::(\S+ [\d:]+\.\d{3})\d* \[Microsoft-Windows-PktMon\].*Component (\d+)') { $time = $Matches[1]; $card = $Matches[2]; continue }
        if ($line -match '(\S+) > (\S+\.(53|853)): Flags \[S[A-Z]*\]') {
            $at = ([DateTimeOffset]::new([DateTime]::SpecifyKind([DateTime]::Parse($time), 'Utc'))).ToUnixTimeMilliseconds()
            $rows.Add("$at card $card $($Matches[1]) > $($Matches[2]) TCP tcp-connect-$($Matches[3])"); continue
        }
        if ($line -match '(\S+) > (\S+\.53): .*? ([A-Z]+)\? (\S+)') {
            if ($Matches[4] -like '*coco-ci.example.') { $tunnel++; continue }   # the DNS tunnel itself
            $at = ([DateTimeOffset]::new([DateTime]::SpecifyKind([DateTime]::Parse($time), 'Utc'))).ToUnixTimeMilliseconds()
            $rows.Add("$at card $card $($Matches[1]) > $($Matches[2]) $($Matches[3]) $($Matches[4])")
        }
    }
    $rows = @($rows | Sort-Object -Unique)
    Mark "recording ${name}: $($rows.Count) questions at the cards, and $tunnel of the DNS tunnel"
    Mark "recording ${name}: $(@($rows | Where-Object { $_ -like '*tcp-connect-*' }).Count) of them open a TCP connection to port 53 or 853"
    $rows | Select-Object -First 5000 | Set-Content "$OutputDirectory\questions-$name.txt"
    Remove-Item -LiteralPath "$env:TEMP\$name.etl", "$env:TEMP\$name.txt"
}

# --- install, with the internet still there
Save-Cards 'nothing of CoCo is installed'
if ($Part -ne 'linux') {   # 'linux': the app is never on this machine, and nothing is held back
$p = Start-Process -FilePath $InstallerPath -ArgumentList @('install', '--root', "`"$InstallRoot`"", '--accept-licenses', '--default-answer', '--confirm-command') -PassThru -RedirectStandardOutput "$env:TEMP\install.log" -RedirectStandardError "$env:TEMP\install.err"
Check ($p.WaitForExit(600000) -and $p.ExitCode -eq 0) 'installed'
if ((Get-Service $serviceName).Status -ne 'Running') { Start-Service $serviceName }
Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
} else { Mark 'nothing is installed' }
$internetIp = Get-InternetIp
$route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
$adapterName = (Get-NetAdapter -InterfaceIndex $route.InterfaceIndex).Name
$localIp = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
Get-NetAdapter | ForEach-Object { Mark "adapter $($_.Name) speed $($_.LinkSpeed)" }
if ($CardMetric) { Get-NetIPInterface -InterfaceIndex $route.InterfaceIndex | Set-NetIPInterface -InterfaceMetric $CardMetric }
$cardBefore = (Get-NetIPInterface -InterfaceIndex $route.InterfaceIndex | Sort-Object AddressFamily | ForEach-Object { "$($_.AutomaticMetric)/$($_.InterfaceMetric)" }) -join ' '
Mark "card metric before: $cardBefore"
# 'same': the user has given the network card the DNS server that the connection has too.
if ($Case -eq 'same') { Set-DnsClientServerAddress -InterfaceIndex $route.InterfaceIndex -ServerAddresses '1.1.1.1', '1.0.0.1' }
# 'other': another public server.
if ($Case -eq 'other') { Set-DnsClientServerAddress -InterfaceIndex $route.InterfaceIndex -ServerAddresses '9.9.9.9', '149.112.112.112' }
$cardDns = (Get-DnsClientServerAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4).ServerAddresses | Select-Object -First 1
# The router case: both DNS servers of the connection are the gateway of this network.
$dns1, $dns2 = if ($Dns -eq 'router') { $route.NextHop, $route.NextHop } else { '1.1.1.1', '1.0.0.1' }
$switchOnTask = 'CoCo VPN DNS round adapter'
$app = $null; $watcher = $null; $wsl = $null; $keeper = $null; $watchdog = $null; $asker = $null; $servers = @()
$kinds = @('dns1', 'dns2', 'card1', 'card2', 'cardtcp1', 'cardown', 'lookup', 'page') + @(if ($Method -eq 'dnstt') { 'resolver' })

try {
    Set-Option $appKey 'appLanguage' 'en_US'
    Set-Option $appKey 'saveLogs' 'true'
    Set-Option $appKey 'logEnableDate' (Get-Date -Format s)
    # 'open': without the kill switch. 'open-slow': and the tunnel's DNS server answers after 2 s. 'sites': only one address
    # goes through the tunnel.
    Set-Option $appKey 'killSwitchEnabled' $(if ($Case -like 'open*') { 'false' } else { 'true' })
    if ($AllowedDns) { Set-Option $appKey 'allowedDnsServers' $AllowedDns }
    if ($Case -eq 'open-slow') { $env:DNS_DELAY = '2s' }
    if ($Case -eq 'sites') {
        Set-Option $appKey 'sitesSplitTunnelingEnabled' 'true'
        Set-Option $appKey 'routeMode' '1'
        $site = '198.51.100.7/32'   # as Qt keeps a list with this one entry
        $bytes = [byte[]](0, 0, 0, 8, 0, 0, 0, 1, 0, 0, 0, ($site.Length * 2)) + [Text.Encoding]::BigEndianUnicode.GetBytes($site) + [byte[]](0, 0, 0, 10, 0, 0, 0, 0)
        $text = '@Variant(' + [Text.Encoding]::Latin1.GetString($bytes) + ')'
        New-ItemProperty $appKey -Name 'ForwardSites' -Value ([Text.Encoding]::Unicode.GetBytes($text)) -PropertyType Binary -Force | Out-Null
    }
    Set-Option $appKey 'primaryDns' $dns1      # for a profile without DNS servers
    Set-Option $appKey 'secondaryDns' $dns2
    # For a machine that may never come back: its state gets out while the app blocks the internet.
    if (Test-Path "$env:RUNNER_TEMP\beacon.exe") {
        $beacon = Start-Process "$env:RUNNER_TEMP\beacon.exe" -PassThru -WindowStyle Hidden -RedirectStandardError "$OutputDirectory\beacon-errors.txt" -ArgumentList '-card', $route.InterfaceIndex, '-address', $localIp, '-directory', "`"$OutputDirectory`"", '-key', "`"$PSScriptRoot\report.pem`"", '-name', "beacon-$Method-$CardMetric-$Case$(if ($ProfileAsOwnServer) { '-own' })$(if ($AllowedDns) { '-allowed' })-$env:COPY-$env:GITHUB_RUN_ID", '-branch', $env:BEACON_BRANCH
        Start-Sleep -Seconds 1
        Check (-not $beacon.HasExited) 'the record of each step is on'
    }
    if ($Method -in 'xray', 'xray-name') {
        $id = [guid]::NewGuid().ToString()
        $xrayDir = Join-Path $env:RUNNER_TEMP 'xray-server'
        @{ log = @{ loglevel = 'none'; access = 'none'; error = 'none' }
           inbounds = @(@{ listen = '0.0.0.0'; port = 18443; protocol = 'vless'; settings = @{ clients = @(@{ id = $id }); decryption = 'none' } })
           outbounds = @(@{ protocol = 'freedom'; settings = @{ redirect = '127.0.0.1:18080' } }) } | ConvertTo-Json -Depth 8 | Set-Content "$xrayDir\server.json"
        New-NetFirewallRule -DisplayName 'CoCo VPN test server' -Direction Inbound -Protocol TCP -LocalPort 18443 -Action Allow | Out-Null
        $servers += Start-Process "$env:RUNNER_TEMP\xray-target.exe" -ArgumentList '-token', $token -PassThru -WindowStyle Hidden
        $servers += Start-XrayServer
        $hostPart = if ($Method -eq 'xray-name') { ($localIp -replace '\.', '-') + '.sslip.io' } else { $localIp }
        $data = "vless://$id@${hostPart}:18443?type=tcp&security=none&encryption=none#Test"
    } elseif ($Method -in 'awg', 'wireguard') {
        New-NetFirewallRule -DisplayName 'CoCo VPN test server' -Direction Inbound -Protocol UDP -LocalPort 31892 -Action Allow | Out-Null
        $peer = Start-Peer "$env:RUNNER_TEMP\wg-peer.exe" 31892 ($Method -eq 'awg')
        $servers += $peer.Process; $config = $peer.Config; $token = $config.token
        $hostPart = ($localIp -replace '\.', '-') + '.sslip.io'
        $data = (@('[Interface]', "PrivateKey = $($config.clientPrivateKey)", "Address = $($config.clientIp)/32", "DNS = $dns1, $dns2", 'MTU = 1280') +
            @($config.awg.PSObject.Properties | ForEach-Object { "$($_.Name) = $($_.Value)" }) +
            @('[Peer]', "PublicKey = $($config.peerPublicKey)", "PresharedKey = $($config.presharedKey)", 'AllowedIPs = 0.0.0.0/0, ::/0', "Endpoint = ${hostPart}:31892", 'PersistentKeepalive = 25')) -join "`n"
    } elseif ($Method -eq 'openvpn') {
        $address = Start-Machine
        & wsl.exe -d tunnelpeer -u root sh -c 'apk add --no-progress -q openvpn && mkdir -p /dev/net && ip addr add 1.1.1.1/32 dev lo && ip addr add 1.0.0.1/32 dev lo && ip addr add 198.51.100.7/32 dev lo'
        Check ($LASTEXITCODE -eq 0) 'the OpenVPN server is installed'
        $serverIdentity = New-OpenVpnIdentity 'server'; $clientIdentity = New-OpenVpnIdentity 'client'
        $serverConfig = @('dev tun', 'proto udp', 'lport 31886', 'mode server', 'tls-server', 'dh none', 'topology net30', 'push "topology net30"',
            'ifconfig 10.77.0.1 10.77.0.2', 'ifconfig-pool 10.77.0.4 10.77.0.251', 'route 10.77.0.0 255.255.255.0', 'keepalive 2 8', $(if ($DnsFrom -eq 'server') { "push `"dhcp-option DNS $dns1`"`npush `"dhcp-option DNS $dns2`"" } else { '' }), 'log /tmp/openvpn.log',
            "peer-fingerprint $($clientIdentity.Fingerprint)", $serverIdentity.Text, '') -join "`n"
        [System.IO.File]::WriteAllText("$env:TEMP\server.conf", $serverConfig)
        $path = (& wsl.exe -d tunnelpeer -u root wslpath -a ("$env:TEMP\server.conf" -replace '\\', '/')).Trim()
        & wsl.exe -d tunnelpeer -u root sh -c "cp '$path' /tmp/server.conf && chmod 600 /tmp/server.conf && openvpn --config /tmp/server.conf --daemon"
        Remove-Item -LiteralPath "$env:TEMP\server.conf"
        $wsl = Start-Process wsl.exe -ArgumentList '-d', 'tunnelpeer', '-u', 'root', '/tmp/xray-target', '-web', '198.51.100.7:80', '-dns', '1.1.1.1:53,1.0.0.1:53', '-token', $token -PassThru -WindowStyle Hidden
        $hostPart = ($address -replace '\.', '-') + '.sslip.io'
        $data = @('client', 'dev tun', 'proto udp', "remote $hostPart 31886", 'nobind', 'persist-key', 'persist-tun', 'redirect-private local', $(if ($DnsFrom -eq 'export') { "resolv-retry infinite`nverb 3`ntls-version-min 1.2`ndhcp-option DNS $dns1`ndhcp-option DNS $dns2`n`nredirect-gateway def1 ipv6 bypass-dhcp`nblock-ipv6" } elseif ($DnsFrom -eq 'profile') { "dhcp-option DNS $dns1`ndhcp-option DNS $dns2" } else { '' }),
            "peer-fingerprint $($serverIdentity.Fingerprint)", $clientIdentity.Text, $(if ($ProfileAsOwnServer) { 'block-outside-dns' } else { '' }), '') -join "`n"
    } else {
        $address = Start-Machine
        $wsl = Start-Process wsl.exe -ArgumentList '-d', 'tunnelpeer', '-u', 'root', '/tmp/peer', '-token', $token, '-udp', "${address}:53" -PassThru -WindowStyle Hidden -RedirectStandardOutput "$env:TEMP\peer.out" -RedirectStandardError "$env:TEMP\peer.err"
        $key = ''
        for ($i = 0; $i -lt 30 -and -not $key; $i++) {
            Start-Sleep -Seconds 1
            $key = "$(@(Get-Content "$env:TEMP\peer.out") | Where-Object { $_ -match '^pubkey ' } | Select-Object -First 1)" -replace '^pubkey ', ''
        }
        if (-not $key) { throw 'the test server did not start' }
        # The app sends its resolver through the network's gateway. This one is on a network inside this computer.
        $inside = (Find-NetRoute -RemoteIPAddress $address | Select-Object -First 1).InterfaceIndex
        Set-NetIPInterface -InterfaceIndex $inside -AddressFamily IPv4 -InterfaceMetric 1
        New-NetRoute -DestinationPrefix "$address/32" -InterfaceIndex $inside -NextHop 0.0.0.0 -RouteMetric 0 -PolicyStore ActiveStore | Out-Null
        $tunnel = @{
            log = @{ loglevel = 'error' }
            inbounds = @(@{ listen = '127.0.0.1'; port = 10808; protocol = 'socks'; settings = @{ udp = $true } })
            outbounds = @(@{ protocol = 'vless'; settings = @{ vnext = @(@{ address = '127.0.0.1'; port = 8053; users = @(@{ id = '00000000-0000-4000-8000-000000000001'; encryption = 'none' }) }) }
                streamSettings = @{ network = 'tcp'; security = 'none' } })
            dnstt = @{ domain = 't.coco-ci.example'; pubkey = $key.Trim(); resolvers = @("udp:${address}:53") }
        } | ConvertTo-Json -Depth 12 -Compress
        $data = @{
            containers = @(@{ container = 'amnezia-dnstt'; dnstt = @{ last_config = $tunnel; isThirdPartyConfig = $true; port = '53'; transport_proto = 'udp' } })
            defaultContainer = 'amnezia-dnstt'; description = 'DNS round'; hostName = '203.0.113.10'; dns1 = $dns1; dns2 = $dns2
        } | ConvertTo-Json -Depth 8 -Compress
    }
    Start-Sleep -Seconds 2
    Check (-not (@($servers) + @($wsl) | Where-Object { $_ -and $_.HasExited })) 'the test server runs'

    # GitHub gives up a machine that is offline for about two and a half minutes.
    Set-Content "$env:TEMP\watchdog.ps1" @"
`$watch = [Diagnostics.Stopwatch]::StartNew(); `$online = 0
while (`$watch.Elapsed.TotalSeconds -lt 330 -and `$watch.Elapsed.TotalSeconds - `$online -lt 320) {
    try { if ((Invoke-WebRequest 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 3 -NoProxy).Content -match 'Microsoft Connect Test') { `$online = `$watch.Elapsed.TotalSeconds } } catch { }
    Start-Sleep -Seconds 2
}
Add-Content -LiteralPath '$times' "`$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) FAIL the watchdog ends the connection, offline for `$([int](`$watch.Elapsed.TotalSeconds - `$online)) s"
Get-NetAdapter -IncludeHidden | Where-Object { `$_.Status -ne 'Not Present' } | ForEach-Object { Add-Content -LiteralPath '$OutputDirectory\watchdog.txt' "adapter `$(`$_.Name) `$(`$_.Status)" }
Get-NetRoute -AddressFamily IPv4 | ForEach-Object { Add-Content -LiteralPath '$OutputDirectory\watchdog.txt' "route `$(`$_.DestinationPrefix) `$(`$_.InterfaceAlias) `$(`$_.NextHop) `$(`$_.RouteMetric)" }
Get-Process | Where-Object { `$_.Name -match 'CoCo|tun2|openvpn|dnstt|asker' } | ForEach-Object { Add-Content -LiteralPath '$OutputDirectory\watchdog.txt' "`$(`$_.Name) `$(`$_.Id) responding `$(`$_.Responding)" }
Get-Process -Name '$appName', '$serviceName', 'tun2socks', 'openvpn' -ErrorAction SilentlyContinue | Stop-Process -Force
Get-NetAdapter | Where-Object Status -eq 'Disabled' | Enable-NetAdapter -Confirm:`$false
"@
    $watchdog = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile', '-File', "`"$env:TEMP\watchdog.ps1`""

    # Without a connection every kind of question must get its answer, or silence proves nothing later.
    $asker = Start-Asker 'before'; $from = Get-Now; Start-Sleep -Seconds 8; $asker.Process.Kill()
    $counts = Get-Counts $asker $from (Get-Now)
    foreach ($kind in $kinds) { Check ($counts[$kind].other -gt 0) "before the connection: '$kind' is answered" }

    & netsh.exe wfp set options netevents=on | Out-Null
    $leftBefore = Get-Left
    Save-Cards 'before the first connection'
    & pktmon.exe comp list | Set-Content "$OutputDirectory\cards.txt"
    & pktmon.exe filter add names -p 53 | Out-Null
    & pktmon.exe filter add tls -p 853 | Out-Null
    Start-Recording 'first'
    # Before the connection, so that the recording is seen to see each kind.
    $asker = Start-Asker 'control' -Names; Start-Sleep -Seconds 3; $asker.Process.Kill()
    # The state of the tunnel's own address, from its first moment.
    $here = (Get-NetAdapter -IncludeHidden).ifIndex -join ','
    Set-Content "$env:TEMP\address.ps1" @"
`$last = ''; `$end = (Get-Date).AddSeconds(150)
while ((Get-Date) -lt `$end) {
    `$now = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object InterfaceIndex -NotIn $here | ForEach-Object { `$_.InterfaceAlias + '=' + `$_.AddressState }) -join ' '
    if (`$now -ne `$last) { `$last = `$now; Add-Content '$OutputDirectory\address.txt' ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds().ToString() + ' ' + `$now) }
    Start-Sleep -Milliseconds 50
}
"@
    $watcher = Start-Process (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile', '-File', "`"$env:TEMP\address.ps1`""
    Start-Sleep -Seconds 3
    if ($Part -eq 'linux') {
        $asker = Start-Asker 'round' -Names
        Start-Sleep -Seconds 60
        $second = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and $_.Name -like 'vEthernet*nat*' } | Select-Object -First 1
        if ($second) { Set-DnsClientServerAddress -InterfaceIndex $second.ifIndex -ServerAddresses $cardDns; Mark 'the second adapter goes off'; Disable-NetAdapter -Name $second.Name -Confirm:$false; Start-Sleep -Seconds 3; Enable-NetAdapter -Name $second.Name -Confirm:$false; Mark 'the second adapter is back' } else { Mark 'no second adapter' }
        Start-Sleep -Seconds 30
        $asker.Process.Kill()
        Check (Wait-Internet $internetIp 15) 'the internet is there after that'
        Stop-Recording 'first'
        return
    }
    if ($Part -eq 'control') {
        $port = if ($Method -eq 'openvpn') { 31886 } else { 53 }
        Get-NetFirewallRule -Direction Outbound -Action Allow -Enabled True | Disable-NetFirewallRule
        New-NetFirewallRule -DisplayName 'test server' -Direction Outbound -RemoteAddress $address -Action Allow | Out-Null
        if (Test-Path "$env:RUNNER_TEMP\beacon.exe") { New-NetFirewallRule -DisplayName 'test beacon' -Direction Outbound -Program "$((Get-Item "$env:RUNNER_TEMP\beacon.exe").FullName)" -Action Allow | Out-Null }
        $sender = Start-ThreadJob -ArgumentList $address, $port -ScriptBlock {
            param($to, $port)
            $client = New-Object System.Net.Sockets.UdpClient; $client.Connect($to, $port); $packet = [byte[]]::new(600); $sent = 0
            $watch = [Diagnostics.Stopwatch]::StartNew()
            while ($watch.Elapsed.TotalSeconds -lt 80) { try { $null = $client.Send($packet, 600); $sent++ } catch { }; Start-Sleep -Milliseconds 4 }
            $sent
        }
        Set-NetFirewallProfile -All -Enabled True -DefaultOutboundAction Block
        Mark 'the network is held back'
        $asker = Start-Asker 'round' -Names
        Start-Sleep -Seconds 30
        Save-State 'connected'; Read-State 'connected'
        $second = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and $_.Name -like 'vEthernet*nat*' } | Select-Object -First 1
        if ($second) { Set-DnsClientServerAddress -InterfaceIndex $second.ifIndex -ServerAddresses $cardDns; Mark 'the second adapter goes off'; Disable-NetAdapter -Name $second.Name -Confirm:$false; Start-Sleep -Seconds 3; Enable-NetAdapter -Name $second.Name -Confirm:$false; Mark 'the second adapter is back' } else { Mark 'no second adapter' }
        $rest = 78 - $sender.PSBeginTime.Subtract((Get-Date)).Negate().TotalSeconds
        if ($rest -gt 0) { Start-Sleep -Seconds $rest }
        Set-NetFirewallProfile -All -DefaultOutboundAction Allow
        Mark 'the network is let through'
        $asker.Process.Kill()
        Check (Wait-Internet $internetIp 15) 'the internet is there after that'
        Mark "packets to the test server: $(Receive-Job (Wait-Job $sender -Timeout 20))"
        Stop-Recording 'first'
        return
    }
    $app = Start-App @('--import', $data, '--connect', '0')
    $button = Find-Button $app $states 60
    $at = Watch-Button $button 'Connected' 90
    if (-not $at) { throw 'not connected' }
    foreach ($family in 'IPv4', 'IPv6') {
        Get-NetIPInterface -AddressFamily $family | Where-Object { $_.InterfaceAlias -in 'CoCoVPN', 'tun2' -or $_.InterfaceIndex -eq $route.InterfaceIndex -or $_.InterfaceAlias -like 'Local Area Connection*' } |
            ForEach-Object { Mark "metric $family $($_.InterfaceAlias): $($_.InterfaceMetric), automatic $($_.AutomaticMetric), $($_.ConnectionState)" }
    }
    # Get-NetIPInterface shows nothing for a metric of 0.
    $own = & netsh.exe interface ipv4 show interfaces | ForEach-Object { if ($_ -match '^\s*(\d+)\s+(\d+)\s+\d+\s+\S+\s+(CoCoVPN|tun2)\s*$') { [pscustomobject]@{ Index = $Matches[1]; Metric = $Matches[2]; Name = $Matches[3] } } }
    if ($own) { Check ($own.Metric -eq '0') "the metric of $($own.Name), adapter $($own.Index), is 0: $($own.Metric)" }
    & netsh.exe interface ipv6 show interfaces | Where-Object { $_ -match '(CoCoVPN|tun2)\s*$' } | ForEach-Object { Mark "IPv6, index and metric first: $($_.Trim())" }
    # Nothing else asks meanwhile.
    if ($Part -in 'short', 'long', 'questions') {
        $asker = Start-Asker 'spot' -Spot
        $null = $asker.Process.WaitForExit(40000)
    }
    if ($Part -ne 'network') { Save-State 'connected' }
    if ($Part -in 'long', 'reading') { Mark 'the recordings are read'; Read-State 'connected'; Mark 'the recordings are read, done' }
    # The adapter that the firewall's rule for the DNS servers names, and the tunnel's own.
    $rule = Get-ChildItem $env:ProgramData -Recurse -Filter "$serviceName*.log" -ErrorAction SilentlyContinue |
        ForEach-Object { Get-Content -LiteralPath $_.FullName } | ForEach-Object { if ($_ -match 'Adapter for the DNS servers:\s*(-?\d+)') { $Matches[1] } } | Select-Object -Last 1
    $tunnel = Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -like '10.77.0.*' -or $_.IPAddress -like '10.33.0.*' } | Select-Object -First 1
    if ($rule) { Check ($rule -eq [string]$tunnel.InterfaceIndex) "the DNS rule's adapter $rule is the tunnel's: $($tunnel.InterfaceIndex) $($tunnel.InterfaceAlias)" } else { Mark 'no adapter in the log for the DNS rule' }
    $handedOver = Get-CimInstance Win32_Process -Filter "Name='openvpn.exe'" | ForEach-Object { if ($_.CommandLine -match '--config\s+"?([^"]+?)"?(\s--|$)') { $Matches[1] } }
    if ($handedOver) { Mark "the profile given to OpenVPN has the option: $([bool](Select-String -LiteralPath $handedOver -Pattern '^\s*block-outside-dns' -Quiet))" }
    if ($Case -eq 'sites') {
        $names = @{ inside = '198.51.100.7'; outside = $internetIp }
        foreach ($name in $names.Keys) { Mark "$name goes through $((Find-NetRoute -RemoteIPAddress $names[$name] | Select-Object -First 1).InterfaceAlias)" }
        Check (Test-Internet $internetIp) 'an address that is not on the list is reached'
    }
    # The names go on over the disconnect. GitHub ends a job whose machine is away for too long, so the parts are short.
    $asker = Start-Asker 'round' -Names
    Start-Sleep -Seconds 6
    if ($Case -in 'same', 'other' -and $Part -in 'short', 'long', 'adapter') {
        # Another adapter with a DNS server of its own goes and comes back.
        $second = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and $_.Name -like 'vEthernet*nat*' } | Select-Object -First 1
        if ($second) {
            Set-DnsClientServerAddress -InterfaceIndex $second.ifIndex -ServerAddresses $cardDns
            Mark 'the second adapter goes off'
            Disable-NetAdapter -Name $second.Name -Confirm:$false
            Start-Sleep -Seconds 3
            Enable-NetAdapter -Name $second.Name -Confirm:$false
            Mark 'the second adapter is back'
            Start-Sleep -Seconds 6
        } else { Mark 'no second adapter' }
    } elseif ($Part -in 'short', 'long') { Start-Sleep -Seconds 4 }
    Press $button
    Check ((Watch-Button $button 'Connect' 30) -gt 0) 'the app disconnects'
    Mark 'disconnected'
    Start-Sleep -Seconds 6
    $asker.Process.Kill()
    Stop-Recording 'first'
    Check (Wait-Internet $internetIp 15) 'the internet is there after that'
    $left = Get-Left
    if ($Method -eq 'openvpn') {
        Save-Cards 'after the disconnect'
        Test-OpenVpnCard 'after the disconnect'
        Start-Sleep -Seconds 30
        Save-Cards '30 s later'
        Test-OpenVpnCard '30 s later'
    }
    Check ($left.Titles -gt 5) "the log names the filters that CoCo adds: $($left.Titles)"
    foreach ($kind in 'Filters', 'Port53', 'Routes', 'Dns') {
        $more = @($left.$kind | Where-Object { $_ -notin $leftBefore.$kind }); $gone = @($leftBefore.$kind | Where-Object { $_ -notin $left.$kind })
        $more | ForEach-Object { Mark "left behind: $_" }; $gone | ForEach-Object { Mark "missing: $_" }
        Check (-not $more.Count -and -not $gone.Count) "after the disconnect as before the connection: $kind, $(@($left.$kind).Count)"
    }
    if ($Part -notin 'long', 'reading', 'network') { Read-State 'connected' }
    Get-NetIPInterface -AddressFamily IPv4 | Where-Object InterfaceAlias -like 'Local Area Connection*' | ForEach-Object { Mark "after the disconnect, metric IPv4 $($_.InterfaceAlias): $($_.InterfaceMetric), automatic $($_.AutomaticMetric)" }
    $cardAfter = (Get-NetIPInterface -InterfaceIndex $route.InterfaceIndex | Sort-Object AddressFamily | ForEach-Object { "$($_.AutomaticMetric)/$($_.InterfaceMetric)" }) -join ' '
    Check ($cardAfter -eq $cardBefore) "the network card's metric is as before: $cardAfter"
    if ($Case -in 'all', 'same', 'other' -and $Part -in 'short', 'long', 'network') {
        Start-Sleep -Seconds 90   # the machine talks to GitHub, about once a minute
        # For information: a second connection, and the network gone for some seconds in it.
        Start-Recording 'second'
        $asker = Start-Asker 'second' -Names
        Press $button
        if (Watch-Button $button 'Connected' 30) {
            Start-Sleep -Seconds 8
            Register-SwitchOn 8
            Mark 'the network goes off'
            Disable-NetAdapter -Name $adapterName -Confirm:$false
            Start-Sleep -Seconds 10
            Mark 'the network is back'
            $null = Watch-Button $button 'Connected' 30
            Start-Sleep -Seconds 8
        }
        Mark 'the end of the second part'
        if ($button.Current.Name -ne 'Connect') { Press $button; $null = Watch-Button $button 'Connect' 20 }
        Mark 'disconnected'
        $asker.Process.Kill()
        Stop-Recording 'second'
    }
    Check (-not $watchdog.HasExited) 'all of this without the watchdog'
} catch {
    Check $false "round: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
    if ($app -and -not $app.HasExited) { $app.Kill() }
    if ($asker -and -not $asker.Process.HasExited) { $asker.Process.Kill() }
    if ($failures.Count) { Get-Process -Name $serviceName, 'tun2socks', 'openvpn' -ErrorAction SilentlyContinue | Stop-Process -Force }
    Enable-NetAdapter -Name $adapterName -Confirm:$false -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $switchOnTask -Confirm:$false -ErrorAction SilentlyContinue
    if ($watcher -and -not $watcher.HasExited) { $watcher.Kill() }
    & pktmon.exe stop 2>&1 | Out-Null
    if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
    $servers | Where-Object { -not $_.HasExited } | ForEach-Object { $_.Kill() }
    if ($wsl) { & wsl.exe --terminate tunnelpeer | Out-Null }
    # Every single time and answer, for the people who run this. Encrypted: the log is public and holds only the checks.
    Get-ChildItem $env:ProgramData -Recurse -Filter "$serviceName*.log" -ErrorAction SilentlyContinue | ForEach-Object {
        Get-Content -LiteralPath $_.FullName | Where-Object { $_ -notmatch 'Filter added' } | Set-Content "$OutputDirectory\service.txt" }
    Get-Content -LiteralPath (Join-Path $env:APPDATA 'CoCoVPN\CoCoVPN\log\CoCoVPN.log') -ErrorAction SilentlyContinue | Select-String 'Xray|Reconnect|Failed|closed|answer|Connection' | Set-Content "$OutputDirectory\app.txt"
    $all = Get-ChildItem $OutputDirectory -Filter *.txt | ForEach-Object { "## $($_.Name)"; Get-Content -LiteralPath $_.FullName }
    Set-Content -LiteralPath "$env:TEMP\all.log" -Value $all
    Compress-Archive -LiteralPath "$env:TEMP\all.log" -DestinationPath "$env:TEMP\all.zip" -Force
    & 'C:\Program Files\Git\usr\bin\openssl.exe' cms -encrypt -binary -aes256 -outform PEM -in "$env:TEMP\all.zip" -out "$env:TEMP\all.pem" "$PSScriptRoot\report.pem" "$PSScriptRoot\report2.pem"
    Get-Content "$env:TEMP\all.pem" | ForEach-Object { Write-Host $_ }
    # The same encrypted report on a branch: when GitHub has given this machine up, no log arrives.
    $body = @{ message = 'Temporary: an encrypted report'; branch = 'claude/measure-records'; content = [Convert]::ToBase64String([IO.File]::ReadAllBytes("$env:TEMP\all.pem")) } | ConvertTo-Json
    $name = "$Method-$CardMetric-$Case$(if ($ProfileAsOwnServer) { '-own' })$(if ($AllowedDns) { '-allowed' })-$env:COPY-$env:GITHUB_RUN_ID.pem"
    for ($i = 0; $i -lt 40; $i++) {
        try { $null = Invoke-RestMethod "https://api.github.com/repos/$env:GITHUB_REPOSITORY/contents/$name" -Method Put -Headers @{ Authorization = "Bearer $env:REPORT_TOKEN" } -Body $body -ContentType 'application/json' -TimeoutSec 20; break } catch { Start-Sleep -Seconds (3 + (Get-Random -Maximum 5)) }
    }
}
Write-Host 'measured'
