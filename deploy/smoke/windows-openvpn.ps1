# Real data through OpenVPN: the installed app connects, with the kill switch on and all traffic in the tunnel, to a server
# with a network stack of its own (openvpn-guest/), and a web page that exists only there is read and written to. A job of
# its own runs it, because the machine is offline while the app is connected.
# curl.exe asks for the page and not the app, because the kill switch lets the app itself through.
# -Without takes the page or the kill switch away, to see that the test notices: it then succeeds when the round fails there.
# Not covered: a way over the real internet, the server's way on to the internet (TunnelTrafficTest), IPv6, Wi-Fi, sleep.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory,
    [string]$InstallRoot = 'C:\CoCo VPN smoke',
    [ValidateSet('nothing', 'page', 'kill switch')] [string]$Without = 'nothing')
$ErrorActionPreference = 'Stop'

$serviceName = 'CoCoVPN-service'
$appName = 'CoCoVPN'
$appExe = Join-Path $InstallRoot 'CoCoVPN.exe'
$settings = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
$page = '203.0.113.10'        # only in the guest, reached through the tunnel
$pageBeside = '203.0.113.11'  # the same page; Windows gets a route to it past the tunnel
$name = 'only.in.the-guest.test'

New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$report = Join-Path $OutputDirectory 'openvpn.txt'
$failures = New-Object System.Collections.Generic.List[string]
$clock = [System.Diagnostics.Stopwatch]::StartNew()
function Note([string]$line) { $line = '[{0,6:n1}] {1}' -f $clock.Elapsed.TotalSeconds, $line; Write-Host $line; Add-Content -LiteralPath $report -Value $line -Encoding utf8 }
function Check([bool]$passed, [string]$what) { if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) } }
. (Join-Path $PSScriptRoot 'windows-tunnel.ps1')
. (Join-Path $PSScriptRoot 'windows-beside-amnezia.ps1')
. (Join-Path $PSScriptRoot 'openvpn-guest/guest.ps1')

$sent = Join-Path $env:TEMP 'sent.bin'
$received = Join-Path $env:TEMP 'received.bin'
$headers = Join-Path $env:TEMP 'headers.txt'

# curl with an own address asks from that address, so Windows sends it by that adapter: only the kill switch can stop it.
function Invoke-Curl([string]$from, [int]$seconds, [string[]]$arguments) {
    $own = if ($from) { @('--interface', $from) } else { @() }
    Remove-Item -LiteralPath $received, $headers -ErrorAction SilentlyContinue
    & curl.exe --silent --noproxy '*' --connect-timeout $seconds --max-time ($seconds * 5) --dump-header $headers --output $received @own @arguments
    return $LASTEXITCODE -eq 0
}

# Whether the page arrives whole: the server names the checksum of what it sent.
function Test-Download([string]$ip, [string]$from = '', [int]$seconds = 2) {
    if (-not (Invoke-Curl $from $seconds @("http://$ip/"))) { return $false }
    return (Get-Content -LiteralPath $headers -Raw) -match "(?i)X-Sha256: $((Get-FileHash -LiteralPath $received -Algorithm SHA256).Hash)" -and
        (Get-Item -LiteralPath $received).Length -ge 1MB
}

# The same the other way: the server answers with the checksum of what it got.
function Test-Upload([string]$ip, [int]$seconds) {
    [IO.File]::WriteAllBytes($sent, [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(2MB))
    if (-not (Invoke-Curl '' $seconds @('--header', 'Expect:', '--data-binary', "@$sent", "http://$ip/"))) { return $false }
    return (Get-Content -LiteralPath $headers -Raw) -match "(?i)X-Sha256: $((Get-FileHash -LiteralPath $sent -Algorithm SHA256).Hash)"
}

# Whether the real internet answers, told by the content.
function Test-RealPage([string]$from) {
    return (Invoke-Curl $from 2 @('--header', 'Host: www.msftconnecttest.com', "http://$internetPage/connecttest.txt")) -and
        (Get-Content -LiteralPath $received -Raw) -match 'Microsoft Connect Test'
}

function Test-RealDns([string]$from) {
    $client = [System.Net.Sockets.UdpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Parse($from), 0))
    try {
        # one.one.one.one, type A
        $question = [byte[]](0x43, 0x43, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0) + [byte[]](, 3 + [Text.Encoding]::ASCII.GetBytes('one')) * 4 + [byte[]](0, 0, 1, 0, 1)
        $null = $client.Send($question, $question.Length, '8.8.8.8', 53)
        return $client.ReceiveAsync().Wait(2000)
    } catch { return $false } finally { $client.Dispose() }
}

