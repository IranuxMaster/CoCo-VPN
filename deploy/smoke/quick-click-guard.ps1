# Runs one part of the measuring run in a process of its own. When that part takes too long, or the machine has been
# offline for too long, it ends the part, says what was in the way and repairs the network, so that the report arrives.
param([string]$InstallerPath, [string]$OutputDirectory, [string]$Part, [string]$KillSwitch, [int]$OfflineSeconds = 150, [int]$TotalSeconds = 780)
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$report = Join-Path $OutputDirectory 'measure.txt'
$dns = Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object { $_.ServerAddresses }
function Test-Online {
    try { return [string](Invoke-WebRequest -Uri 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 4 -NoProxy).Content -eq 'Microsoft Connect Test' } catch { return $false }
}
Write-Host "online before: $(Test-Online)"
$child = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -NoNewWindow -ArgumentList @('-NoProfile', '-File', "`"$PSScriptRoot\quick-click-measure.ps1`"",
    '-InstallerPath', "`"$InstallerPath`"", '-OutputDirectory', "`"$OutputDirectory`"", '-Part', $Part, '-KillSwitch', $KillSwitch)
$null = $child.Handle
$watch = [System.Diagnostics.Stopwatch]::StartNew(); $online = 0; $longest = 0; $ended = ''
while (-not $child.WaitForExit(2000)) {
    if (Test-Online) { $online = $watch.Elapsed.TotalSeconds }
    $offline = $watch.Elapsed.TotalSeconds - $online
    $longest = [Math]::Max($longest, $offline)
    if ($offline -gt $OfflineSeconds) { $ended = "offline for more than $OfflineSeconds s"; break }
    if ($watch.Elapsed.TotalSeconds -gt $TotalSeconds) { $ended = "not finished in $TotalSeconds s"; break }
}
if ($ended) { Stop-Process -Id $child.Id -Force -ErrorAction SilentlyContinue }
$state = @("ended early: $(if ($ended) { $ended } else { 'no' }); longest time offline: $([int]$longest) s; after $([int]$watch.Elapsed.TotalSeconds) s")
$state += "processes: $((Get-Process -Name 'CoCoVPN*', 'tun2socks', 'openvpn', 'xray*' -ErrorAction SilentlyContinue | ForEach-Object Name) -join ', ')"
$state += "adapters up: $((Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object Status -eq 'Up' | ForEach-Object Name) -join ', ')"
$state += "routes through the tunnel: $(@(Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object NextHop -eq '10.33.0.2').Count)"
$state += "DNS servers changed on: $(($dns | Where-Object { ((Get-DnsClientServerAddress -InterfaceIndex $_.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses -join ',') -ne ($_.ServerAddresses -join ',') } | ForEach-Object InterfaceAlias) -join ', ')"
$state += "online as it is: $(Test-Online)"
function Repair([string]$step, [scriptblock]$action) { if (-not (Test-Online)) { & $action; Start-Sleep -Seconds 3; $script:state += "after ${step}: online $(Test-Online)" } }
Repair 'ending the app' { Get-Process -Name 'CoCoVPN' -ErrorAction SilentlyContinue | Stop-Process -Force }
Repair 'ending tun2socks' { Get-Process -Name 'tun2socks' -ErrorAction SilentlyContinue | Stop-Process -Force }
Repair 'ending the service' { Get-Process -Name 'CoCoVPN-service' -ErrorAction SilentlyContinue | Stop-Process -Force }
Repair 'removing the routes' { Get-NetRoute -AddressFamily IPv4 | Where-Object NextHop -eq '10.33.0.2' | Remove-NetRoute -Confirm:$false }
Repair 'setting the DNS servers' { $dns | ForEach-Object { Set-DnsClientServerAddress -InterfaceIndex $_.InterfaceIndex -ServerAddresses $_.ServerAddresses -ErrorAction SilentlyContinue } }
Get-Process -Name 'xray', 'xray-target', 'tunnel-peer', 'CoCoVPN' -ErrorAction SilentlyContinue | Stop-Process -Force
Write-Host '===== report ====='
Get-Content -LiteralPath $report -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ }
Write-Host '===== machine ====='
$state | ForEach-Object { Write-Host $_ }
if ($ended -or $child.ExitCode -ne 0) { exit 1 }
