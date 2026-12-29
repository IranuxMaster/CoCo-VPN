# Data through AmneziaWG, WireGuard and XRay from a server that is another computer: a small Linux guest (openvpn-guest/guest.ps1)
# in which tunnel-peer/ runs. The service gets all traffic, as from the app, and connects to the guest's own address, on a network
# this computer is attached to, and to an address behind the guest, which is then the gateway; each with the kill switch on and off.
# Then the server goes away for 45 s and comes back, while Windows stays attached to its network. Once the adapter that leads
# to the server is switched off and on instead, and once only a list of networks goes into the tunnel, the server's among them.
# With XRay the installed app connects, to an address that only the default route leads to; that route goes by the guest then.
# A job of its own runs it, because the machine is offline while the tunnel is up. windows-guest-setup.ps1 comes before it.
# Not covered: the app's window with WireGuard, XRay on the server's own network, a way over the real internet, Wi-Fi.
# With -Away only this: the server is away for four minutes, in one of three ways (Test-LongAway), and comes back.
param([Parameter(Mandatory)] [string]$OutputDirectory, [string]$InstallRoot = 'C:\CoCo VPN smoke', [ValidateSet('link', 'address', 'router')] [string[]]$Away, [switch]$AllTraffic, [switch]$OneGateway)
$ErrorActionPreference = 'Stop'

$serviceName = 'CoCoVPN-service'
$appName = 'CoCoVPN'
$behind = '10.99.0.1'
$ports = @{ AmneziaWG = 31893; WireGuard = 31894 }
$appExe = Join-Path $InstallRoot 'CoCoVPN.exe'
$settings = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'

New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$failures = New-Object System.Collections.Generic.List[string]
$clock = [System.Diagnostics.Stopwatch]::StartNew()
function Note([string]$line) { Write-Host ('[{0,6:n1}] {1}' -f $clock.Elapsed.TotalSeconds, $line) }
function Check([bool]$passed, [string]$what) { if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) } }
. (Join-Path $PSScriptRoot 'windows-logs.ps1')
. (Join-Path $PSScriptRoot 'windows-tunnel.ps1')
. (Join-Path $PSScriptRoot 'openvpn-guest/guest.ps1')

function Invoke-Linux([string]$command) { & wsl.exe -d $guestName --exec sh -c $command }

function Copy-ToGuest([string]$file, [string]$to) {
    $path = (& wsl.exe -d $guestName --exec wslpath -a ($file -replace '\\', '/')).Trim()
    Invoke-Linux "cp '$path' $to && chmod +x $to"
    if ($LASTEXITCODE -ne 0) { throw "$to was not copied into the guest" }
}

# Builds one of the test's own programs for the guest.
function Copy-ProgramToGuest([string]$name, [string]$to) {
    $exe = Join-Path $env:TEMP "$name-linux"
    $env:GOOS = 'linux'; $env:CGO_ENABLED = '0'
    Push-Location (Join-Path $PSScriptRoot $name)
    try { & go build -mod=readonly -o $exe . 2>&1 | ForEach-Object { Write-Host $_ } } finally { Pop-Location; $env:GOOS = $env:CGO_ENABLED = '' }
    Copy-ToGuest $exe $to
}

