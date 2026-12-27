# For measuring only. The OpenVPN round without the kill switch runs in a process of its own, and each station of it is a
# step of the job, because GitHub keeps the start of every step also when a machine is lost.
# -Start starts what the machine's number stands for: the round, only its Linux guest, or the guest and
# at once the installer without a connection; -Until waits for a line of its report;
# -Finish shows the report and says whether everything ended as it should.
param([switch]$Start, [int]$Copy, [switch]$Round, [switch]$Rescue, [string]$Until, [switch]$Finish, [int]$Minutes = 3)
$ErrorActionPreference = 'Stop'
$directory = Join-Path $env:RUNNER_TEMP 'openvpn'
$report = Join-Path $directory 'openvpn.txt'
$ended = Join-Path $directory 'ended.txt'
$output = Join-Path $directory 'output.txt'
$rescued = Join-Path $directory 'rescued.txt'
$arm = @('installer', 'round', 'guest')[$Copy % 3]
$shell = (Get-Process -Id $PID).Path

# Does not disturb the round, which writes to these files.
function Read-File([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    $stream = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite, Delete')
    try { return [IO.StreamReader]::new($stream).ReadToEnd() } finally { $stream.Dispose() }
}

function Start-Own([string]$arguments, [string]$log) {
    $process = Start-Process $shell -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile', '-Command', "`"& '$PSCommandPath' $arguments *> '$log'`""
    Write-Host "$(Get-Date -Format HH:mm:ss) $arguments, process $($process.Id)"
}

if ($Start) {
    $null = New-Item -ItemType Directory -Force $directory
    Write-Host (Get-FileHash (Get-ChildItem installer -Recurse -Filter 'CoCoVPN_*_windows_x64.exe')[0].FullName).Hash.ToLowerInvariant()
    Start-Own '-Rescue' (Join-Path $directory 'rescue.log')
    Start-Own "-Round -Copy $Copy" $output
    Write-Host "this machine: $arm"
}

if ($Round) {
    try {
        if ($arm -ne 'round') {
            function Note([string]$line) { Write-Host $line; Add-Content -LiteralPath $report -Value $line -Encoding utf8 }
            . (Join-Path $PSScriptRoot 'openvpn-guest/guest.ps1')
            $null = Start-Guest
            Note '  the server is at its address'
            if ($arm -eq 'installer') {
                $installer = (Get-ChildItem installer -Recurse -Filter 'CoCoVPN_*_windows_x64.exe')[0].FullName
                $install = Start-Process -FilePath $installer -PassThru -RedirectStandardOutput "$directory\install.log" -RedirectStandardError "$directory\install.err" `
                    -ArgumentList @('install', '--root', '"C:\CoCo VPN smoke"', '--accept-licenses', '--default-answer', '--confirm-command')
                Note "$(if ($install.WaitForExit(600000)) { 'PASS' } else { 'FAIL' }) the app was installed"
            }
            Start-Sleep 20
            Note '  a pause of 20 s before the installation'
            Start-Sleep 140
            Stop-Guest
            Note "RESULT: $arm, ended"
        } else {
            $installer = (Get-ChildItem installer -Recurse -Filter 'CoCoVPN_*_windows_x64.exe')[0].FullName
            & (Join-Path $PSScriptRoot 'windows-openvpn.ps1') -InstallerPath $installer -OutputDirectory $directory -Without 'kill switch'
        }
    } finally { Set-Content -LiteralPath $ended -Value 'ended' }
}

# A machine without the internet looks to GitHub like a lost one. After 150 s without it this ends everything that could
# hold it back; when the job then goes on, the machine was not lost.
if ($Rescue) {
    $since = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        Start-Sleep 3
        $client = [System.Net.Sockets.TcpClient]::new()
        try { if ($client.ConnectAsync('1.1.1.1', 443).Wait(2000)) { $since.Restart() } } catch { } finally { $client.Dispose() }
        if ($since.Elapsed.TotalSeconds -gt 150) {
            Add-Content -LiteralPath $rescued -Value "$(Get-Date -Format HH:mm:ss) no internet for 150 s"
            Get-NetRoute -AddressFamily IPv4 | Out-String | Add-Content -LiteralPath $rescued
            Get-Process -Name 'CoCoVPN', 'CoCoVPN-service', 'openvpn' -ErrorAction SilentlyContinue | Stop-Process -Force
            Get-NetAdapter -IncludeHidden | Where-Object InterfaceDescription -match 'TAP' | Disable-NetAdapter -Confirm:$false
            $since.Restart()
        }
    }
}

if ($Until) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalMinutes -lt $Minutes) {
        $line = (Read-File $report) -split "`r?`n" | Where-Object { $_.Contains($Until) } | Select-Object -First 1
        if ($line) { Write-Host "$(Get-Date -Format HH:mm:ss) $line"; exit 0 }
        # A round that has ended writes nothing more; the last step says how it went.
        if (Test-Path -LiteralPath $ended) { Write-Host 'the round has ended'; exit 0 }
        Start-Sleep -Milliseconds 500
    }
    throw "no '$Until' within $Minutes minutes"
}

if ($Finish) {
    Write-Host (Read-File $output)
    Get-CimInstance Win32_SystemDriver | Where-Object Name -match 'CoCo|SplitTunnel|tap|wintun' | ForEach-Object { Write-Host "  driver $($_.Name): $($_.State)" }
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2; StartTime = (Get-Date).AddMinutes(-20) } -ErrorAction SilentlyContinue |
        ForEach-Object { Write-Host "  event: $($_.TimeCreated.ToString('HH:mm:ss')) $($_.ProviderName) $($_.Id)" }
    if (Test-Path -LiteralPath $rescued) { Write-Host (Read-File $rescued); throw 'the machine had no internet for 150 s' }
    if (Get-CimInstance Win32_SystemDriver -Filter "Name = 'CoCoVPNSplitTunnel'") { throw 'the split tunnel driver is there' }
    $result = "$((Read-File $report) -split "`r?`n" | Where-Object { $_ -match 'RESULT' })"
    # What the round finds without the kill switch: the internet and the server answer past the tunnel.
    $isExpected = if ($arm -eq 'installer') { $result -and (Read-File $report).Contains('PASS the app was installed') } elseif ($arm -eq 'guest') { $result } else { $result -match 'connected: no answer from a web page on the internet' -and $result -notmatch 'stopped:' }
    if (-not $isExpected) { throw 'the round did not end as it should' }
    Write-Host 'ENDED AS IT SHOULD'
}
