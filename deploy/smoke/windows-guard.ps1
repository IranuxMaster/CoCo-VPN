# The guard of windows-smoke.ps1 and windows-network.ps1 (see windows-rounds.ps1). Without -Finish it runs beside the test.
# With -Finish it runs once after the test: when the test did not come to its end, it does the same work then, and it prints
# the record. The record is public: no address, id or key, and of the logs only what the filter below lets through.
param([Parameter(Mandatory)] [string]$OutputDirectory, [int]$ParentId, [int]$SecondsOffline = 240, [switch]$Finish, [switch]$Look)
# One question without an answer must not keep the others, or the end of the connection, from their turn.
$ErrorActionPreference = 'Continue'
$serviceName = 'CoCoVPN-service'
$adapterTask = 'CoCo VPN network test adapter' # of windows-network.ps1
$appName = 'CoCoVPN'
$roundFile = Join-Path $OutputDirectory 'round.json'
$record = Join-Path $OutputDirectory 'guard.txt'
$clock = [System.Diagnostics.Stopwatch]::StartNew()
. (Join-Path $PSScriptRoot 'windows-online.ps1')

function Hide([string]$text) {
    $text = $text -replace '\b\d{1,3}(\.\d{1,3}){3}\b', '<ip>' -replace '(?i)\b[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\b', '<id>' -replace '(?i)\b([0-9a-f]{0,4}:){3,7}[0-9a-f]{0,4}\b', '<ip>'
    $text = $text -replace '(?i)(?<!\w)[0-9a-f:]*::[0-9a-f:]*(?!\w)', '<ip>' -replace '(?i)\b([a-z0-9-]+\.)+(?!(exe|dll|sys|log|cpp|ps1|h)\b)[a-z]{2,}\b', '<name>'
    return $text -replace '[A-Za-z0-9+/\\_=-]{24,}', '<long>'
}

function Write-Record([string]$line) {
    $line = "[$((Get-Date).ToUniversalTime().ToString('HH:mm:ss'))] $(Hide $line)"
    for ($i = 0; $i -lt 20; $i++) { try { Add-Content -LiteralPath $record -Value $line -Encoding utf8 -ErrorAction Stop; return } catch { Start-Sleep -Milliseconds 100 } }
}

# Runs a Windows program with a limit. Its output goes nowhere, so nothing can wait for it or print it. The answer is the
# exit code.
function Invoke-Limited([string]$program, [string]$arguments, [int]$seconds) {
    $start = New-Object System.Diagnostics.ProcessStartInfo $program, $arguments
    $start.UseShellExecute = $true
    $start.WindowStyle = 'Hidden'
    try {
        $process = [System.Diagnostics.Process]::Start($start)
        if ($process.WaitForExit($seconds * 1000)) { return $process.ExitCode }
        $process.Kill($true)
        return 'no end'
    } catch { return 'no start' }
}

# A connection alone says nothing: XRay's tunnel accepts every one. So the other side must prove its name, too.
function Read-Shared([string]$path) {
    $stream = New-Object System.IO.FileStream $path, 'Open', 'Read', 'ReadWrite, Delete'
    $reader = New-Object System.IO.StreamReader $stream
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function Get-OurProcesses {
    Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessName -in $appName, $serviceName -or ($_.ProcessName -in 'openvpn', 'tun2socks', 'dnstt-client' -and "$($_.Path)" -like '*\CoCo*')
    }
}