# Starts the servers in the guest and returns the client's side of the configuration of each.
function Start-GuestPeers {
    Copy-ProgramToGuest 'tunnel-peer' '/root/peer'
    Invoke-Linux "ip addr add $behind/32 dev lo"
    $configs = @{}
    foreach ($protocol in $ports.Keys) {
        $awg = if ($protocol -eq 'AmneziaWG') { '-awg' }
        $null = Start-Process wsl.exe -WindowStyle Hidden -ArgumentList '-d', $guestName, '--exec', 'sh', '-c', "`"/root/peer -port $($ports[$protocol]) $awg -out /root/$protocol.json 2> /root/$protocol.log`""
        for ($i = 0; $i -lt 20 -and -not $configs[$protocol]; $i++) {
            Start-Sleep -Milliseconds 500
            $text = Invoke-Linux "cat /root/$protocol.json 2> /dev/null"
            if ($text) { $configs[$protocol] = $text -join '' | ConvertFrom-Json }
        }
        if (-not $configs[$protocol]) { throw "the server for $protocol did not start: $(Invoke-Linux "tail -n 3 /root/$protocol.log")" }
    }
    return $configs
}

# Starts an XRay server in the guest, with a stand-in for the internet behind it, and returns what the app imports.
function Start-GuestXray {
    $id = [guid]::NewGuid().ToString()
    $token = [guid]::NewGuid().ToString('n')
    $directory = Join-Path $env:TEMP 'xray-linux'
    $zip = "$directory.zip"
    Invoke-WebRequest 'https://github.com/XTLS/Xray-core/releases/download/v26.3.27/Xray-linux-64.zip' -OutFile $zip -TimeoutSec 120 -MaximumRetryCount 3 -RetryIntervalSec 5
    if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne '23cd9af937744d97776ee35ecad4972cf4b2109d1e0fe6be9930467608f7c8ae') { throw 'the XRay download has another hash' }
    Expand-Archive $zip $directory -Force
    @{ log       = @{ loglevel = 'none'; access = 'none'; error = 'none' }
       inbounds  = @(@{ listen = '0.0.0.0'; port = 18443; protocol = 'vless'; settings = @{ clients = @(@{ id = $id }); decryption = 'none' } })
       outbounds = @(@{ protocol = 'freedom'; settings = @{ redirect = '127.0.0.1:18080' } }) } | ConvertTo-Json -Depth 8 | Set-Content "$directory\server.json"
    Copy-ToGuest "$directory\xray" '/root/xray'
    Copy-ToGuest "$directory\server.json" '/root/xray.json'
    Copy-ProgramToGuest 'xray-target' '/root/target'
    foreach ($command in "/root/target -port 18080 -token $token", '/root/xray run -c /root/xray.json') {
        $null = Start-Process wsl.exe -WindowStyle Hidden -ArgumentList '-d', $guestName, '--exec', 'sh', '-c', "`"$command > /dev/null 2>&1`""
    }
    $isReady = $false
    for ($i = 0; $i -lt 20 -and -not $isReady; $i++) { Start-Sleep -Milliseconds 500; $isReady = "$(Invoke-Linux 'netstat -ltn | grep -cE ":(18080|18443) "')" -eq '2' }
    if (-not $isReady) { throw 'the XRay server did not start' }
    # A documentation address: only the test's server answers for it.
    return [pscustomobject]@{ Import = "vless://$id@${behind}:18443?type=tcp&security=none&encryption=none#Test"; peerIp = '198.51.100.1'; token = $token }
}

# From the server that $config describes at the time
function Test-Page { try { [string](Invoke-WebRequest "http://$($config.peerIp)/" -TimeoutSec 3 -NoProxy).Content -eq $config.token } catch { $false } }

# The page has to come within $seconds, and then five times in a row.
function Test-Pages([int]$seconds) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Page)) { if ($watch.Elapsed.TotalSeconds -gt $seconds) { Note "  no page in $seconds s"; return $false } }
    Note ('  the first page after {0:n1} s' -f $watch.Elapsed.TotalSeconds)
    return @(1..5 | Where-Object { Start-Sleep -Milliseconds 300; Test-Page }).Count -eq 5
}

