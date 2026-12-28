# For measuring only: an AmneziaWG connection for all traffic to a server in a small Linux guest, which has an address of
# its own. Once at the guest's address, on a network this computer is attached to, and once at an address behind it.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory, [string]$InstallRoot = 'C:\CoCo VPN smoke')
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$clock = [System.Diagnostics.Stopwatch]::StartNew()
$failures = New-Object System.Collections.Generic.List[string]
$appName = 'CoCoVPN'
$serviceName = 'CoCoVPN-service'
$guestName = 'coco-routes'
$behind = '10.99.0.1'
$port = 31893
function Note([string]$line) { Write-Host ('[{0,6:n1}] {1}' -f $clock.Elapsed.TotalSeconds, $line) }
function Check([bool]$passed, [string]$what) { Note "$(if ($passed) { 'PASS' } else { 'FAIL' }) $what" }
. (Join-Path $PSScriptRoot 'windows-logs.ps1')
. (Join-Path $PSScriptRoot 'windows-tunnel.ps1')

function Guest([string]$command) { & wsl.exe -d $guestName --exec sh -c $command }

function Start-RouteGuest {
    $env:WSL_UTF8 = '1'
    Set-Content -LiteralPath (Join-Path $env:USERPROFILE '.wslconfig') -Encoding ascii -Value @(
        '[wsl2]', 'networkingMode=nat', 'firewall=false', 'dnsTunneling=false', 'localhostForwarding=false', 'vmIdleTimeout=-1', 'memory=2GB')
    & wsl.exe --shutdown
    $digest = 'd078792c4f9122259f14b539315bd92cbd9490ed73e08255a08689122b143108'
    $image = Join-Path $env:TEMP 'alpine.tar.gz'
    $token = (Invoke-RestMethod 'https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/alpine:pull' -MaximumRetryCount 3 -RetryIntervalSec 5).token
    Invoke-WebRequest "https://registry-1.docker.io/v2/library/alpine/blobs/sha256:$digest" -Headers @{ Authorization = "Bearer $token" } -OutFile $image -MaximumRetryCount 3 -RetryIntervalSec 5
    if ((Get-FileHash -LiteralPath $image -Algorithm SHA256).Hash -ne $digest) { throw 'the Alpine download has another hash' }
    & wsl.exe --import $guestName (Join-Path $env:TEMP $guestName) $image --version 2 | Out-Null
    $env:GOOS = 'linux'; $env:CGO_ENABLED = '0'
    Push-Location (Join-Path $PSScriptRoot 'tunnel-peer')
    try { & go build -mod=readonly -o (Join-Path $env:TEMP 'tunnel-peer-linux') . 2>&1 | ForEach-Object { Write-Host $_ } } finally { Pop-Location; $env:GOOS = ''; $env:CGO_ENABLED = '' }
    $temp = (& wsl.exe -d $guestName --exec wslpath -a ($env:TEMP -replace '\\', '/')).Trim()
    Guest "cp '$temp/tunnel-peer-linux' /root/peer && chmod +x /root/peer && ip addr add $behind/32 dev lo && ip -4 -o addr" | ForEach-Object { Note "  guest: $_" }
    $script:peer = Start-Process wsl.exe -PassThru -WindowStyle Hidden -ArgumentList '-d', $guestName, '--exec', 'sh', '-c', "`"/root/peer -port $port -awg -out /root/client.json 2> /root/peer.log`""
    Start-Sleep -Seconds 4
    $config = (Guest 'cat /root/client.json') -join '' | ConvertFrom-Json
    $address = ((Guest "ip -4 -o addr show dev eth0") -split '\s+' | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+/' } | Select-Object -First 1) -replace '/.*'
    return [pscustomobject]@{ Address = $address; Config = $config }
}

function Get-Page { try { [string](Invoke-WebRequest "http://$($guest.Config.peerIp)/" -TimeoutSec 4 -NoProxy).Content -eq $guest.Config.token } catch { $false } }

# The tunnel's own numbers, never its keys
function Show-Numbers([string]$when) {
    $alias = (Get-NetAdapter -IncludeHidden | Where-Object { $_.InterfaceDescription -match 'WireGuard|Wintun|Amnezia|Userspace' -and $_.Status -eq 'Up' } | Select-Object -First 1).Name
    if (-not $alias) { Note '  no tunnel adapter'; return }
    $script:alias = $alias
    $tunnel = (Invoke-TunnelPipe $alias "get=1`n`n") -split "`n" | Where-Object { $_ -match '^(tx_bytes|rx_bytes|last_handshake_time_sec|endpoint|listen_port|errno)=' }
    $udp = (Guest "grep ^Udp: /proc/net/snmp | tail -1") -split ' '
    $adapter = Get-NetAdapterStatistics -Name $alias
    Note "  ${when}: $($tunnel -join ' ') | guest UDP in $($udp[1]) out $($udp[4]) | adapter in $($adapter.ReceivedBytes) out $($adapter.SentBytes)"
}

