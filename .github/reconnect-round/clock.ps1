# How long this machine is offline, by a clock of its own: it asks nobody but the internet, and saves each time on a branch as
# soon as the internet is back. It runs beside the round and outlives it.
param([string]$Name)
$watch = [Diagnostics.Stopwatch]::StartNew()
function Save([string]$text) {
    $script:count++
    $body = @{ message = 'Temporary: times'; branch = 'claude/measure-records'; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text)) } | ConvertTo-Json
    for ($i = 0; $i -lt 8; $i++) {
        try { $null = Invoke-RestMethod "https://api.github.com/repos/$env:GITHUB_REPOSITORY/contents/$Name-$count.txt" -Method Put -Headers @{ Authorization = "Bearer $env:REPORT_TOKEN" } -Body $body -ContentType 'application/json' -TimeoutSec 8; return } catch { Start-Sleep -Milliseconds (200 + (Get-Random -Maximum 800)) }
    }
}
$count = 0; $lines = @("started $([DateTime]::UtcNow.ToString('HH:mm:ss')), planned: less than 90 s offline at a time"); Save ($lines -join "`n")
$last = 0.0; $lastTime = [DateTime]::UtcNow; $isOffline = $false
while ($watch.Elapsed.TotalSeconds -lt 1000) {
    $online = try { (Invoke-WebRequest 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 2 -NoProxy).Content -match 'Microsoft Connect Test' } catch { $false }
    $now = $watch.Elapsed.TotalSeconds
    if ($online) {
        if ($isOffline) {
            $lines += "offline from $($lastTime.ToString('HH:mm:ss')) to $([DateTime]::UtcNow.ToString('HH:mm:ss')): $([int]($now - $last)) s"
            Save ($lines -join "`n"); $isOffline = $false
        }
        $last = $now; $lastTime = [DateTime]::UtcNow
    } elseif ($now - $last -gt 6) { $isOffline = $true }
    Start-Sleep -Milliseconds 700
}