# The networks that this computer is attached to go into the tunnel, its own addresses do not, and neither does the server.
function Test-Routes([string]$when, [string]$server) {
    $routes = @(Get-NetRoute -InterfaceAlias $appName -ErrorAction SilentlyContinue).DestinationPrefix
    $own = @(Get-NetIPAddress | Where-Object { $_.InterfaceAlias -ne $appName -and $_.IPAddress -notmatch '^(127\.|169\.254\.|::1$|fe80:)' } | ForEach-Object { "$($_.IPAddress)/$(if ($_.AddressFamily -eq 'IPv6') { 128 } else { 32 })" })
    Note "  routes into the tunnel: $($routes -join ', ')"
    Check ($routes -contains $hostNetwork) "${when}: the network of this computer goes into the tunnel"
    Check ($own.Count -ge 2 -and -not @($own | Where-Object { $_ -in $routes })) "${when}: none of its $($own.Count) addresses does"
    Check ("$(@(Get-NetRoute -DestinationPrefix "$server/32" -ErrorAction SilentlyContinue).InterfaceIndex)" -eq "$hostIndex") "${when}: the route to the server is on the network adapter only"
}

# When the next hop does not answer, Windows must not send the tunnel's own packets into the tunnel.
function Test-ServerAway([string]$name, [string]$server) {
    $before = (Get-NetAdapterStatistics -Name $appName).SentBytes
    # Again and again: something sets the guest's adapter up again now and then.
    Invoke-Linux 'touch /root/away; ip link set eth0 down'
    $null = Start-Process wsl.exe -WindowStyle Hidden -ArgumentList '-d', $guestName, '--exec', 'sh', '-c', "`"while [ -e /root/away ]; do ip link set eth0 down; sleep 0.1; done`""
    $away = [System.Diagnostics.Stopwatch]::StartNew()
    $pages = 0
    while ($away.Elapsed.TotalSeconds -lt 45) { if (Test-Page) { $pages++ } }
    $sent = (Get-NetAdapterStatistics -Name $appName).SentBytes - $before
    Invoke-Linux "rm /root/away; sleep 0.5; ip link set eth0 up; ip route replace $hostAddress/32 dev eth0 src $server; ip route replace default via $hostAddress"
    Check ($pages -eq 0) "${name}: no page while the server is away ($pages)"
    Check ($sent -lt 5MB) "${name}: little is sent into the tunnel meanwhile ($([Math]::Round($sent / 1KB)) KB)"
    Check (Test-Pages 40) "${name}: pages come again when the server is back"
}

# The adapter that leads to the server is off for 10 s, as when a cable is pulled. Windows may keep its address or not.
function Test-AdapterOff([string]$name) {
    $adapter = Get-NetAdapter -InterfaceIndex $hostIndex -IncludeHidden
    $length = [int]($hostNetwork -split '/')[1]
    $before = (Get-NetAdapterStatistics -Name $appName).SentBytes
    $adapter | Disable-NetAdapter -Confirm:$false
    Start-Sleep -Seconds 10
    $sent = (Get-NetAdapterStatistics -Name $appName).SentBytes - $before
    Check (-not (Test-Page)) "${name}: no page while the adapter is off"
    $adapter | Enable-NetAdapter -Confirm:$false
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not (Get-NetIPAddress -IPAddress $hostAddress -ErrorAction SilentlyContinue) -and $watch.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 250 }
    if (-not (Get-NetIPAddress -IPAddress $hostAddress -ErrorAction SilentlyContinue)) {
        Note '  the address did not come back by itself'
        $null = New-NetIPAddress -InterfaceIndex $hostIndex -IPAddress $hostAddress -PrefixLength $length -PolicyStore ActiveStore
    }
    Check ($sent -lt 5MB) "${name}: little is sent into the tunnel meanwhile ($([Math]::Round($sent / 1KB)) KB)"
    Check (Test-Pages 40) "${name}: pages come again when the adapter is back"
}

# The server is away for longer than Windows remembers a neighbour and longer than the keys of a connection last, and the
# page must come again without a new connection. link: nothing answers on the server's network. address: only the server is
# gone, and another computer there is a way to everywhere, like the router at home. router: that one also passes packets on.
# Only the server's network goes into the tunnel, as GitHub gives up a machine that is offline for so long.
function Test-LongAway([string]$how, [bool]$killSwitch) {
    # GitHub hears nothing from the machine meanwhile when all traffic goes into the tunnel.
    $seconds = if ($AllTraffic) { 110 } else { 240 }
    $old = @()
    $config = $configs['AmneziaWG']
    $name = "AmneziaWG, server away for $seconds s ($how$(if ($AllTraffic) { ', all traffic' })$(if ($OneGateway) { ', one gateway' })), kill switch $(if ($killSwitch) { 'on' } else { 'off' })"
    Note "Part: $name"
    $network, $length = $hostNetwork -split '/'
    $service = $pages = $null
    $server = $guestAddress
    try {
        if ($how -ne 'link') {
            $first, $last = $guestAddress -split '\.(?=\d+$)'
            $server = 2..250 | ForEach-Object { "$first.$_" } | Where-Object { $_ -ne $guestAddress -and $_ -ne $hostAddress } | Select-Object -First 1
            Invoke-Linux "ip addr add $server/$length dev eth0; sysctl -w net.ipv4.ip_forward=$([int]($how -eq 'router')) > /dev/null"
            $null = New-NetRoute -DestinationPrefix '0.0.0.0/0' -InterfaceIndex $hostIndex -NextHop $guestAddress -RouteMetric $(if ($OneGateway) { 1 } else { 9000 })
            if ($OneGateway) {
                $old = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Where-Object InterfaceIndex -ne $hostIndex | Select-Object InterfaceIndex, NextHop, RouteMetric)
                $old | ForEach-Object { Remove-NetRoute -DestinationPrefix '0.0.0.0/0' -InterfaceIndex $_.InterfaceIndex -Confirm:$false }
            }
        }
        Invoke-Linux "ip route replace $hostAddress/32 dev eth0 src $server"
        $request = New-Activation $config $server $false $killSwitch $false
        $request.allowedIPAddressRanges = @(@{ address = $config.peerIp; range = 32; isIpv6 = $false }, @{ address = $network; range = [int]$length; isIpv6 = $false })
        if ($AllTraffic) { $request.allowedIPAddressRanges = @(@{ address = '0.0.0.0'; range = 0; isIpv6 = $false }, @{ address = '::'; range = 0; isIpv6 = $true }) }
        $request.allowedDnsServers = @((Get-DnsClientServerAddress -AddressFamily IPv4).ServerAddresses | Select-Object -Unique)
        $service = Connect-Service
        Send-Service $service $request
        Check ((Wait-Service $service @('connected', 'disconnected', 'backendFailure', 'activationFailed')).type -eq 'connected') "${name}: the service reports a connection"
        Start-Sleep -Seconds 2
        Check (Test-Pages 20) "${name}: pages come through the tunnel"

        # Somebody goes on using the connection.
        $state = [hashtable]::Synchronized(@{ Stop = $false; Count = 0 })
        $pages = Start-ThreadJob -ArgumentList $state, $config.peerIp, $config.token -ScriptBlock {
            param($state, $ip, $token)
            while (-not $state.Stop) {
                try { if ([string](Invoke-WebRequest "http://$ip/" -TimeoutSec 3 -NoProxy).Content -eq $token) { $state.Count++ } } catch { }
                Start-Sleep -Milliseconds 200
            }
        }
        $before = (Get-NetAdapterStatistics -Name $appName).SentBytes
        if ($how -eq 'link') {
            Invoke-Linux 'touch /root/away; ip link set eth0 down'
            $null = Start-Process wsl.exe -WindowStyle Hidden -ArgumentList '-d', $guestName, '--exec', 'sh', '-c', "`"while [ -e /root/away ]; do ip link set eth0 down; sleep 0.1; done`""
        } else {
            # The program is held as well: it would go on from the guest's other address, and the tunnel follows that.
            Invoke-Linux "killall -STOP peer; ip addr del $server/$length dev eth0"
        }
        Start-Sleep -Seconds 1
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $state.Count = 0
        $lastSeen = ''
        while ($watch.Elapsed.TotalSeconds -lt $seconds) {
            $sent = (Get-NetAdapterStatistics -Name $appName).SentBytes - $before
            $byWindows = @(Find-NetRoute -RemoteIPAddress $server -ErrorAction SilentlyContinue)[1]
            $seen = "Windows would use $(if (-not $byWindows) { 'nothing' } elseif ($byWindows.InterfaceIndex -eq $hostIndex) { "the network adapter, $($byWindows.DestinationPrefix)" } else { "adapter $($byWindows.InterfaceAlias), $($byWindows.DestinationPrefix)" })" +
                "; neighbour $((Get-NetNeighbor -InterfaceIndex $hostIndex -IPAddress $server -ErrorAction SilentlyContinue).State)" +
                "; exact routes $(@(Get-NetRoute -DestinationPrefix "$server/32" -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Protocol)/$($_.RouteMetric)" }) -join ' ')" +
                "; $(@(5, 100, 1000, 5000 | Where-Object { $sent -ge $_ * 1MB }) + 0 | Measure-Object -Maximum | Select-Object -ExpandProperty Maximum) MB or more sent"
            if ($seen -ne $lastSeen) { Note ('  {0,4:n0} s: {1}' -f $watch.Elapsed.TotalSeconds, $seen); $lastSeen = $seen }
            Start-Sleep -Milliseconds 500
        }
        $sent = (Get-NetAdapterStatistics -Name $appName).SentBytes - $before
        $count = $state.Count
        if ($how -eq 'link') { Invoke-Linux "rm /root/away; sleep 0.5; ip link set eth0 up; ip route replace default via $hostAddress" } else { Invoke-Linux "ip addr add $server/$length dev eth0" }
        Invoke-Linux "ip route replace $hostAddress/32 dev eth0 src $server"
        if ($how -ne 'link') { Invoke-Linux 'killall -CONT peer' }
        $watch.Restart()
        while ($state.Count -eq $count -and $watch.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
        Note ('  a page {0:n1} s after the server came back: {1}' -f $watch.Elapsed.TotalSeconds, ($state.Count -gt $count))
        Check ($count -eq 0) "${name}: no page while the server is away ($count)"
        Check ($sent -lt 5MB) "${name}: little is sent into the tunnel meanwhile ($([Math]::Round($sent / 1KB)) KB)"
        Check ($state.Count -gt $count -and $watch.Elapsed.TotalSeconds -lt 40) "${name}: a page comes again when the server is back"
        Check (Test-Pages 10) "${name}: and more after it"
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($pages) { $state.Stop = $true; $pages | Wait-Job -Timeout 10 | Remove-Job -Force }
        if ($service) {
            try { Send-Service $service @{ type = 'deactivate' } } catch { Note "  $($_.Exception.Message)" }
            Check (Wait-TunnelGone) "${name}: disconnecting removes the tunnel"
            $service.Pipe.Dispose()
        }
        if ($how -ne 'link') {
            Remove-NetRoute -DestinationPrefix '0.0.0.0/0' -InterfaceIndex $hostIndex -Confirm:$false -ErrorAction SilentlyContinue
            foreach ($route in $old) { $null = New-NetRoute -DestinationPrefix '0.0.0.0/0' -InterfaceIndex $route.InterfaceIndex -NextHop $route.NextHop -RouteMetric $route.RouteMetric -PolicyStore ActiveStore -ErrorAction SilentlyContinue }
            Invoke-Linux "ip addr del $server/$length dev eth0 2> /dev/null; sysctl -w net.ipv4.ip_forward=0 > /dev/null"
        }
    }
    if ($AllTraffic) { Start-Sleep -Seconds 45 }   # GitHub hears from the machine again
    # Only lines without an address or a key
    $stream = [IO.File]::Open($tunnelLog, 'Open', 'Read', 'ReadWrite,Delete')
    try { $reader = New-Object IO.StreamReader $stream, ([Text.Encoding]::ASCII); $log = $reader.ReadToEnd() } finally { $stream.Dispose() }
    [regex]::Matches($log, '(Binding the|Unable to (bind|read|follow)|A packet of the tunnel|Routine: receive incoming \w+ - stopped)[\x20-\x7e]*').Value |
        Group-Object | ForEach-Object { Note "  tunnel, $($_.Count) times so far: $($_.Name)" }
}

