# No CoCo here: the machine is offline and online for the same times as in the rounds. Does GitHub keep it?
param([int]$Copy)
$log = "$env:TEMP\all.txt"
function Mark([string]$line) { Add-Content -LiteralPath $log -Value "$([DateTime]::UtcNow.ToString('HH:mm:ss')) $line" }
function Test-Online { try { (Invoke-WebRequest 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 3 -NoProxy).Content -match 'Microsoft Connect Test' } catch { $false } }
function Set-Block([string]$action) { Set-NetFirewallProfile -All -Enabled True -DefaultOutboundAction $action }
function Step([string]$name, [int]$seconds) {
    $watch = [Diagnostics.Stopwatch]::StartNew(); $yes = 0; $no = 0
    while ($watch.Elapsed.TotalSeconds -lt $seconds) { if (Test-Online) { $yes++ } else { $no++ }; Start-Sleep -Seconds 2 }
    Mark "$name for $([int]$watch.Elapsed.TotalSeconds) s: online $yes times, offline $no times"
}
# Whatever happens, the internet comes back.
$rescue = Start-Process pwsh -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile', '-Command', '"Start-Sleep -Seconds 280; Set-NetFirewallProfile -All -DefaultOutboundAction Allow"'
# Every rule that lets a program out goes, so that the block holds for all.
Get-NetFirewallRule -Direction Outbound -Action Allow -Enabled True | Disable-NetFirewallRule
try {
    Step 'before' 60
    Set-Block Block; Step 'first block' 100
    Set-Block Allow; Step 'break' 45
    Set-Block Block; Step 'second block' 30
} catch { Mark "error: $($_.Exception.Message)" } finally { Set-Block Allow }
Step 'after' 20
Get-ChildItem 'C:\actions-runner', "$env:RUNNER_TEMP\..\..\_diag", 'C:\ProgramData\GitHub' -Recurse -Filter '*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 3 | ForEach-Object { Mark "## $($_.Name)"; Get-Content -LiteralPath $_.FullName -Tail 60 | Select-String 'error|fail|timeout|renew|heartbeat' | ForEach-Object { Mark "$_".Substring(0, [Math]::Min(200, "$_".Length)) } }
Compress-Archive -LiteralPath $log -DestinationPath "$env:TEMP\all.zip" -Force
& 'C:\Program Files\Git\usr\bin\openssl.exe' cms -encrypt -binary -aes256 -outform PEM -in "$env:TEMP\all.zip" -out "$env:TEMP\all.pem" "$PSScriptRoot\report.pem"
$body = @{ message = 'Temporary: an encrypted report'; branch = 'claude/measure-records'; content = [Convert]::ToBase64String([IO.File]::ReadAllBytes("$env:TEMP\all.pem")) } | ConvertTo-Json
for ($i = 0; $i -lt 40; $i++) {
    try { $null = Invoke-RestMethod "https://api.github.com/repos/$env:GITHUB_REPOSITORY/contents/none-$Copy-$env:GITHUB_RUN_ID.pem" -Method Put -Headers @{ Authorization = "Bearer $env:REPORT_TOKEN" } -Body $body -ContentType 'application/json' -TimeoutSec 20; break } catch { Start-Sleep -Seconds (3 + (Get-Random -Maximum 5)) }
}
Write-Host 'measured'