function Show-Routes([string]$server) {
    Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.DestinationPrefix -notmatch '^(127|224|255)\.' } | Sort-Object InterfaceAlias, DestinationPrefix |
        ForEach-Object { Note "    route $($_.DestinationPrefix) by $($_.NextHop) on '$($_.InterfaceAlias)' metric $($_.RouteMetric)+$($_.InterfaceMetric) $($_.Protocol)" }
    Find-NetRoute -RemoteIPAddress $server -ErrorAction SilentlyContinue | ForEach-Object { Note "    Windows chooses: $($_.IPAddress)$($_.DestinationPrefix) $($_.NextHop) '$($_.InterfaceAlias)'" }
    Get-NetNeighbor -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -in $server, $guest.Address } | ForEach-Object { Note "    neighbour $($_.IPAddress) on '$($_.InterfaceAlias)' $($_.State)" }
}

# Does it still work later, and after Windows has forgotten where its neighbours are?
function Test-Later([string]$name, [string]$server) {
    $pages = foreach ($i in 1..10) { Get-Page; Start-Sleep -Seconds 1 }
    Note "  RESULT ${name}: later $($pages -join ' ')"
    Remove-NetNeighbor -InterfaceIndex $hostIndex -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue
    $pages = foreach ($i in 1..6) { Get-Page; Start-Sleep -Milliseconds 700 }
    Note "  RESULT ${name}: neighbours forgotten $($pages -join ' ')"
    # The server is away for a while and comes back.
    Guest 'ip link set eth0 down' ; Start-Sleep -Seconds 12
    Show-Numbers 'server away'
    Guest "ip link set eth0 up; ip addr show dev eth0 | grep -q 'inet ' || ip addr add $($guest.Address)/20 dev eth0; ip route replace $hostAddress/32 dev eth0 src $source"
    $pages = foreach ($i in 1..12) { Get-Page; Start-Sleep -Milliseconds 700 }
    Note "  RESULT ${name}: server away and back $($pages -join ' ')"
    Show-Numbers 'at the end'
}

function Measure-Connection([string]$name, [string]$server, [bool]$killSwitch, [bool]$routeBefore) {
    Note "== $name"
    $service = $null
    $extra = $null
    try {
        if ($routeBefore) { $extra = New-NetRoute -DestinationPrefix "$server/32" -InterfaceIndex $hostIndex -NextHop '0.0.0.0' -PolicyStore ActiveStore }
        # Behind the gateway the server has to answer from the address it was asked at.
        $source = if ($server -eq $behind) { $behind } else { $guest.Address }
        Guest "ip route replace $hostAddress/32 dev eth0 src $source; ip route get $hostAddress" | ForEach-Object { Note "  guest: $_" }
        $service = Connect-Service
        $request = New-Activation $guest.Config $server $false $killSwitch $false
        $request.allowedIPAddressRanges = @(@{ address = '0.0.0.0'; range = 0; isIpv6 = $false }, @{ address = '::'; range = 0; isIpv6 = $true })
        $since = Get-Date
        Send-Service $service $request
        $answer = Wait-Service $service @('connected', 'disconnected', 'backendFailure', 'activationFailed') 30
        Note "  '$($answer.type)' after $([int]((Get-Date) - $since).TotalMilliseconds) ms"
        $pages = foreach ($i in 1..6) { Get-Page; Start-Sleep -Milliseconds 700 }
        Note "  RESULT ${name}: pages $($pages -join ' ')"
        Show-Numbers 'after the pages'
        Show-Routes $server
        if ($pages[-1]) { Test-Later $name $server; return }
        if (-not $script:alias) { return }
        # Each kind of copy goes, one after the other, until a page comes.
        $copies = @(Get-NetRoute -InterfaceAlias $alias -AddressFamily IPv4 | Where-Object { $_.DestinationPrefix -notmatch '^(127|224|255)\.' -and $_.DestinationPrefix -notin '0.0.0.0/0', "$($guest.Config.clientIp)/32" })
        $kinds = [ordered]@{
            'the own address'    = { $_.DestinationPrefix -eq "$hostAddress/32" }
            'the broadcast'      = { $_.DestinationPrefix -match '\.255/32$' }
            'the server''s network' = { $_.DestinationPrefix -eq $hostNetwork }
            'the rest'           = { $true }
        }
        foreach ($kind in $kinds.Keys) {
            $copies | Where-Object $kinds[$kind] | ForEach-Object { Remove-NetRoute -InputObject $_ -Confirm:$false -ErrorAction SilentlyContinue }
            $isBack = $false
            foreach ($i in 1..3) { if (Get-Page) { $isBack = $true; break } }
            Note "  RESULT ${name}: without ${kind}: page $isBack"
            Show-Numbers "without $kind"
            if ($isBack) { Test-Later "$name, without $kind" $server; break }
        }
    } catch { Note "  ERROR $($_.Exception.Message)" } finally {
        if ($service) { try { Send-Service $service @{ type = 'deactivate' } } catch { }; $null = Wait-TunnelGone; $service.Pipe.Dispose() }
        if ($extra) { $extra | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue }
        Note "  after: the server's own route is left: $([bool](Get-NetRoute -DestinationPrefix "$server/32" -ErrorAction SilentlyContinue))"
        (Guest 'grep -v "Junk\|decoder\|encryption\|sequential\|encoder" /root/peer.log | tail -12') | ForEach-Object { Note "    peer: $_" }
        Guest ': > /root/peer.log'
        Start-Sleep -Seconds 25
    }
}

