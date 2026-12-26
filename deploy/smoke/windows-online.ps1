# Whether the internet can be reached now, for windows-guard.ps1 and for the breaks in windows-rounds.ps1. The guard fills the
# list once, before anything is blocked: names cannot be looked up while the internet is.
$hosts = Join-Path $env:TEMP 'coco-guard-hosts.txt'

# A connection alone says nothing: XRay's tunnel accepts every one. So the other side must prove its name, too.
function Test-Online {
    foreach ($line in @(Get-Content -LiteralPath $hosts -ErrorAction SilentlyContinue)) {
        $name, $address = $line -split ' '
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            if (-not $client.ConnectAsync($address, 443).Wait(3000)) { continue }
            $secure = New-Object System.Net.Security.SslStream $client.GetStream()
            if ($secure.AuthenticateAsClientAsync($name).Wait(4000) -and $secure.IsAuthenticated) { return $true }
        } catch { } finally { $client.Dispose() }
    }
    return $false
}
