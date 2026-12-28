# A small Linux guest (WSL2) on this Windows runner that is an OpenVPN server: guest.sh says what runs in it. It has its
# own kernel, network stack and address, so data has to leave Windows to reach it. The script that loads this file
# provides Note.

$guestName = 'coco-openvpn'
$env:WSL_UTF8 = '1'

# Runs guest.sh in the guest and returns what it prints. This does not use the network, so it works while traffic is blocked.
function Invoke-Guest([string]$command) {
    $output = & wsl.exe -d $guestName --cd $PSScriptRoot --exec sh guest.sh $command
    if ($LASTEXITCODE -ne 0) { throw "the guest's step '$command' failed ($LASTEXITCODE): $($output | Select-Object -Last 5)" }
    return $output
}

# Creates the guest, with nothing running in it yet (windows-guest-setup.ps1 calls it).
function New-Guest {
    # NAT: a network of its own between Windows and the guest. The guest stays when no command runs in it.
    Set-Content -LiteralPath (Join-Path $env:USERPROFILE '.wslconfig') -Encoding ascii -Value @(
        '[wsl2]', 'networkingMode=nat', 'firewall=false', 'dnsTunneling=false', 'localhostForwarding=false', 'vmIdleTimeout=-1', 'memory=2GB')
    & wsl.exe --shutdown

    # The system that client/server_scripts/openvpn/Dockerfile starts from (alpine:3.15), named by its content.
    $digest = 'd078792c4f9122259f14b539315bd92cbd9490ed73e08255a08689122b143108'
    $image = Join-Path $env:TEMP 'alpine.tar.gz'
    $token = (Invoke-RestMethod 'https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/alpine:pull' -MaximumRetryCount 3 -RetryIntervalSec 5).token
    Invoke-WebRequest "https://registry-1.docker.io/v2/library/alpine/blobs/sha256:$digest" -Headers @{ Authorization = "Bearer $token" } `
        -OutFile $image -MaximumRetryCount 3 -RetryIntervalSec 5
    if ((Get-FileHash -LiteralPath $image -Algorithm SHA256).Hash -ne $digest) { throw 'the Alpine download has another hash' }
    & wsl.exe --import $guestName (Join-Path $env:TEMP $guestName) $image --version 2 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "the guest was not created ($LASTEXITCODE)" }
    Note "  the guest runs Linux $(& wsl.exe -d $guestName --exec uname -r)"
}

# Starts the server in the guest and returns its address, the address Windows has beside it, and the text of a client profile.
function Start-Guest {
    Invoke-Guest 'prepare' | ForEach-Object { Note "  guest: $_" }
    $process = Start-Process -FilePath 'wsl.exe' -PassThru -WindowStyle Hidden -RedirectStandardError (Join-Path $env:TEMP 'guest.err') `
        -ArgumentList '-d', $guestName, '--cd', "`"$PSScriptRoot`"", '--exec', 'sh', 'guest.sh', 'serve'
    Start-Sleep -Seconds 3
    if ($process.HasExited) { throw "the guest's server ended: $(Get-Content -LiteralPath (Join-Path $env:TEMP 'guest.err') -Tail 3)" }
    $profileText = (& wsl.exe -d $guestName --exec cat /root/coco/client.ovpn) -join "`n"
    $address = [regex]::Match($profileText, '(?m)^remote (\S+) ').Groups[1].Value
    return [pscustomobject]@{ Address = $address; HostAddress = (Find-NetRoute -RemoteIPAddress $address)[0].IPAddress; Profile = $profileText }
}

# What has arrived in the guest: the lines of target.py, and packets for the web page through the tunnel or directly,
# and web requests from the tunnel to other addresses.
function Get-GuestSeen {
    $lines = @(Invoke-Guest 'seen')
    $packets = @{}
    $lines | Where-Object { $_ -match '^PACKETS (\w+) (\d+)$' } | ForEach-Object { $packets[$Matches[1]] = [long]$Matches[2] }
    return [pscustomobject]@{ Requests = @($lines -notmatch '^PACKETS'); Tunnel = $packets.tunnel; Direct = $packets.direct; Other = $packets.other }
}

function Stop-Guest {
    & wsl.exe --terminate $guestName | Out-Null
    & wsl.exe --unregister $guestName | Out-Null
}
