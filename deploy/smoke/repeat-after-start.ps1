# For repeat-prepare.ps1: runs when the machine has started again by itself.
$status = Get-Content -LiteralPath 'C:\repeat\status.json' -Raw | ConvertFrom-Json
$numbers = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41 } -MaxEvents 1 -ErrorAction SilentlyContinue |
    ForEach-Object { $_.Properties | Select-Object -First 5 | ForEach-Object { '{0:x}' -f $_.Value } }) -join ' '
$body = @{ state = 'success'; context = $status.name; description = "started again: $numbers $(Get-Date -AsUTC -Format 'HH:mm:ss')" } | ConvertTo-Json
for ($i = 0; $i -lt 60; $i++) {
    try { $null = Invoke-RestMethod -Method Post -Uri $status.url -Body $body -Headers @{ Authorization = "Bearer $($status.token)"; Accept = 'application/vnd.github+json' } -TimeoutSec 20; break }
    catch { Start-Sleep -Seconds 10 }
}