# How things stand. In a process of its own with a limit, because any of these questions may hang; the lines before that
# one are kept. The pipe comes last: a visitor who leaves can change what the service does.
function Write-State {
    Write-Record "the computer has been running for $([int]([Environment]::TickCount64 / 60000)) min"
    foreach ($process in Get-OurProcesses) {
        Write-Record "$($process.ProcessName) $($process.Id) runs, since $($process.StartTime.ToUniversalTime().ToString('HH:mm:ss'))"
        if ($process.ProcessName -eq $appName) { Write-Record "  its window answers: $($process.Responding)" }
    }
    $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
    Write-Record "the service is: $(if ($service) { $service.Status } else { 'not installed' })"
    foreach ($adapter in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) { Write-Record "adapter '$($adapter.Name)': $($adapter.OperationalStatus)" }
    $routes = @(& route.exe print -4)
    Write-Record "routes: $(@($routes -match '^\s+0\.0\.0\.0\s+0\.0\.0\.0\s').Count) for everything, $(@($routes -match '^\s+(0|128)\.0\.0\.0\s+128\.0\.0\.0\s').Count) for one half"
    Write-Record "the internet can be reached: $(Test-Online)"
    $lookup = [System.Net.Dns]::GetHostAddressesAsync('github.com')
    Write-Record "names can be looked up: $(try { $lookup.Wait(5000) } catch { $false })"

    $logs = [ordered]@{ app = Join-Path $env:APPDATA 'CoCoVPN\CoCoVPN\log'; service = Join-Path $env:ProgramData 'CoCoVPN\log' }
    foreach ($log in $logs.GetEnumerator()) {
        $file = Get-ChildItem -LiteralPath $log.Value -Recurse -File -Filter '*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
        if (-not $file) { Write-Record "the $($log.Key) has no log"; continue }
        Write-Record "the end of the log of the $($log.Key), last written $($file.LastWriteTimeUtc.ToString('HH:mm:ss')):"
        # Only lines with a time, so none out of the middle of a configuration, no line about keys or addresses, and of the
        # others only the beginning.
        (Read-Shared $file.FullName) -split "`r?`n" | Where-Object { $_ -match '^\W{0,2}\d{4}-\d\d-\d\d|\[\d{4}-\d\d-\d\d' -and $_ -notmatch '[{}<>]|":|key|cert|pass|secret|token|endpoint|host|vpn://|vless' } | Select-Object -Last 40 |
            ForEach-Object { $line = Hide $_; Write-Record "  | $($line.Substring(0, [Math]::Min(160, $line.Length)))" }
    }

    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bitmap = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
    [System.Drawing.Graphics]::FromImage($bitmap).CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
    $bitmap.Save((Join-Path $OutputDirectory "guard-$([DateTime]::UtcNow.ToString('HHmmss')).jpg"), [System.Drawing.Imaging.ImageFormat]::Jpeg)

    $pipe = New-Object System.IO.Pipes.NamedPipeClientStream '.', 'cocovpn', 'InOut', 'Asynchronous'
    try {
        $pipe.Connect(2000)
        $bytes = [Text.Encoding]::ASCII.GetBytes('{"type":"status"}' + "`n")
        $null = $pipe.WriteAsync($bytes, 0, $bytes.Length).Wait(2000)
        $answer = (New-Object System.IO.StreamReader $pipe).ReadLineAsync()
        Write-Record "the service answers on its pipe: $($answer.Wait(5000) -and "$($answer.Result)".Contains('status'))"
    } catch { Write-Record "the service answers on its pipe: False ($($_.Exception.GetBaseException().GetType().Name))" }
}

# The filters of the kill switch belong to the service's process and go with it.
function Write-FilterCount([string]$when) {
    $file = Join-Path $env:TEMP 'coco-guard-filters.xml'
    $code = Invoke-Limited 'netsh.exe' "wfp show filters file=`"$file`" verbose=off" 25
    $count = 'not known'
    if (Test-Path -LiteralPath $file) {
        $count = [regex]::Matches((Read-Shared $file), '(?i)<subLayerKey>\{?c78056ff-2bc1-4211-aadd-7f358def202d|<subLayerKey>\{?60090787-cca1-4937-aace-51256ef481f3').Count
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
    Write-Record "filters of the kill switch ${when}: $count (netsh: $code)"
}

# XRay's tunnel sends IPv6 to nowhere with routes that outlive the service.
function Get-Ipv6Routes {
    $file = Join-Path $env:TEMP 'coco-guard-routes.txt'
    Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    $null = Invoke-Limited 'cmd.exe' "/c route.exe print -6 > `"$file`"" 10
    if (Test-Path -LiteralPath $file) { [regex]::Matches((Read-Shared $file), '(?m)^\s*(\d+)\s+\d+\s+(fc00::/7|2000::/4|3000::/4)\s') }
}

function Clear-Ipv6Routes {
    $routes = @(Get-Ipv6Routes)
    if ($routes.Count -eq 0) { Write-Record 'IPv6 is not held back by routes'; return }
    foreach ($route in $routes) { $null = Invoke-Limited 'netsh.exe' "interface ipv6 delete route $($route.Groups[2].Value) interface=$($route.Groups[1].Value)" 10 }
    Write-Record "routes that hold IPv6 back: $($routes.Count), after removing them: $(@(Get-Ipv6Routes).Count)"
}

