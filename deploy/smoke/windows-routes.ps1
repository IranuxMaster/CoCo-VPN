# Data through AmneziaWG from a server that is another computer: a small Linux guest (openvpn-guest/guest.ps1) in which
# tunnel-peer/ runs. The service gets all traffic, as from the app, and connects to the guest's own address, on a network this
# computer is attached to, and to an address behind the guest, which is then the gateway; each with the kill switch on and off.
# Then the server goes away for 45 s and comes back, while Windows stays attached to its network.
# A job of its own runs it, because the machine is offline while the tunnel is up.
# Not covered: the app's window, a way over the real internet, Wi-Fi, IPv6.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory, [string]$InstallRoot = 'C:\CoCo VPN smoke')
$ErrorActionPreference = 'Stop'

$serviceName = 'CoCoVPN-service'
$appName = 'CoCoVPN'
$behind = '10.99.0.1'
$port = 31893

New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$failures = New-Object System.Collections.Generic.List[string]
$clock = [System.Diagnostics.Stopwatch]::StartNew()
function Note([string]$line) { Write-Host ('[{0,6:n1}] {1}' -f $clock.Elapsed.TotalSeconds, $line) }
function Check([bool]$passed, [string]$what) { if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) } }
. (Join-Path $PSScriptRoot 'windows-logs.ps1')
. (Join-Path $PSScriptRoot 'windows-tunnel.ps1')
. (Join-Path $PSScriptRoot 'openvpn-guest/guest.ps1')

function Invoke-Linux([string]$command) { & wsl.exe -d $guestName --exec sh -c $command }

