# For windows-repeat.yml: what the first part of windows-smoke.ps1 leaves behind for the later ones, without that part itself.
param([Parameter(Mandatory)] [string]$OutputDirectory, [ValidateSet('', 'A', 'B', 'C', 'D', 'E')] [string]$Settings = '')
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
# When the machine starts again by itself, a job does not go on. Then a task writes the numbers with which Windows recorded the
# end, as a status of the commit.
$folder = 'C:\repeat'
if ($env:STATUS_TOKEN -and -not (Test-Path -LiteralPath $folder)) {
    New-Item -ItemType Directory -Path $folder | Out-Null
    $null = & icacls.exe $folder /inheritance:r /grant '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F'
    @{ token = $env:STATUS_TOKEN; url = $env:STATUS_URL; name = $env:STATUS_NAME } | ConvertTo-Json | Set-Content -LiteralPath "$folder\status.json" -Encoding utf8
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'repeat-after-start.ps1') -Destination $folder
    $control = 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl'
    Set-ItemProperty -LiteralPath $control -Name 'AutoReboot' -Value 1
    Set-ItemProperty -LiteralPath $control -Name 'CrashDumpEnabled' -Value 3
    $action = New-ScheduledTaskAction -Execute (Get-Process -Id $PID).Path -Argument "-NoProfile -ExecutionPolicy Bypass -File $folder\repeat-after-start.ps1"
    $null = Register-ScheduledTask -TaskName 'repeat after start' -Action $action -Trigger (New-ScheduledTaskTrigger -AtStartup) -User 'SYSTEM' -RunLevel Highest
}
$done = @('app')
if ($Settings) {
    # Only the last part runs. A: the settings that the parts before leave. B: the usual ones. C: the usual ones beside AmneziaVPN's service.
    # D: those of A, installing again and uninstalling while connected (repeat-connected.ps1). E: the same with those of B.
    $done += 'beside', 'beside-app', 'upgrade'
    $conf = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
    $null = New-Item -Path $conf -Force
    if ($Settings -eq 'C' -and -not (Get-Service -Name 'AmneziaVPN-service' -ErrorAction SilentlyContinue)) {
        # Never started: CoCo only sees that the service is there.
        $null = New-Service -Name 'AmneziaVPN-service' -BinaryPathName "$env:SystemRoot\System32\svchost.exe" -StartupType Disabled
    }
    if ($Settings -in 'A', 'D') {
        $json = '[{"appName":"curl.exe","appPath":"C:/Windows/System32/curl.exe","packageName":""}]'
        $stored = "@Variant($([char]0)$([char]0)$([char]0)$([char]0x90)$([char]0)$([char]0)$([char]0)$([char]$json.Length)$json)"
        $null = New-ItemProperty -LiteralPath $conf -Name 'ExceptApps' -PropertyType Binary -Value ([Text.Encoding]::Unicode.GetBytes($stored)) -Force
        $null = New-ItemProperty -LiteralPath $conf -Name 'appsRouteMode' -PropertyType DWord -Value 2 -Force
        $null = New-ItemProperty -LiteralPath $conf -Name 'appsSplitTunnelingEnabled' -PropertyType String -Value 'true' -Force
    }
}
Set-Content -LiteralPath (Join-Path $env:TEMP 'coco-round-ends.txt') -Value $null
@{ Done = $done; Failures = @(); ServiceName = 'CoCoVPN-service'; AppName = 'CoCoVPN'; InstallRoot = 'C:\CoCo VPN smoke'; AppExe = 'C:\CoCo VPN smoke\CoCoVPN.exe'
    EndsSince = [DateTime]::UtcNow.ToString('o'); Beside = $null } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $OutputDirectory 'parts.json') -Encoding utf8
exit 0