# The app first: it would ask the service for the block again. The service is killed and not stopped, because it may hang,
# and Windows must not start it again.
function Stop-Connection {
    $ends = Join-Path $env:TEMP 'coco-round-ends.txt'
    if (Test-Path -LiteralPath $ends) { try { Add-Content -LiteralPath $ends -Value "$(Get-Date -Format o)|60" } catch { } }
    Get-Process -Name $appName -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Kill() } catch { Write-Record "the app could not be ended: $($_.Exception.Message)" } }
    if (Get-Service -Name $serviceName -ErrorAction SilentlyContinue) {
        Write-Record "the service is switched off: $(Invoke-Limited 'sc.exe' "config $serviceName start= disabled" 5), $(Invoke-Limited 'sc.exe' "failure $serviceName reset= 0 actions= `"`"" 5)"
    }
    for ($i = 0; $i -lt 10; $i++) {
        $left = @(Get-OurProcesses)
        if ($left.Count -eq 0 -and $i -gt 3) { break }
        foreach ($process in $left) { try { $process.Kill() } catch { $null = Invoke-Limited 'taskkill.exe' "/F /T /PID $($process.Id)" 5 } }
        Start-Sleep -Seconds 1
    }
    Write-Record "programs left: $(@(Get-OurProcesses).Count)"
    Clear-Ipv6Routes
    $online = Test-Online
    Write-Record "the internet can be reached after that: $online"
    if (-not $online -and (Test-Path -LiteralPath (Join-Path $OutputDirectory 'network.txt'))) {
        # That test switches the adapter of the computer off; its task switches it on.
        Write-Record "the network adapter is switched on: $(Invoke-Limited 'schtasks.exe' "/run /tn `"$adapterTask`"" 10)"
        for ($i = 0; $i -lt 10 -and -not (Test-Online); $i++) { Start-Sleep -Seconds 2 }
        $online = Test-Online
        Write-Record "the internet can be reached after that: $online"
    }
    if (-not $online) {
        # Never the route or the adapter of the computer itself.
        Write-Record "routes for one half removed: $(Invoke-Limited 'route.exe' 'delete 0.0.0.0 mask 128.0.0.0' 5), $(Invoke-Limited 'route.exe' 'delete 128.0.0.0 mask 128.0.0.0' 5)"
        $null = Invoke-Limited 'ipconfig.exe' '/flushdns' 5
        Write-Record "the internet can be reached after that: $(Test-Online)"
    }
    if (-not (Test-Online)) {
        Write-Record "the split tunnel driver is stopped: $(Invoke-Limited 'sc.exe' 'stop CoCoVPNSplitTunnel' 10)"
        for ($i = 0; $i -lt 12 -and -not (Test-Online); $i++) { Start-Sleep -Seconds 5 }
        Write-Record "the internet can be reached after that: $(Test-Online)"
    }
    Write-FilterCount 'afterwards'
}

function Invoke-Rescue([string]$reason) {
    Write-Record "the guard steps in: $reason"
    try { Get-ChildItem -Path (Join-Path $OutputDirectory '*') -Include 'smoke.txt', 'network.txt' | ForEach-Object { Read-Shared $_.FullName } | ForEach-Object { $_ -split "`r?`n" } | Where-Object { $_ } | Select-Object -Last 6 | ForEach-Object { Write-Record "  last line: $_" } } catch { }
    Write-FilterCount 'before'
    $look = Invoke-Limited (Get-Process -Id $PID).Path "-NoProfile -File `"$PSCommandPath`" -OutputDirectory `"$OutputDirectory`" -Look" 40
    Write-Record "looking around ended with: $look"
    Stop-Connection
}

# Why the test was cut off, in the words of GitHub's program on this machine: its reports about the job, and the end of it.
function Show-RunnerLog {
    $program = (Get-Process -Name 'Runner.Listener' -ErrorAction SilentlyContinue | Select-Object -First 1).Path
    if (-not $program) { Write-Host "no log of GitHub's program"; return }
    $file = Get-ChildItem -Path (Join-Path (Split-Path (Split-Path $program)) '_diag\Runner_*.log') -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
    if (-not $file) { Write-Host "no log of GitHub's program"; return }
    Write-Host "the reports about the job in the log of GitHub's program:"
    (Read-Shared $file.FullName) -split "`r?`n" | Where-Object { $_ -match 'JobDispatcher\]' -and $_ -match 'renew|cancel|lock' -and $_ -notmatch '[{}<>]|":|://|key|cert|pass|secret|token|bearer|authoriz|session' } |
        Select-Object -Last 40 | ForEach-Object { $line = (Hide $_) -replace '\d{5,}', '<number>'; Write-Host "  | $($line.Substring(0, [Math]::Min(200, $line.Length)))" }
}

if ($Look) {
    Write-State
    $Error | Select-Object -First 5 | ForEach-Object { Write-Record "no answer: $($_.Exception.Message)" }
    exit 0
}