function Test-Internet { try { (Invoke-WebRequest 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 5 -NoProxy).Content -match 'Microsoft Connect Test' } catch { $false } }

function Test-Server([string]$name, [string]$server, [bool]$killSwitch, [string]$protocol = 'AmneziaWG', [switch]$RouteLeft, [switch]$AdapterOff, [switch]$OnlyList) {
    $config = $configs[$protocol]
    $name = "$protocol, $name, kill switch $(if ($killSwitch) { 'on' } else { 'off' })"
    Note "Part: $name"
    $service = $null
    # The guest has two addresses, and has to answer from the one that was asked.
    Invoke-Linux "ip route replace $hostAddress/32 dev eth0 src $server"
    try {
        # As a service that was ended by force leaves it. Windows then reports no change when the service adds its own.
        if ($RouteLeft) { $null = New-NetRoute -DestinationPrefix "$server/32" -InterfaceIndex $hostIndex -NextHop '0.0.0.0' -RouteMetric 24178 -PolicyStore ActiveStore }
        Check ([bool](Get-NetRoute -DestinationPrefix "$server/32" -ErrorAction SilentlyContinue) -eq $RouteLeft) "${name}: before, there is $(if (-not $RouteLeft) { 'no ' })route to the server's address"
        $request = New-Activation $config $server $false $killSwitch $false
        $request.allowedIPAddressRanges = if ($OnlyList) {
            $network, $length = $hostNetwork -split '/'
            @(@{ address = $config.peerIp; range = 32; isIpv6 = $false }, @{ address = $network; range = [int]$length; isIpv6 = $false })
        } else { @(@{ address = '0.0.0.0'; range = 0; isIpv6 = $false }, @{ address = '::'; range = 0; isIpv6 = $true }) }
        $service = Connect-Service
        Send-Service $service $request
        Check ((Wait-Service $service @('connected', 'disconnected', 'backendFailure', 'activationFailed')).type -eq 'connected') "${name}: the service reports a connection"
        Start-Sleep -Seconds 2
        Check (Test-Pages 20) "${name}: pages come through the tunnel"

        Test-Routes $name $server

        if ($protocol -eq 'AmneziaWG' -and -not $OnlyList) {
            # An address that comes while connected, as a new lease brings one. The code behind it does not know the protocol.
            # First IPv6 alone: the change after it is one of IPv4 too.
            $null = New-NetIPAddress -InterfaceIndex $hostIndex -IPAddress 'fd98::1' -PrefixLength 64 -PolicyStore ActiveStore
            Start-Sleep -Seconds 4
            Check (@(Get-NetRoute -InterfaceAlias $appName).DestinationPrefix -contains 'fd98::/64') "${name}: a new IPv6 network goes into the tunnel by itself"
            Remove-NetIPAddress -IPAddress 'fd98::1' -Confirm:$false
            Start-Sleep -Seconds 4
            Check (@(Get-NetRoute -InterfaceAlias $appName).DestinationPrefix -notcontains 'fd98::/64') "${name}: and leaves it again with the address"
            $null = New-NetIPAddress -InterfaceIndex $hostIndex -IPAddress 'fd99::1' -PrefixLength 64 -PolicyStore ActiveStore
            $null = New-NetIPAddress -InterfaceIndex $hostIndex -IPAddress '10.98.0.1' -PrefixLength 24 -PolicyStore ActiveStore
            Start-Sleep -Seconds 4
            Test-Routes "$name, new address" $server
            Check (@(Get-NetRoute -InterfaceAlias $appName).DestinationPrefix -contains '10.98.0.0/24') "${name}: the network of the new address goes into the tunnel"
        }
        Remove-NetNeighbor -InterfaceIndex $hostIndex -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue
        Check (Test-Pages 10) "${name}: pages also come after Windows has forgotten its neighbours"
        if ($AdapterOff) { Test-AdapterOff $name } elseif (-not $RouteLeft) { Test-ServerAway $name $server }
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($service) {
            try { Send-Service $service @{ type = 'deactivate' } } catch { Note "  $($_.Exception.Message)" }
            Check (Wait-TunnelGone) "${name}: disconnecting removes the tunnel"
            $service.Pipe.Dispose()
        }
        Get-NetIPAddress -IPAddress 'fd98::1', 'fd99::1', '10.98.0.1' -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false
    }
    Check (-not (Get-NetRoute -DestinationPrefix "$server/32" -ErrorAction SilentlyContinue)) "${name}: the route to the server is gone"
    $isOnline = $false
    foreach ($i in 1..10) { if (Test-Internet) { $isOnline = $true; break }; Start-Sleep -Seconds 1 }
    Check $isOnline "${name}: the internet works after it"
    Start-Sleep -Seconds 30   # GitHub hears from the machine again
}

