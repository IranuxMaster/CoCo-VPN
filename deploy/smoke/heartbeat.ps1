# Temporary, never merged: posts the present part of the smoke test as a status of this commit.
param([string]$OutputDirectory, [int]$ParentId)
$uri = "https://api.github.com/repos/$env:GITHUB_REPOSITORY/statuses/$env:GITHUB_SHA"
$headers = @{ Authorization = "Bearer $env:GH_TOKEN"; Accept = 'application/vnd.github+json' }
$posted = ''
$at = [DateTime]::MinValue
$failed = 0
while (-not (Test-Path -LiteralPath "$OutputDirectory\round.json.done") -and (Get-Process -Id $ParentId -ErrorAction SilentlyContinue)) {
    Start-Sleep -Seconds 2
    try { $last = "$(Get-Content -LiteralPath "$OutputDirectory\smoke.txt" -Tail 1 -Encoding utf8)".Trim() } catch { continue }
    try { $part = (Get-Content -LiteralPath "$OutputDirectory\round.json" -Raw | ConvertFrom-Json).name } catch { $part = '' }
    if (($part -eq $posted -or ([DateTime]::UtcNow - $at).TotalSeconds -lt 4) -and ([DateTime]::UtcNow - $at).TotalSeconds -lt 20) { continue }
    $at = [DateTime]::UtcNow
    $text = "$($at.ToString('HH:mm:ss')) up $([int]([Environment]::TickCount64 / 60000)) min, missed $failed | $part | $last"
    try {
        $null = Invoke-RestMethod -Method Post -Uri $uri -Headers $headers -TimeoutSec 8 -Body (@{ state = 'pending'; context = "part $env:GITHUB_RUN_ID"; description = $text.Substring(0, [Math]::Min(138, $text.Length)) } | ConvertTo-Json)
        $posted = $part
        $failed = 0
    } catch { $failed++ }
}
