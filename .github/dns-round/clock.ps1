# How long this machine is offline, by a clock of its own: it asks nobody but the internet, and saves each time on a branch as
# soon as the internet is back. It runs beside the round and outlives it.
param([string]$Name, [string]$Directory)
$watch = [Diagnostics.Stopwatch]::StartNew()
function Save([string]$text) {
    $script:count++
    $body = @{ message = 'Temporary: times'; branch = 'claude/measure-records'; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text)) } | ConvertTo-Json
    for ($i = 0; $i -lt 8; $i++) {
        try { $null = Invoke-RestMethod "https://api.github.com/repos/$env:GITHUB_REPOSITORY/contents/$Name-$count.txt" -Method Put -Headers @{ Authorization = "Bearer $env:REPORT_TOKEN" } -Body $body -ContentType 'application/json' -TimeoutSec 8; return } catch { Start-Sleep -Milliseconds (200 + (Get-Random -Maximum 800)) }
    }
}
$count = 0; $lines = @("started $([DateTime]::UtcNow.ToString('HH:mm:ss')), planned: less than 90 s offline at a time"); Save ($lines -join "`n")
# While online, where the round stands; its own notes, encrypted, because the branch is public.
function Save-Progress {
    $from = "$env:TEMP\progress.txt"; $to = "$env:TEMP\progress.pem"
    Set-Content $from (@("now $([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())") + @(foreach ($file in 'times.txt', 'watchdog.txt') { Get-Content "$Directory\$file" -ErrorAction SilentlyContinue | Select-Object -Last 60 }) + @(Get-Process | Where-Object { $_.Name -match 'CoCo|tun2|openvpn|dnstt|asker|wsl' } | ForEach-Object { "$($_.Name) $($_.Id) $($_.Responding)" }))
    & 'C:\Program Files\Git\usr\bin\openssl.exe' cms -encrypt -binary -aes256 -outform PEM -in $from -out $to "$PSScriptRoot\report.pem"
    Save ([IO.File]::ReadAllText($to))
}
$rescued = $false; $saved = 0.0
$last = 0.0; $lastTime = [DateTime]::UtcNow; $isOffline = $false
while ($watch.Elapsed.TotalSeconds -lt 1000) {
    $online = try { (Invoke-WebRequest 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 2 -NoProxy).Content -match 'Microsoft Connect Test' } catch { $false }
    $now = $watch.Elapsed.TotalSeconds
    if (-not $online -and -not $rescued -and $now - $last -gt 88) {
        $rescued = $true; $lines += "after $([int]($now - $last)) s offline the clock ends everything"
        foreach ($name in 'CoCoVPN', 'CoCoVPN-service', 'tun2socks', 'dnstt-client', 'openvpn') { & taskkill.exe /F /IM "$name.exe" 2>&1 | Out-Null }
    }
    if ($online -and -not $isOffline -and $now - $saved -gt 12) { Save-Progress; $saved = $watch.Elapsed.TotalSeconds }
    if ($online) {
        if ($isOffline) {
            $lines += "offline from $($lastTime.ToString('HH:mm:ss')) to $([DateTime]::UtcNow.ToString('HH:mm:ss')): $([int]($now - $last)) s"
            Save ($lines -join "`n"); $isOffline = $false
        }
        $last = $now; $lastTime = [DateTime]::UtcNow
    } elseif ($now - $last -gt 6) { $isOffline = $true }
    Start-Sleep -Milliseconds 700
}
