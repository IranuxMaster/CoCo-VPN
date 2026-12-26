# For windows-repeat.yml: what the first part of windows-smoke.ps1 leaves behind for the later ones, without that part itself.
param([Parameter(Mandatory)] [string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
Set-Content -LiteralPath (Join-Path $OutputDirectory 'smoke.txt') -Value "Repeated parts, $(Get-Date -Format s)" -Encoding utf8
$app = Join-Path $env:ProgramFiles 'CoCo VPN\CoCoVPN.exe'
if (Test-Path -LiteralPath $app) { throw 'CoCo VPN is still installed from the pass before' }
# The settings of the pass before
Remove-Item -LiteralPath 'HKCU:\Software\CoCoVPN' -Recurse -Force -ErrorAction SilentlyContinue
'settingsKeyTag', 'settingsIvTag' | ForEach-Object { cmdkey "/delete:CoCoVPN/$_" | Out-Null }
$peer = Join-Path $env:TEMP 'tunnel-peer.exe'
if (-not (Test-Path -LiteralPath $peer)) {
    Push-Location (Join-Path $PSScriptRoot 'tunnel-peer')
    try { & go build -mod=readonly -o $peer . 2>&1 | ForEach-Object { Write-Host $_ } } finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) { throw 'the test peer was not built' }
}
Set-Content -LiteralPath (Join-Path $env:TEMP 'coco-round-ends.txt') -Value $null
@{ Done = @('app'); Failures = @(); ServiceName = 'CoCoVPN-service'; AppName = 'CoCoVPN'; InstallRoot = 'C:\CoCo VPN smoke'; AppExe = 'C:\CoCo VPN smoke\CoCoVPN.exe'
    EndsSince = [DateTime]::UtcNow.ToString('o'); Beside = $null } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $OutputDirectory 'parts.json') -Encoding utf8
exit 0