# Every way past the tunnel. Each must work without the connection, or its silence during the connection proves nothing.
$waysPast = [ordered]@{
    'a web page on the internet, from the address of the network adapter' = { Test-RealPage $adapterAddress }
    'a DNS server on the internet, from the address of the network adapter' = { Test-RealDns $adapterAddress }
    'the server directly, by a route past the tunnel' = { Test-Download $pageBeside }
    'the server directly, from the address beside it' = { Test-Download $pageBeside $guest.HostAddress }
}

function Test-WaysOpen([string]$when) {
    foreach ($way in $waysPast.Keys) {
        $isOpen = $false
        for ($i = 0; $i -lt 10 -and -not $isOpen; $i++) { if ($i) { Start-Sleep -Seconds 1 }; $isOpen = & $waysPast[$way] }
        Check $isOpen "${when}: answer from $way"
    }
}

function Test-WaysShut([string]$when) {
    $before = (Get-GuestSeen).Direct
    $answers = @{}
    foreach ($i in 1..3) { foreach ($way in $waysPast.Keys) { if (& $waysPast[$way]) { $answers[$way]++ } } }
    foreach ($way in $waysPast.Keys) { Check (-not $answers[$way]) "${when}: no answer from $way" }
    Check ((Get-GuestSeen).Direct -eq $before) "${when}: no packet for the page reached the server directly"
}

function Get-TunnelAddress { Get-NetIPAddress -IPAddress '10.8.0.*', '10.9.0.*' -ErrorAction SilentlyContinue | Select-Object -First 1 }

# Whether the app's button says so. Quiet and quick, because it is asked again and again.
function Test-Connected {
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    $element = [System.Windows.Automation.AutomationElement]
    $isApp = New-Object System.Windows.Automation.PropertyCondition $element::ProcessIdProperty, $app.Id
    $isText = New-Object System.Windows.Automation.PropertyCondition $element::NameProperty, 'Connected'
    $window = $element::RootElement.FindFirst([System.Windows.Automation.TreeScope]::Children, $isApp)
    return $window -and $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $isText)
}

# For measuring: the page had answered, and the download right after it did not come. Tries again every second for 30 s and
# says when it comes, which way Windows takes, and what the server counts. When it has come back, the round goes on to its
# later checks, and is red all the same.
function Show-Recovery([string]$when, [int]$first, [System.Diagnostics.Stopwatch]$since) {
    $came = $null
    $trying = 0
    $again = 0
    while ($since.Elapsed.TotalSeconds -lt 32 -and $trying -lt 3) {
        $round = [System.Diagnostics.Stopwatch]::StartNew()
        $way = @(Find-NetRoute -RemoteIPAddress $page -ErrorAction SilentlyContinue)
        $count = if ($way) { Get-NetAdapterStatistics -Name $way[0].InterfaceAlias -ErrorAction SilentlyContinue }
        $isWhole = Test-Download $page
        $code = $LASTEXITCODE
        if ($isWhole) { $trying++; if ($null -eq $came) { $came = $since.Elapsed.TotalSeconds } } elseif ($null -ne $came) { $again++ }
        Note "  ${when}, $($since.Elapsed.TotalSeconds.ToString('n1')) s: curl $code, from $($way[0].IPAddress) by '$($way[0].InterfaceAlias)', adapter $($count.SentBytes) bytes out, $($count.ReceivedBytes) in"
        Start-Sleep -Milliseconds ([Math]::Max(0, 1000 - $round.ElapsedMilliseconds))
    }
    $seen = Get-GuestSeen
    Note "  ${when}: the server counted $($seen.Tunnel) packets through the tunnel, $($seen.Direct) directly"
    Note "  RECOVERY ${when}: first download curl $first, $(if ($null -eq $came) { 'did not come back within 30 s' } else { "back after $($came.ToString('n1')) s, then failed again $again times" })"
    $script:isBack = $null -ne $came
}