# XRay sends by the adapter that has a gateway. As on an ordinary computer that is the only way to the server, so for this
# case the guest takes the place of the gateway.
function Test-XrayServer([bool]$killSwitch, [switch]$Import) {
    $name = "XRay, behind the gateway, kill switch $(if ($killSwitch) { 'on' } else { 'off' })"
    Note "Part: $name"
    $app = $null
    $old = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Select-Object InterfaceIndex, NextHop, RouteMetric)
    Invoke-Linux "ip route replace $hostAddress/32 dev eth0 src $behind"
    try {
        Remove-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -Confirm:$false
        # Stored, as an ordinary computer's is: when the tunnel's driver is installed for the first time, Windows restarts the
        # guest's adapter, and a route that is only in memory is gone after that.
        $null = New-NetRoute -DestinationPrefix '0.0.0.0/0' -InterfaceIndex $hostIndex -NextHop $guestAddress -RouteMetric 1
        if (-not (Test-Path -LiteralPath $settings)) { New-Item -Path $settings -Force | Out-Null }
        New-ItemProperty -LiteralPath $settings -Name 'killSwitchEnabled' -PropertyType String -Value "$killSwitch".ToLowerInvariant() -Force | Out-Null
        Start-Sleep -Seconds 2
        Check (-not (Get-NetRoute -DestinationPrefix "$behind/32" -ErrorAction SilentlyContinue)) "${name}: before, there is no route to the server's address"

        $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
        $start.WorkingDirectory = $InstallRoot
        $(if ($Import) { @('--import', $config.Import) }) + @('--connect', '0') | ForEach-Object { $start.ArgumentList.Add($_) }
        $app = [System.Diagnostics.Process]::Start($start)
        $isConnected = Wait-AppText $app 'Connected' 40
        Check $isConnected "${name}: the app connects"
        if (-not $isConnected) { throw 'the rest needs the connection' }
        if ($Import) { Start-Sleep -Seconds 5 }   # the restart of the guest's adapter, see above
        Check (Test-Pages 20) "${name}: pages come through the tunnel"
        $toServer = @(Get-NetRoute -DestinationPrefix "$behind/32" -ErrorAction SilentlyContinue)
        Note "  routes to exactly the server: $($toServer.Count), by the network adapter: $(@($toServer | Where-Object InterfaceIndex -eq $hostIndex).Count)"
        Check (-not @($toServer | Where-Object InterfaceIndex -ne $hostIndex)) "${name}: no route leads to the server through the tunnel"
        Remove-NetNeighbor -InterfaceIndex $hostIndex -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue
        Check (Test-Pages 10) "${name}: pages also come after Windows has forgotten its neighbours"
        Check (Invoke-AppButton $app 'Connected') "${name}: the button disconnects"
        for ($i = 0; $i -lt 40 -and (Get-Process -Name 'tun2socks' -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 250 }
        Check (-not (Get-Process -Name 'tun2socks' -ErrorAction SilentlyContinue)) "${name}: disconnecting ends the tunnel"
        Check (-not (Test-Page)) "${name}: then no page comes any more"
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        Remove-NetRoute -DestinationPrefix '0.0.0.0/0' -InterfaceIndex $hostIndex -Confirm:$false -ErrorAction SilentlyContinue
        foreach ($route in $old) { $null = New-NetRoute -DestinationPrefix '0.0.0.0/0' -InterfaceIndex $route.InterfaceIndex -NextHop $route.NextHop -RouteMetric $route.RouteMetric -PolicyStore ActiveStore -ErrorAction SilentlyContinue }
        if ($app -and -not $app.HasExited) { $app.Kill(); $app.WaitForExit(5000) | Out-Null }
    }
    $isOnline = $false
    foreach ($i in 1..10) { if (Test-Internet) { $isOnline = $true; break }; Start-Sleep -Seconds 1 }
    Check $isOnline "${name}: the internet works after it"
    Start-Sleep -Seconds 30   # GitHub hears from the machine again
}