if ($Finish) {
    # First what is there already, in case the rest takes too long. The guard beside the test may be at work just now.
    $printed = @(Get-Content -LiteralPath $record -ErrorAction SilentlyContinue)
    $printed | Write-Host
    $guard = if (Test-Path -LiteralPath "$roundFile.guard") { Get-Process -Id ([int](Get-Content -LiteralPath "$roundFile.guard")) -ErrorAction SilentlyContinue }
    $isGuard = $guard -and $guard.ProcessName -eq 'pwsh' -and $guard.StartTime -lt (Get-Item -LiteralPath "$roundFile.guard").LastWriteTime
    if ($isGuard -and -not $guard.WaitForExit(180000)) { $guard.Kill($true) }
    $isCutOff = (Test-Path -LiteralPath $OutputDirectory) -and -not (Test-Path -LiteralPath "$roundFile.done")
    if ($isCutOff -and -not ((Test-Path -LiteralPath $record) -and (Test-Online))) { Invoke-Rescue 'the test did not come to its end' }
    if (-not (Test-Path -LiteralPath $record)) { Write-Host 'The guard did not have to step in.'; exit 0 }
    Get-Content -LiteralPath $record | Select-Object -Skip $printed.Count | Write-Host
    Show-RunnerLog
    foreach ($picture in Get-ChildItem -LiteralPath $OutputDirectory -Filter 'guard-*.jpg') {
        Write-Host "PICTURE-BEGIN $($picture.Name)"
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($picture.FullName)) -split '(.{4000})' | Where-Object { $_ } | Write-Host
        Write-Host "PICTURE-END $($picture.Name)"
    }
    exit 1
}

Remove-Item -LiteralPath $hosts -Force -ErrorAction SilentlyContinue
for ($i = 0; $i -lt 15 -and -not (Test-Path -LiteralPath $hosts); $i++) {
    foreach ($name in 'github.com', 'api.github.com') {
        try { [System.Net.Dns]::GetHostAddresses($name) | Where-Object AddressFamily -eq 'InterNetwork' | Select-Object -First 1 | ForEach-Object { Add-Content -LiteralPath $hosts -Value "$name $($_.IPAddressToString)" } } catch { Start-Sleep -Seconds 1 }
    }
}
# Without an address it could not tell whether the computer is online; the test then says that nobody is watching.
if (-not (Test-Path -LiteralPath $hosts)) { exit 1 }
Set-Content -LiteralPath "$roundFile.guard" -Value $PID
$round = $null
$handled = 0
$seen = $null
$rescued = 0.0
$since = 0.0
$longest = 0
$online = $clock.Elapsed.TotalSeconds
while (-not (Test-Path -LiteralPath "$roundFile.done")) {
    Start-Sleep -Seconds 2
    try {
        $now = Read-Shared $roundFile | ConvertFrom-Json
        if ($now -and $now.number -ne $round.number) { $round = $now; $since = $clock.Elapsed.TotalSeconds }
    } catch { } # being replaced, or not there yet
    # The test may see the internet for a moment that is too short to be met here.
    $mark = (Get-Item -LiteralPath "$roundFile.online" -ErrorAction SilentlyContinue).LastWriteTimeUtc
    if ($mark -ne $seen -or (Test-Online)) { $seen = $mark; $online = $clock.Elapsed.TotalSeconds }
    $isAlone = $null -eq (Get-Process -Id $ParentId -ErrorAction SilentlyContinue)
    $seconds = [int]($clock.Elapsed.TotalSeconds - $since)
    $offline = [int]($clock.Elapsed.TotalSeconds - $online)
    if ($offline -gt $longest) { $longest = $offline; Set-Content -LiteralPath "$roundFile.offline" -Value $longest -ErrorAction SilentlyContinue }
    if ($handled -and $round.number -eq $handled -and $clock.Elapsed.TotalSeconds - $rescued -gt 180) {
        # The connection is gone and the test still waits, so for something else. The step after it prints the record.
        Write-Record 'the test did not go on by itself and is ended'
        Stop-Process -Id $ParentId -Force
        # What it had started would keep the output of its step open.
        Get-Process -Name 'go', 'compile', 'link', 'tunnel-peer', 'xray', 'xray-target', 'allow-program' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        break
    }
    $reason = if ($isAlone) { 'the test is gone' }
        elseif ($round -and $round.number -ne $handled -and $seconds -gt $round.seconds) { "$seconds s in this part" }
        elseif ($round -and $round.number -ne $handled -and $offline -gt $SecondsOffline) { "$offline s offline" }
    if (-not $reason) { continue }
    if ((Test-Path -LiteralPath "$roundFile.done")) { break }
    Invoke-Rescue "$($round.name): $reason"
    if ($isAlone) { break }
    $handled = $round.number
    $rescued = $online = $clock.Elapsed.TotalSeconds
}