# Waits until the page comes through the tunnel, and says how long each step took: the adapter has its address, Windows
# has checked the address, the app says "Connected", and the first answer of the page.
function Wait-Page([string]$when, [int]$seconds) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $asking = Start-ThreadJob -ArgumentList $page, $watch, $seconds -ScriptBlock {
        param($page, $watch, $seconds)
        while ($watch.Elapsed.TotalSeconds -lt $seconds) {
            & curl.exe --silent --noproxy '*' --connect-timeout 0.5 --max-time 5 --output NUL "http://$page/"
            if ($LASTEXITCODE -eq 0) { return $watch.Elapsed.TotalSeconds }
            Start-Sleep -Milliseconds 100
        }
    }
    $at = @{}
    $old = (Get-TunnelAddress).IPAddress   # left by an OpenVPN that was ended by force
    while ($watch.Elapsed.TotalSeconds -lt $seconds -and ($at.Count -lt 3 -or $asking.State -eq 'Running')) {
        $address = Get-TunnelAddress | Where-Object IPAddress -ne $old
        if ($address -and -not $at.Address) { $at.Address = $watch.Elapsed.TotalSeconds }
        if ($address.AddressState -eq 'Preferred' -and -not $at.Checked) { $at.Checked = $watch.Elapsed.TotalSeconds }
        if (-not $at.Connected -and (Test-Connected)) { $at.Connected = $watch.Elapsed.TotalSeconds }
        Start-Sleep -Milliseconds 100
    }
    $pageAt = $asking | Wait-Job -Timeout 10 | Receive-Job
    $asking | Remove-Job -Force
    Note ('  {0}: address after {1:n1} s, checked by Windows after {2:n1} s, "Connected" after {3:n1} s, page after {4:n1} s' -f $when, $at.Address, $at.Checked, $at.Connected, $pageAt)
    $script:isBack = $false
    if (-not $at.Connected) { return $false }
    $since = [System.Diagnostics.Stopwatch]::StartNew()
    if (Test-Download $page) { return $true }
    Show-Recovery $when $LASTEXITCODE $since
    return $false
}

# What OpenVPN gave its adapter is gone again.
function Test-AdapterClean {
    foreach ($adapter in @(Get-NetAdapter -IncludeHidden | Where-Object InterfaceDescription -match 'TAP')) {
        $address = @(Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object IPAddress -notlike '169.254.*').IPAddress
        $dns = @((Get-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses | Where-Object { $_ })
        $routes = @(Get-NetRoute -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object DestinationPrefix -in '0.0.0.0/0', '0.0.0.0/1', '128.0.0.0/1').DestinationPrefix
        Note "  the adapter: $($adapter.Status), address [$address], DNS [$dns], routes [$routes]"
        Check (-not $address -and -not $dns -and -not $routes) 'disconnected: the adapter has nothing left of the connection'
    }
}

# The service starts OpenVPN from its own copy of the profile: one while connected, which only the system and administrators
# can open, and none afterwards, also when OpenVPN was ended by force.
function Test-ProfileCopy([string]$when, [int]$expected) {
    $run = Join-Path $InstallRoot 'run'
    $count = Get-OpenVpnCopyCount
    Check ($count -eq $expected) "${when}: the service has $expected copies of the profile ($count)"
    foreach ($path in @($run) + @(Get-ChildItem -LiteralPath $run -File -Force -ErrorAction SilentlyContinue).FullName | Where-Object { $_ }) {
        $others = @((Get-Acl -LiteralPath $path).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
            Where-Object { $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -notin 'S-1-5-18', 'S-1-5-32-544' })
        Check ($others.Count -eq 0) "${when}: only the system and administrators can open its $(if ($path -eq $run) { 'folder' } else { 'copy' })"
    }
}

function Show-Routes {
    Get-NetRoute -AddressFamily IPv4 | Where-Object { $_.DestinationPrefix -in '0.0.0.0/0', '0.0.0.0/1', '128.0.0.0/1', "$($guest.Address)/32", "$pageBeside/32" } |
        ForEach-Object { Note "  route $($_.DestinationPrefix) by $($_.NextHop) on '$($_.InterfaceAlias)', metric $($_.RouteMetric)+$($_.InterfaceMetric)" }
}

function Get-Route([string]$prefix, $adapterIndex, $nextHop) {
    @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix $prefix -InterfaceIndex $adapterIndex -ErrorAction SilentlyContinue |
        Where-Object { -not $nextHop -or $_.NextHop -eq $nextHop })
}