try {
    $configs = Start-GuestPeers
    $guestAddress = [regex]::Match("$(Invoke-Linux 'ip -4 -o addr show dev eth0')", 'inet ([\d.]+)').Groups[1].Value
    $found = Find-NetRoute -RemoteIPAddress $guestAddress
    $hostAddress, $hostIndex, $hostNetwork = $found[0].IPAddress, $found[0].InterfaceIndex, $found[1].DestinationPrefix
    Note "  the server is at $guestAddress, Windows beside it at $hostAddress in $hostNetwork"

    if ($Away) {
        foreach ($how in $Away) { foreach ($killSwitch in $true, $false) { Test-LongAway $how $killSwitch } }
    } else {
        Test-Server 'same network' $guestAddress $true
        Test-Server 'same network' $guestAddress $false
        Test-Server 'same network, route left' $guestAddress $true -RouteLeft
        Test-Server 'same network' $guestAddress $true 'WireGuard'
        Test-Server 'same network' $guestAddress $false 'WireGuard'
        Test-Server 'same network, only a list in the tunnel' $guestAddress $false -OnlyList
        Test-Server 'same network, adapter off and on' $guestAddress $true -AdapterOff
        # The range, not the single address: with a route to exactly that address the service would need none of its own.
        $null = New-NetRoute -DestinationPrefix '10.99.0.0/24' -InterfaceIndex $hostIndex -NextHop $guestAddress -PolicyStore ActiveStore
        Test-Server 'behind a gateway' $behind $true
        Test-Server 'behind a gateway' $behind $false
        Test-Server 'behind a gateway' $behind $true 'WireGuard'
        Test-Server 'behind a gateway' $behind $false 'WireGuard'

        Remove-NetRoute -DestinationPrefix '10.99.0.0/24' -InterfaceIndex $hostIndex -Confirm:$false
        $config = Start-GuestXray
        Test-XrayServer $true -Import
        Test-XrayServer $false
    }
} catch {
    Check $false "stopped: $($_.Exception.Message)"
} finally {
    if ($failures.Count) { Get-Process -Name $serviceName -ErrorAction SilentlyContinue | Stop-Process -Force }
    Stop-Guest
}
if ($failures.Count) { Note "RESULT: FAILED ($($failures.Count)): $($failures -join '; ')"; exit 1 }
Note 'RESULT: PASSED'