# Starts the server in the guest and returns the client's side of its configuration.
function Start-GuestPeer {
    $exe = Join-Path $env:TEMP 'tunnel-peer-linux'
    $env:GOOS = 'linux'; $env:CGO_ENABLED = '0'
    Push-Location (Join-Path $PSScriptRoot 'tunnel-peer')
    try { & go build -mod=readonly -o $exe . 2>&1 | ForEach-Object { Write-Host $_ } } finally { Pop-Location; $env:GOOS = $env:CGO_ENABLED = '' }
    $path = (& wsl.exe -d $guestName --exec wslpath -a ($exe -replace '\\', '/')).Trim()
    Invoke-Linux "cp '$path' /root/peer && chmod +x /root/peer && ip addr add $behind/32 dev lo"
    $null = Start-Process wsl.exe -WindowStyle Hidden -ArgumentList '-d', $guestName, '--exec', 'sh', '-c', "`"/root/peer -port $port -awg -out /root/client.json 2> /root/peer.log`""
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 500
        $text = Invoke-Linux 'cat /root/client.json 2> /dev/null'
        if ($text) { return $text -join '' | ConvertFrom-Json }
    }
    throw "the server did not start: $(Invoke-Linux 'tail -n 3 /root/peer.log')"
}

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
    Invoke-Linux 'ip link set eth0 down'
    $away = [System.Diagnostics.Stopwatch]::StartNew()
    $pages = 0
    while ($away.Elapsed.TotalSeconds -lt 45) { if (Test-Page) { $pages++ } }
    $sent = (Get-NetAdapterStatistics -Name $appName).SentBytes - $before
    Invoke-Linux "ip link set eth0 up; ip route replace $hostAddress/32 dev eth0 src $server; ip route replace default via $hostAddress"
    Check ($pages -eq 0) "${name}: no page while the server is away"
    Check ($sent -lt 5MB) "${name}: little is sent into the tunnel meanwhile ($([Math]::Round($sent / 1KB)) KB)"
    Check (Test-Pages 40) "${name}: pages come again when the server is back"
}

function Test-Internet { try { (Invoke-WebRequest 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 5 -NoProxy).Content -match 'Microsoft Connect Test' } catch { $false } }

function Test-Server([string]$name, [string]$server, [bool]$killSwitch, [switch]$RouteLeft) {
    $name += ", kill switch $(if ($killSwitch) { 'on' } else { 'off' })"
    Note "Part: $name"
    $service = $null
    # The guest has two addresses, and has to answer from the one that was asked.
    Invoke-Linux "ip route replace $hostAddress/32 dev eth0 src $server"
    try {
        # As a service that was ended by force leaves it. Windows then reports no change when the service adds its own.
        if ($RouteLeft) { $null = New-NetRoute -DestinationPrefix "$server/32" -InterfaceIndex $hostIndex -NextHop '0.0.0.0' -RouteMetric 24178 -PolicyStore ActiveStore }
        Check ([bool](Get-NetRoute -DestinationPrefix "$server/32" -ErrorAction SilentlyContinue) -eq $RouteLeft) "${name}: before, there is $(if (-not $RouteLeft) { 'no ' })route to the server's address"
        $request = New-Activation $config $server $false $killSwitch $false
        $request.allowedIPAddressRanges = @(@{ address = '0.0.0.0'; range = 0; isIpv6 = $false }, @{ address = '::'; range = 0; isIpv6 = $true })
        $service = Connect-Service
        Send-Service $service $request
        Check ((Wait-Service $service @('connected', 'disconnected', 'backendFailure', 'activationFailed')).type -eq 'connected') "${name}: the service reports a connection"
        Start-Sleep -Seconds 2
        Check (Test-Pages 20) "${name}: pages come through the tunnel"

        Test-Routes $name $server

        # An address that comes while connected, as a new lease brings one
        $null = New-NetIPAddress -InterfaceIndex $hostIndex -IPAddress 'fd99::1' -PrefixLength 64 -PolicyStore ActiveStore
        $null = New-NetIPAddress -InterfaceIndex $hostIndex -IPAddress '10.98.0.1' -PrefixLength 24 -PolicyStore ActiveStore
        Start-Sleep -Seconds 4
        Test-Routes "$name, new address" $server
        Check (@(Get-NetRoute -InterfaceAlias $appName).DestinationPrefix -contains '10.98.0.0/24') "${name}: the network of the new address goes into the tunnel"
        Remove-NetNeighbor -InterfaceIndex $hostIndex -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue
        Check (Test-Pages 10) "${name}: pages also come after it, and after Windows has forgotten its neighbours"
        if (-not $RouteLeft) { Test-ServerAway $name $server }
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($service) {
            try { Send-Service $service @{ type = 'deactivate' } } catch { Note "  $($_.Exception.Message)" }
            Check (Wait-TunnelGone) "${name}: disconnecting removes the tunnel"
            $service.Pipe.Dispose()
        }
        Get-NetIPAddress -IPAddress 'fd99::1', '10.98.0.1' -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false
    }
    Check (-not (Get-NetRoute -DestinationPrefix "$server/32" -ErrorAction SilentlyContinue)) "${name}: the route to the server is gone"
    $isOnline = $false
    foreach ($i in 1..10) { if (Test-Internet) { $isOnline = $true; break }; Start-Sleep -Seconds 1 }
    Check $isOnline "${name}: the internet works after it"
    Start-Sleep -Seconds 30   # GitHub hears from the machine again
}

try {
    New-Guest
    $config = Start-GuestPeer
    $guestAddress = [regex]::Match("$(Invoke-Linux 'ip -4 -o addr show dev eth0')", 'inet ([\d.]+)').Groups[1].Value
    $found = Find-NetRoute -RemoteIPAddress $guestAddress
    $hostAddress, $hostIndex, $hostNetwork = $found[0].IPAddress, $found[0].InterfaceIndex, $found[1].DestinationPrefix
    Note "  the server is at $guestAddress, Windows beside it at $hostAddress in $hostNetwork"

    $install = Start-Process -FilePath $InstallerPath -PassThru -RedirectStandardOutput "$OutputDirectory\install.log" -RedirectStandardError "$OutputDirectory\install.err" `
        -ArgumentList @('install', '--root', "`"$InstallRoot`"", '--accept-licenses', '--default-answer', '--confirm-command')
    Check ($install.WaitForExit(600000)) 'the app was installed'
    if ((Get-Service $serviceName).Status -ne 'Running') { Start-Service $serviceName }
    Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Seconds 3

    Test-Server 'same network' $guestAddress $true
    Test-Server 'same network' $guestAddress $false
    Test-Server 'same network, route left' $guestAddress $true -RouteLeft
    # The range, not the single address: with a route to exactly that address the service would need none of its own.
    $null = New-NetRoute -DestinationPrefix '10.99.0.0/24' -InterfaceIndex $hostIndex -NextHop $guestAddress -PolicyStore ActiveStore
    Test-Server 'behind a gateway' $behind $true
    Test-Server 'behind a gateway' $behind $false
} catch {
    Check $false "stopped: $($_.Exception.Message)"
} finally {
    if ($failures.Count) { Get-Process -Name $serviceName -ErrorAction SilentlyContinue | Stop-Process -Force }
    Stop-Guest
}
if ($failures.Count) { Note "RESULT: FAILED ($($failures.Count)): $($failures -join '; ')"; exit 1 }
Note 'RESULT: PASSED'