# Routes that are not OpenVPN's, or that somebody wants to keep. The service must leave them when it removes old ones.
function Add-OtherRoutes {
    $tunnel = (Get-TunnelAddress).InterfaceIndex
    $nextHop = (Get-Route '0.0.0.0/1' $tunnel)[0].NextHop
    $null = & route.exe -p add 198.51.100.7 mask 255.255.255.255 $nextHop if $tunnel
    $null = New-NetRoute -DestinationPrefix '198.51.100.8/32' -InterfaceIndex $tunnel -NextHop '10.8.0.200' -PolicyStore ActiveStore
    $null = New-NetRoute -DestinationPrefix '128.0.0.0/1' -InterfaceIndex $route.InterfaceIndex -NextHop $route.NextHop -RouteMetric 5000 -PolicyStore ActiveStore
    return @{ 'a permanent route on the OpenVPN adapter' = '198.51.100.7/32', $tunnel, $nextHop
        'a route on it with another next hop' = '198.51.100.8/32', $tunnel, '10.8.0.200'
        'half of all traffic on the network adapter' = '128.0.0.0/1', $route.InterfaceIndex, $route.NextHop }
}

# What the service wrote about old routes. Its log holds no address there except the fixed ones of this test.
function Get-RouteLog {
    @(Select-String -LiteralPath (Join-Path $env:ProgramData "$appName\log\$serviceName.log") -SimpleMatch 'OpenVpnLeftovers:' -ErrorAction SilentlyContinue |
        ForEach-Object { $_.Line })
}

# GitHub ends a machine that it cannot hear for about 100 s, and it listens only now and then. So no stretch in which the
# internet can be blocked may last longer than 80 s, and a break of more than a minute with the internet open follows.
# When a stretch lasts too long all the same, a process of its own ends the app and the connection.
function Start-Stretch {
    $script:stretch = [System.Diagnostics.Stopwatch]::StartNew()
    $script:watchdog = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-Command', "`"Start-Sleep 80; Get-Process -Name '$appName', '$serviceName', 'openvpn' | Stop-Process -Force`"")
}

function Stop-Stretch([bool]$isBreakNeeded = $true) {
    Check (-not $watchdog.HasExited) "$([int]$stretch.Elapsed.TotalSeconds) s without the internet, or with it only for a moment: not longer than 80 s"
    if (-not $watchdog.HasExited) { $watchdog.Kill() }
    if (-not $isBreakNeeded) { return }
    $online = 0
    foreach ($i in 1..15) { Start-Sleep -Seconds 5; if (Test-RealPage '') { $online++ } }
    Note "  a break of 75 s: the internet could be reached $online of 15 times"
}