$guest = Start-RouteGuest
$found = Find-NetRoute -RemoteIPAddress $guest.Address
$hostAddress = $found[0].IPAddress
$hostIndex = $found[0].InterfaceIndex
$hostNetwork = $found[1].DestinationPrefix
Note "the server is at $($guest.Address), Windows beside it at $hostAddress, network $hostNetwork"
$null = New-NetRoute -DestinationPrefix '10.99.0.0/24' -InterfaceIndex $hostIndex -NextHop $guest.Address -PolicyStore ActiveStore
$install = Start-Process -FilePath $InstallerPath -PassThru -ArgumentList @('install', '--root', "`"$InstallRoot`"", '--accept-licenses', '--default-answer', '--confirm-command')
if (-not $install.WaitForExit(600000)) { throw 'no installation' }
if ((Get-Service $serviceName).Status -ne 'Running') { Start-Service $serviceName }
Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 3


# With the copies of the computer's own addresses gone: what does the tunnel send while the server is away?
function Measure-Away([string]$name, [string]$server, [bool]$killSwitch, [bool]$withoutNetwork) {
    Note "== $name"
    Guest "ip route replace $hostAddress/32 dev eth0 src $server"
    $service = Connect-Service
    $request = New-Activation $guest.Config $server $false $killSwitch $false
    $request.allowedIPAddressRanges = @(@{ address = '0.0.0.0'; range = 0; isIpv6 = $false }, @{ address = '::'; range = 0; isIpv6 = $true })
    Send-Service $service $request
    $null = Wait-Service $service @('connected', 'disconnected', 'backendFailure', 'activationFailed') 15
    Start-Sleep -Seconds 1
    $own = @(Get-NetIPAddress -AddressFamily IPv4).IPAddress | ForEach-Object { "$_/32" }
    Get-NetRoute -InterfaceAlias $appName -AddressFamily IPv4 | Where-Object { ($_.DestinationPrefix -in $own -and $_.DestinationPrefix -ne "$($guest.Config.clientIp)/32") -or ($withoutNetwork -and $_.DestinationPrefix -eq $hostNetwork) } | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
    $pages = foreach ($i in 1..6) { Get-Page; Start-Sleep -Milliseconds 500 }
    Note "  RESULT ${name}: pages $($pages -join ' ')"
    Show-Numbers 'before'
    Guest 'ip link set eth0 down'
    foreach ($i in 1..6) {
        $until = (Get-Date).AddSeconds(9); while ((Get-Date) -lt $until) { $null = Get-Page }
        Note "  away $($i * 9) s: adapter out $((Get-NetAdapterStatistics -Name $appName).SentBytes)"
        Get-NetNeighbor -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -in $server, $guest.Address } | ForEach-Object { Note "    neighbour $($_.IPAddress) on '$($_.InterfaceAlias)' $($_.State)" }
    }
    Show-Numbers 'away'
    Get-NetRoute -DestinationPrefix "$server/32" -ErrorAction SilentlyContinue | ForEach-Object { Note "    server route on '$($_.InterfaceAlias)'" }
    Guest "ip link set eth0 up; ip route replace $hostAddress/32 dev eth0 src $server"
    $watch = [Diagnostics.Stopwatch]::StartNew(); $back = $false
    while ($watch.Elapsed.TotalSeconds -lt 40) { if (Get-Page) { $back = $true; break } }
    Note "  RESULT ${name}: page back $back after $([int]$watch.Elapsed.TotalSeconds) s"
    Show-Numbers 'end'
    Send-Service $service @{ type = 'deactivate' }; $null = Wait-TunnelGone; $service.Pipe.Dispose()
    Start-Sleep -Seconds 40
}
Measure-Away 'gateway, kill switch' $behind $true $false
Measure-Away 'same network, kill switch' $guest.Address $true $false
Measure-Away 'gateway, network not copied' $behind $true $true
Measure-Away 'gateway' $behind $false $false
