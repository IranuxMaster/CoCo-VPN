# The VPN part of windows-smoke.ps1, which loads this file and provides Note and Check.
# It asks the installed background service for a tunnel, with the same message the app sends
# (client/mozilla/localsocketcontroller.cpp), to a throwaway peer on this machine (tunnel-peer/), and fetches a page
# through it. Three rounds: WireGuard, AmneziaWG, and a peer the tunnel must refuse.
# Not covered: the app's own buttons, a remote server, the kill switch (off here, or the runner loses its network),
# split tunnelling and a default route through the tunnel.

$tunnelPipePrefix = 'ProtectedPrefix\Administrators\AmneziaWG\'
$tunnelServiceFilter = "Name LIKE 'AmneziaWGTunnel%'"

# Sends one request to the tunnel's own control pipe and returns the reply ('' when the pipe cannot be used).
function Invoke-TunnelPipe([string]$tunnelName, [string]$request) {
    $pipe = New-Object System.IO.Pipes.NamedPipeClientStream '.', ($tunnelPipePrefix + $tunnelName), 'InOut'
    try {
        $pipe.Connect(3000)
        $bytes = [Text.Encoding]::ASCII.GetBytes($request)
        $pipe.Write($bytes, 0, $bytes.Length)
        $pipe.Flush()
        $reader = New-Object System.IO.StreamReader $pipe
        $lines = @()
        while ($line = $reader.ReadLine()) { $lines += $line }
        return ($lines -join "`n")
    } catch {
        Note "  control pipe of '$tunnelName': $($_.Exception.Message)"
        return ''
    } finally {
        $pipe.Dispose()
    }
}

# Fetches the peer's page through the tunnel; returns the body, or '' after $seconds.
function Get-TunnelPage([string]$ip, [int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        try { return [string](Invoke-WebRequest -Uri "http://$ip/" -TimeoutSec 5 -NoProxy).Content } catch { $last = $_.Exception.Message; Start-Sleep -Seconds 1 }
    }
    Note "  no page through the tunnel: $last"
    return ''
}

function ConvertTo-Hex([string]$base64) { [Convert]::ToHexString([Convert]::FromBase64String($base64)).ToLowerInvariant() }

