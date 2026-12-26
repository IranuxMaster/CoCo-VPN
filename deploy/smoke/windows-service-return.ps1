# Part of windows-tunnel.ps1: the background service is ended by force while the app is connected, and what happens until
# everything is in its place again. The service's own rules go with its process, so the time before it is back is only
# measured (KI-33). From the block on, nothing may reach the internet.

# How Windows is set to start the service again.
function Show-ServiceRestarts {
    & sc.exe qfailure $serviceName | Where-Object { $_ -match 'RESET_PERIOD|FAILURE_ACTIONS|Delay' } | ForEach-Object { Note "  set: $($_.Trim())" }
}

# Ends the service's own process, not the one of a tunnel, and waits until the service runs again.
function Restart-ServiceProcess {
    $old = [int](Get-CimInstance Win32_Service -Filter "Name = '$serviceName'").ProcessId
    $since = (Get-Date).AddSeconds(-1)
    Add-RoundEnd
    Stop-Process -Id $old -Force
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $isHelped = $false
    do {
        Start-Sleep -Milliseconds 100
        # Windows does it after 2 s, so this is only for the rest of the round.
        if ($watch.Elapsed.TotalSeconds -gt 20) { $isHelped = $true; Start-Service -Name $serviceName -ErrorAction SilentlyContinue }
        $now = Get-CimInstance Win32_Service -Filter "Name = '$serviceName'"
        $isBack = $now.State -eq 'Running' -and [int]$now.ProcessId -notin 0, $old
    } while ($watch.Elapsed.TotalSeconds -lt 40 -and -not $isBack)
    $seconds = [Math]::Round($watch.Elapsed.TotalSeconds, 1)
    if (-not $isBack -or $isHelped) { Show-ServiceRestarts }
    Note "  the service runs again after $seconds s"
    # Event 7031 says how often this has happened, and what Windows does about it.
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; Id = 7031, 7034; StartTime = $since } -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'CoCo' } | ForEach-Object { Note "  Windows' record, event $($_.Id): $($_.Message -replace '\s+', ' ')" }
    Check ($isBack -and -not $isHelped) "Windows started the service again by itself ($seconds s)"
}

# When the service that runs now has set the block, by its own log (UTC), and how long that took since its process began.
# The app has to be connected to it before anything can be written, so its first line says nothing about that time.
function Get-ServiceBlock([int]$seconds = 0) {
    $process = [int](Get-CimInstance Win32_Service -Filter "Name = '$serviceName'").ProcessId
    $began = (Get-CimInstance Win32_Process -Filter "ProcessId = $process").CreationDate.ToUniversalTime()
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        foreach ($match in [regex]::Matches(((Read-Logs 'service' | ForEach-Object Text) -join "`n"), '\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3})Z\][^\n]*All traffic is blocked')) {
            $at = [DateTime]::SpecifyKind([DateTime]::ParseExact($match.Groups[1].Value, 'yyyy-MM-dd HH:mm:ss.fff', [cultureinfo]::InvariantCulture), 'Utc')
            if ($at -ge $began) { return [pscustomobject]@{ At = $at; Seconds = [Math]::Round(($at - $began).TotalSeconds, 1) } }
        }
        Start-Sleep -Milliseconds 250
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    return $null
}

function Test-ServiceBlockTime([string]$case, $block) {
    Note "  MEASURE seconds from the start of the new service to the block: $(if ($block) { $block.Seconds } else { 'no block' })"
    Check ($block -and $block.Seconds -le 5) "${case}: the block came within 5 s of the start of the new service"
}

# Ends the service and then follows, for $seconds after its return, when the program of the old tunnel ended and when the
# internet answered. $getAnswers gives the counts of probes that run already, one for each. With the kill switch on,
# AfterBlock has the answers later than a second after the block; one that was on its way before it may still arrive.
function Watch-ServiceReturn([scriptblock]$getAnswers, [string]$program, [int]$seconds, [string]$case, [bool]$killSwitch) {
    $old = @(Get-Process -Name $program -ErrorAction SilentlyContinue | Where-Object { "$($_.Path)".StartsWith($InstallRoot) } | ForEach-Object Id)
    $before = @(& $getAnswers)
    Restart-ServiceProcess
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $atReturn = @(& $getAnswers)
    $last = $atReturn
    $seen = New-Object System.Collections.ArrayList
    $lastAnswer = @($atReturn | ForEach-Object { $null })
    $ended = $null
    while ($watch.Elapsed.TotalSeconds -lt $seconds) {
        $now = @(& $getAnswers)
        for ($i = 0; $i -lt $now.Count; $i++) { if ($now[$i] -ne $last[$i]) { $lastAnswer[$i] = [Math]::Round($watch.Elapsed.TotalSeconds, 1) } }
        $last = $now
        $null = $seen.Add([pscustomobject]@{ At = [DateTime]::UtcNow; Answers = $now })
        if ($null -eq $ended -and $old.Count -gt 0 -and -not (Get-Process -Id $old -ErrorAction SilentlyContinue)) { $ended = [Math]::Round($watch.Elapsed.TotalSeconds, 1) }
        Start-Sleep -Milliseconds 100
    }
    $while = for ($i = 0; $i -lt $last.Count; $i++) { $atReturn[$i] - $before[$i] }
    $after = for ($i = 0; $i -lt $last.Count; $i++) { $last[$i] - $atReturn[$i] }
    Note "  MEASURE answers from the internet while the service was gone: $($while -join ', '); after its return: $($after -join ', ')"
    Note "  MEASURE seconds after the return: last answer $(($lastAnswer | ForEach-Object { if ($null -eq $_) { 'none' } else { $_ } }) -join ', '); the old $program ended $(if ($null -eq $ended) { 'not at all' } else { "at $ended" }) (of $($old.Count))"
    $late = $null
    $block = $null
    if ($killSwitch) {
        $block = Get-ServiceBlock
        Test-ServiceBlockTime $case $block
        if ($block) {
            $first = $seen | Where-Object { $_.At -ge $block.At.AddSeconds(1) } | Select-Object -First 1
            if ($first) { $late = @(for ($i = 0; $i -lt $last.Count; $i++) { $last[$i] - $first.Answers[$i] }) }
            Note "  MEASURE answers later than a second after the block: $($late -join ', ')"
        }
    }
    return [pscustomobject]@{ Answers = @($after); AfterBlock = $late; Block = $block; HasEnded = $null -ne $ended; WasThere = $old.Count -gt 0 }
}