$guest = $null
$app = $null
$watchdog = $null
try {
    $guest = Start-Guest
    if ($Without -eq 'page') { $null = Invoke-Guest 'without-page' }
    Note "  the server is at $($guest.Address), Windows beside it at $($guest.HostAddress)"
    Start-Sleep 20
    Note '  a pause of 20 s before the installation'

    $install = Start-Process -FilePath $InstallerPath -PassThru -RedirectStandardOutput "$OutputDirectory\install.log" -RedirectStandardError "$OutputDirectory\install.err" `
        -ArgumentList @('install', '--root', "`"$InstallRoot`"", '--accept-licenses', '--default-answer', '--confirm-command')
    Check ($install.WaitForExit(600000)) 'the app was installed'
    if ((Get-Service $serviceName).Status -ne 'Running') { Start-Service $serviceName }
    Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
    if (-not (Test-Path -LiteralPath $settings)) { New-Item -Path $settings -Force | Out-Null }
    New-ItemProperty -LiteralPath $settings -Name 'killSwitchEnabled' -PropertyType String -Value "$($Without -ne 'kill switch')".ToLowerInvariant() -Force | Out-Null
    New-ItemProperty -LiteralPath $settings -Name 'saveLogs' -PropertyType String -Value 'true' -Force | Out-Null
    New-ItemProperty -LiteralPath $settings -Name 'logEnableDate' -PropertyType String -Value (Get-Date -Format s) -Force | Out-Null

    $route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    $adapterAddress = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
    $internetPage = ([System.Net.Dns]::GetHostAddresses('www.msftconnecttest.com') | Where-Object AddressFamily -eq 'InterNetwork' | Select-Object -First 1).IPAddressToString
    $guestAdapter = (Get-NetIPAddress -IPAddress $guest.HostAddress).InterfaceIndex
    $null = New-NetRoute -DestinationPrefix "$pageBeside/32" -InterfaceIndex $guestAdapter -NextHop $guest.Address -PolicyStore ActiveStore

    # Before
    Check (-not (Test-Download $page)) 'before: the page in the tunnel cannot be reached'
    Test-WaysOpen 'before'

    # Connected
    Start-Stretch
    $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
    $start.WorkingDirectory = $InstallRoot
    @('--import', $guest.Profile, '--connect', '0') | ForEach-Object { $start.ArgumentList.Add($_) }
    $app = [System.Diagnostics.Process]::Start($start)
    $isLoaded = Wait-Page 'from the start of the app' 40
    Show-Routes
    Check $isLoaded 'connected: 2 MB came whole from the page in the tunnel'
    if (-not $isLoaded -and -not $isBack) { throw 'the round needs a connection' }
    Test-ProfileCopy 'connected' 1
    $before = (Get-GuestSeen).Direct
    Check (Test-Upload $page 5) 'connected: 2 MB went whole to it'
    Check (@([System.Net.Dns]::GetHostAddresses($name).IPAddressToString) -contains $page) 'connected: a name that only the server knows was looked up'
    $tunnelAddress = (Get-TunnelAddress).IPAddress
    $seen = Get-GuestSeen
    $seen.Requests | Where-Object { $_ -notmatch " $([regex]::Escape($pageBeside)) " } | ForEach-Object { Note "  the server saw: $_" }
    foreach ($request in 'GET', 'POST') { Check ($seen.Requests -contains "$request $tunnelAddress $page $(2MB)") "connected: the server saw the $request from the tunnel's address" }
    Check ($seen.Tunnel -gt 1000 -and $seen.Direct -eq $before) "connected: the data came through the tunnel ($($seen.Tunnel) packets), none of it directly"
    # The guest passes nothing on, so there is no answer, but it sees that the request came.
    Check (-not (Test-RealPage '') -and (Get-GuestSeen).Other -gt $seen.Other) 'connected: a request to the internet goes to the server'
    Test-WaysShut 'connected'
    # The tunnel still works after a while.
    Start-Sleep -Seconds 20
    Check (Test-Download $page '' 5) 'connected: the page still comes whole'

    # Disconnected and connected again, as a user does
    Check (Invoke-AppButton $app 'Connected') 'the button disconnects'
    Check (Wait-OpenVpnGone) 'disconnected: OpenVPN has ended'
    Test-ProfileCopy 'disconnected' 0
    Test-AdapterClean
    Stop-Stretch
    Start-Stretch
    Check (Invoke-AppButton $app 'Connect') 'the button connects'
    Check (Wait-Page 'second connection' 40) 'second connection: the page comes whole'

    # OpenVPN is ended by force, as if it had crashed: the internet stays blocked, and the next connection works
    if ($Without -eq 'nothing') {
        foreach ($i in 1..6) {
            if ($i -eq 2) {   # the first time there is no permanent route at all
                $otherRoutes = Add-OtherRoutes
                foreach ($kind in $otherRoutes.Keys) { $other = $otherRoutes[$kind]; Check ([bool](Get-Route @other)) "before a forced end: $kind" }
            }
            Get-Process -Name 'openvpn' | Stop-Process -Force
            Check (Wait-AppText $app 'The VPN connection was lost or failed' 30) "ended by force ${i}: the app says so"
            Test-ProfileCopy "ended by force ${i}" 0
            if ($i -eq 1) { Test-WaysShut 'ended by force' }
            Check (Invoke-AppButton $app 'Close') "ended by force ${i}: the message can be closed"
            Start-Sleep -Seconds 2
            Check (Invoke-AppButton $app 'Disconnect and unblock the internet') "ended by force ${i}: the notice has its button"
            $isOpen = $false
            for ($t = 0; $t -lt 10 -and -not $isOpen; $t++) { if ($t) { Start-Sleep -Seconds 1 }; $isOpen = Test-RealPage '' }
            Check $isOpen "ended by force ${i}: the button ends the block"
            if ($i -in 2, 4, 6) { Stop-Stretch; Start-Stretch }
            # An old way to the server, as after a change of the network: nothing answers there.
            $toServer = "$($guest.Address)/32", $route.InterfaceIndex, $route.NextHop
            $null = New-NetRoute -DestinationPrefix $toServer[0] -InterfaceIndex $toServer[1] -NextHop $toServer[2] -RouteMetric 0 -PolicyStore ActiveStore
            if ($i -eq 5) {
                # While AmneziaVPN is connected (a stand-in, windows-beside-amnezia.ps1), nothing may happen to the routes
                $isOfPrograms = { $_.NextHop -ne '0.0.0.0' -and $_.Protocol -eq 'NetMgmt' }
                $before = @(Get-NetRoute -AddressFamily IPv4 | Where-Object $isOfPrograms | ForEach-Object { "$($_.DestinationPrefix) $($_.NextHop) $($_.InterfaceIndex)" } | Sort-Object)
                Install-AmneziaStandIn
                Check (Invoke-AppButton $app 'Connect') 'beside AmneziaVPN: the button to connect'
                Check (Wait-AppText $app 'AmneziaVPN is connected' 20) 'beside AmneziaVPN: the app says why it does not connect'
                Start-Sleep -Seconds 3
                Check ((Get-OpenVpnCount) -eq 0) 'beside AmneziaVPN: no OpenVPN was started'
                $after = @(Get-NetRoute -AddressFamily IPv4 | Where-Object $isOfPrograms | ForEach-Object { "$($_.DestinationPrefix) $($_.NextHop) $($_.InterfaceIndex)" } | Sort-Object)
                Check ([bool]($before -match '^0\.0\.0\.0/1 ') -and "$before" -eq "$after") "beside AmneziaVPN: no route was removed ($($before.Count) before, $($after.Count) after)"
                Check (Invoke-AppButton $app 'Close') 'beside AmneziaVPN: the message can be closed'
                Remove-AmneziaStandIn
                Start-Sleep -Seconds 2
            }
            # The sixth server is one with another tunnel network.
            if ($i -eq 6) {
                $null = Invoke-Guest 'other-network'
                # An OpenVPN of CoCo that was left running, and another app's program with the same name
                $waiting = '--client --dev null --remote 127.0.0.1 9 --auth-user-pass --management-query-passwords --management 127.0.0.1 31890 --management-hold'
                $leftRunning = Start-Process (Join-Path $InstallRoot 'openvpn.exe') "$waiting --peer-fingerprint $((@('00') * 32) -join ':')" -WindowStyle Hidden -PassThru
                $ofOthers = Join-Path $env:TEMP 'another-app\openvpn.exe'
                $null = New-Item -ItemType Directory -Force (Split-Path $ofOthers)
                Copy-Item "$env:SystemRoot\System32\ping.exe" $ofOthers
                $ofOthers = Start-Process $ofOthers '-t 127.0.0.1' -WindowStyle Hidden -PassThru
                Start-Sleep -Seconds 2
                Check (-not $leftRunning.HasExited -and -not $ofOthers.HasExited) 'ended by force 6: two other openvpn.exe are running'
            }
            Check (Invoke-AppButton $app 'Connect') "ended by force ${i}: the button to connect"
            $isLoaded = Wait-Page "connection after the forced end $i" 40
            Check $isLoaded "ended by force ${i}: the page comes whole through the next connection"
            if (-not $isLoaded -and -not $isBack) { throw 'the round needs a connection' }
            Test-ProfileCopy "connected after the forced end $i" 1
            # The service has removed the old routes, and only those
            $tunnel = (Get-TunnelAddress).InterfaceIndex
            $pairs = (Get-Route '0.0.0.0/1' $tunnel).Count, (Get-Route '128.0.0.0/1' $tunnel).Count
            Check ("$pairs" -eq '1 1') "ended by force ${i}: only the new routes are on the adapter ($pairs)"
            Check (-not (Get-Route @toServer)) "ended by force ${i}: the old way to the server is gone"
        }
        Check ((Get-TunnelAddress).IPAddress -like '10.9.0.*') 'ended by force 6: the last connection is in the other tunnel network'
        Check $leftRunning.HasExited 'after the forced ends: the OpenVPN that CoCo had left running was ended'
        Check (-not $ofOthers.HasExited) "after the forced ends: another app's program with the same name still runs"
        $ofOthers | Stop-Process -Force
        foreach ($kind in $otherRoutes.Keys) { $other = $otherRoutes[$kind]; Check ([bool](Get-Route @other)) "after the forced ends: still there is $kind" }
        # The service removes a route only when netsh's list of active routes names it.
        $routeLog = Get-RouteLog
        $routeLog | ForEach-Object { Note "  the service's log: $_" }
        foreach ($old in '0.0.0.0/1', '128.0.0.0/1', 'to the server') {
            $times = @($routeLog -match "old route $([regex]::Escape($old)) removed").Count
            Check ($times -ge 6) "after the forced ends: by its log the service removed the old route $old after each of them ($times)"
        }
        Show-Routes
        Test-WaysShut 'connected again'
    }

    # The server is gone, and the app does not know it yet
    $null = Invoke-Guest 'stop'
    Start-Sleep -Seconds 2
    Check (-not (Test-Download $page)) 'server gone: the page cannot be reached'
    Test-WaysShut 'server gone'

    # Disconnected
    Check (Invoke-AppButton $app 'Connected') 'the app shows that it is connected, and can be disconnected'
    Check (Wait-OpenVpnGone) 'disconnected at the end: OpenVPN has ended'
    Test-ProfileCopy 'disconnected at the end' 0
    Stop-Stretch $false
    Test-WaysOpen 'disconnected'
    Test-AdapterClean
    Check (-not (Test-Download $page)) 'disconnected: the page in the tunnel cannot be reached'
    Check (Wait-Lookup 10) 'disconnected: names can be looked up'
} catch {
    Check $false "stopped: $($_.Exception.Message)"
} finally {
    if ($failures.Count -and $guest) {
        if ($app -and -not $app.HasExited) { $null = Invoke-AppButton $app '(what does the app show?)' }
        Show-Routes
        Get-RouteLog | ForEach-Object { Note "  the service's log: $_" }
        & wsl.exe -d $guestName --exec tail -n 15 /root/coco/openvpn.log /root/coco/start.log | ForEach-Object { Note "  guest: $_" }
    }
    if ($app -and -not $app.HasExited) { $app.Kill() }
    if ($failures.Count) { Get-Process -Name $serviceName, 'openvpn' -ErrorAction SilentlyContinue | Stop-Process -Force }
    if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
    $null = & route.exe delete 198.51.100.7 2>&1
    Stop-Guest
}
if ($Without -ne 'nothing') {
    $expected = @{ page = 'connected: 2 MB came whole from the page in the tunnel'
        'kill switch' = 'connected: no answer from a web page on the internet, from the address of the network adapter' }[$Without]
    Note "RESULT without the ${Without}: the round failed in $($failures.Count) places: $($failures -join '; ')"
    exit [int](-not $failures.Contains($expected))
}
if ($failures.Count) { Note "RESULT: FAILED ($($failures.Count)): $($failures -join '; ')"; exit 1 }
Note 'RESULT: PASSED'