function Test-Tunnel([string]$name, [string]$peerExe, [string]$localIp, [int]$port, [bool]$awg, [bool]$refused) {
    Note "Tunnel round: $name"
    $configPath = Join-Path $env:TEMP "tunnel-peer-$port.json"
    Remove-Item -LiteralPath $configPath -ErrorAction SilentlyContinue
    $peerArguments = @('-port', $port, '-out', "`"$configPath`"")
    if ($awg) { $peerArguments += '-awg' }
    $peer = Start-Process -FilePath $peerExe -ArgumentList $peerArguments -PassThru -NoNewWindow `
        -RedirectStandardOutput (Join-Path $OutputDirectory "peer-$port.out.log") -RedirectStandardError (Join-Path $OutputDirectory "peer-$port.err.log")
    $daemon = $null
    try {
        for ($i = 0; $i -lt 20 -and -not (Test-Path -LiteralPath $configPath); $i++) { Start-Sleep -Milliseconds 500 }
        $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json

        $request = [ordered]@{
            type                   = 'activate'
            privateKey             = $config.clientPrivateKey
            deviceIpv4Address      = $config.clientIp
            deviceIpv6Address      = 'fd58:baa6:dead::1'
            serverPublicKey        = $config.peerPublicKey
            # The tunnel accepts only a 32-byte key, so this one makes it refuse the peer.
            serverPskKey           = if ($refused) { [Convert]::ToBase64String([byte[]](1..16)) } else { $config.presharedKey }
            serverIpv4AddrIn       = $localIp
            deviceMTU              = '1280'
            serverPort             = $config.port
            serverIpv4Gateway      = $localIp
            persistentKeepalive    = '25'
            primaryDnsServer       = '1.1.1.1'
            secondaryDnsServer     = '1.0.0.1'
            allowedIPAddressRanges = @(@{ address = $config.peerIp; range = 32; isIpv6 = $false })
            excludedAddresses      = @($localIp)
            vpnDisabledApps        = @()
            allowedDnsServers      = @()
            killSwitchOption       = 'false'
        }
        foreach ($parameter in $config.awg.PSObject.Properties) { $request[$parameter.Name] = $parameter.Value }

        $daemon = New-Object System.IO.Pipes.NamedPipeClientStream '.', 'amneziavpn', 'InOut', 'Asynchronous'
        $daemon.Connect(10000)
        $bytes = [Text.Encoding]::UTF8.GetBytes(($request | ConvertTo-Json -Compress -Depth 5) + "`n")
        $daemon.Write($bytes, 0, $bytes.Length)
        $daemon.Flush()

        # The service answers 'connected' after a handshake, or 'disconnected' / 'backendFailure'.
        $reader = New-Object System.IO.StreamReader $daemon
        $deadline = (Get-Date).AddSeconds(45)
        $answer = 'nothing in 45 s'
        $pending = $null
        while ((Get-Date) -lt $deadline) {
            if ($null -eq $pending) { $pending = $reader.ReadLineAsync() }
            if (-not $pending.Wait(1000)) { continue }
            if ($null -eq $pending.Result) { $answer = 'pipe closed'; break }
            $type = ($pending.Result | ConvertFrom-Json).type
            $pending = $null
            if ($type -in 'connected', 'disconnected', 'backendFailure') { $answer = $type; break }
        }
        Note "  the service answered: $answer"

        if ($refused) {
            Check ($answer -eq 'disconnected') "${name}: the service reports that the connection failed"
            $services = @(Get-CimInstance Win32_Service -Filter $tunnelServiceFilter)
            Check ($services.Count -eq 0) "${name}: no tunnel service is left behind"
            return
        }

        # The control pipe is named after the tunnel, and so is the network adapter: the peer must have arrived there.
        $adapter = Get-NetAdapter -IncludeHidden | Where-Object { $_.InterfaceDescription -match 'WireGuard|Wintun|Amnezia|Userspace' -and $_.Status -eq 'Up' } | Select-Object -First 1
        $tunnelName = if ($adapter) { $adapter.Name } else { '' }
        Note "  tunnel adapter: '$tunnelName' ($($adapter.InterfaceDescription))"
        if (-not $adapter) { Get-NetAdapter -IncludeHidden | Where-Object Status -eq 'Up' | ForEach-Object { Note "  adapter up: '$($_.Name)' ($($_.InterfaceDescription))" } }
        [IO.Directory]::GetFiles('\\.\pipe\') | Where-Object { $_ -match 'AmneziaWG' } | ForEach-Object { Note "  pipe: $_" }
        $hasPeer = $false
        if ($tunnelName) {
            $hasPeer = (Invoke-TunnelPipe $tunnelName "get=1`n`n") -match "public_key=$(ConvertTo-Hex $config.peerPublicKey)"
        }
        Check $hasPeer "${name}: the app's service gave the server to the tunnel '$tunnelName'"
        Check ($answer -eq 'connected') "${name}: the service reports a connection"
        $page = if ($answer -eq 'connected') { Get-TunnelPage $config.peerIp 20 } else { '' }
        Check ($page -eq $config.token) "${name}: a page was fetched through the tunnel"

        if (-not $hasPeer -and $tunnelName) {
            # Tells a fault in the app from a fault in this test: does the tunnel work when given the server directly?
            $reply = Invoke-TunnelPipe $tunnelName ("set=1`npublic_key=$(ConvertTo-Hex $config.peerPublicKey)`npreshared_key=$(ConvertTo-Hex $config.presharedKey)`n" +
                "endpoint=${localIp}:$($config.port)`nreplace_allowed_ips=true`nallowed_ip=$($config.peerIp)/32`n`n")
            Note "  DIAGNOSIS server given to the tunnel by this script: reply '$reply', page fetched: $((Get-TunnelPage $config.peerIp 20) -eq $config.token)"
        }

        $bytes = [Text.Encoding]::UTF8.GetBytes("{`"type`":`"deactivate`"}`n")
        $daemon.Write($bytes, 0, $bytes.Length)
        $daemon.Flush()
        for ($i = 0; $i -lt 20 -and @(Get-CimInstance Win32_Service -Filter $tunnelServiceFilter).Count -gt 0; $i++) { Start-Sleep -Milliseconds 500 }
        Check (@(Get-CimInstance Win32_Service -Filter $tunnelServiceFilter).Count -eq 0) "${name}: disconnecting removes the tunnel"
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($daemon) { $daemon.Dispose() }
        if (-not $peer.HasExited) { $peer.Kill() }
        Remove-Item -LiteralPath $configPath -ErrorAction SilentlyContinue
    }
}

function Test-AllTunnels {
    $peerExe = Join-Path $env:TEMP 'tunnel-peer.exe'
    Push-Location (Join-Path $PSScriptRoot 'tunnel-peer')
    try { & go build -mod=readonly -o $peerExe . 2>&1 | ForEach-Object { Write-Host $_ } } finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) { Check $false 'the test peer was built'; return }

    $localIp = (Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway } | Select-Object -First 1).IPv4Address.IPAddress | Select-Object -First 1
    Note "  peer address: $localIp"
    $rule = New-NetFirewallRule -DisplayName 'CoCo VPN smoke test peer' -Direction Inbound -Protocol UDP -LocalPort '51877-51879' -Action Allow
    try {
        Test-Tunnel 'WireGuard' $peerExe $localIp 51877 $false $false
        Test-Tunnel 'refused server' $peerExe $localIp 51878 $false $true
        # After the refused round on purpose: a tunnel left behind by it would be reused here, with the wrong key.
        Test-Tunnel 'AmneziaWG' $peerExe $localIp 51879 $true $false
    } finally {
        $rule | Remove-NetFirewallRule
    }
}