# OpenVPN with all traffic in the tunnel, to the server of Test-OpenVpn, which runs. The app is in Persian. The server lets
# nothing through, so an answer from the internet has gone around the tunnel.
function Test-OpenVpnServiceEnd([string]$name, [string]$profileText, [string]$server, [string]$address, [string]$internetIp) {
    Show-ServiceRestarts
    $conf = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
    $app = $null; $probe = $null; $past = $null
    $route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    $ownIp = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
    try {
        foreach ($killSwitch in $true, $false) {
            $case = "${name}, the service ends, kill switch $(if ($killSwitch) { 'on' } else { 'off' })"
            New-ItemProperty -LiteralPath $conf -Name 'killSwitchEnabled' -PropertyType String -Value "$killSwitch".ToLowerInvariant() -Force | Out-Null
            Reset-OpenVpnAddress $address
            $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
            $start.WorkingDirectory = $InstallRoot
            $(if ($killSwitch) { @('--import', $profileText, '--connect', $server) } else { @('--connect', $server) }) | ForEach-Object { $start.ArgumentList.Add($_) }
            $app = [System.Diagnostics.Process]::Start($start)
            Check (Wait-AppText $app 'متصل' 60) "${case}: connected before"
            Start-Sleep -Seconds 3
            $probe = Start-Probe $internetIp
            $past = Start-Probe $internetIp $ownIp # by the network card, past the tunnel
            Start-Sleep -Seconds 3
            Check ($probe.State.Successes -eq 0) "${case}: no answer from the internet around the tunnel before"
            $return = Watch-ServiceReturn { $probe.State.Successes, $past.State.Successes } 'openvpn' 20 $case $killSwitch
            $null = Stop-Probe $probe
            $null = Stop-Probe $past
            $probe = $null; $past = $null
            Check $return.WasThere "${case}: OpenVPN ran before"
            Check (Wait-AppText $app 'به‌طور غیرمنتظره متوقف شد' 20) "${case}: the app says that the service stopped"
            $null = Save-Screenshot "openvpn-service-ended-$(if ($killSwitch) { 'on' } else { 'off' }).png" -InLog
            Check ($return.HasEnded -and (Get-OpenVpnCount) -eq 0) "${case}: the old OpenVPN has ended"
            Check (Invoke-AppButton $app 'بستن') "${case}: the message can be closed"
            Start-Sleep -Seconds 2
            if ($killSwitch) {
                Check ($return.Answers[0] -eq 0) "${case}: the internet never answered after the service's return"
                Check ($null -ne $return.AfterBlock -and ($return.AfterBlock | Measure-Object -Sum).Sum -eq 0) "${case}: nothing got past the block"
                Check (-not (Test-Internet $internetIp)) "${case}: the internet is blocked"
                Check (Invoke-AppButton $app 'قطع اتصال و باز کردن اینترنت') "${case}: the notice has its button"
            }
            Check (Wait-Internet $internetIp 20) "${case}: the internet works after that"
            Check ((Get-OpenVpnCopyCount) -eq 0) "${case}: no configuration is left"
            Reset-OpenVpnAddress $address
            Check (Invoke-AppButton $app 'اتصال') "${case}: the app offers to connect"
            Check (Wait-AppText $app 'متصل' 60) "${case}: the next connection works"
            Check ((Get-OpenVpnCount) -eq 1) "${case}: with one OpenVPN"
            Check (Invoke-AppButton $app 'متصل') "${case}: and the button ends it"
            Check (Wait-Internet $internetIp 20) "${case}: the internet works after disconnecting"
            Check (Wait-OpenVpnGone) "${case}: no OpenVPN is left"
            $app.Kill(); Wait-Exit $app
            Wait-OnlineBreak
        }
    } finally {
        if ($probe) { $null = Stop-Probe $probe }
        if ($past) { $null = Stop-Probe $past }
        if ($app -and -not $app.HasExited) { $app.Kill(); Wait-Exit $app }
        Remove-ItemProperty -LiteralPath $conf -Name 'killSwitchEnabled' -ErrorAction SilentlyContinue
    }
}
