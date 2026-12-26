# Part of windows-tunnel.ps1: the background service is ended by force while the app is connected, and what happens until
# everything is in its place again. The service's own rules go with its process, so the time before it is back is only
# measured (KI-33).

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

# Ends the service and then follows, for $seconds after its return, when the program of the old tunnel ended and when the
# internet answered. $getAnswers gives the counts of probes that run already, one for each.
function Watch-ServiceReturn([scriptblock]$getAnswers, [string]$program, [int]$seconds) {
    $old = @(Get-Process -Name $program -ErrorAction SilentlyContinue | Where-Object { "$($_.Path)".StartsWith($InstallRoot) } | ForEach-Object Id)
    $before = @(& $getAnswers)
    Restart-ServiceProcess
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $atReturn = @(& $getAnswers)
    $last = $atReturn
    $lastAnswer = @($atReturn | ForEach-Object { $null })
    $ended = $null
    while ($watch.Elapsed.TotalSeconds -lt $seconds) {
        $now = @(& $getAnswers)
        for ($i = 0; $i -lt $now.Count; $i++) { if ($now[$i] -ne $last[$i]) { $lastAnswer[$i] = [Math]::Round($watch.Elapsed.TotalSeconds, 1) } }
        $last = $now
        if ($null -eq $ended -and $old.Count -gt 0 -and -not (Get-Process -Id $old -ErrorAction SilentlyContinue)) { $ended = [Math]::Round($watch.Elapsed.TotalSeconds, 1) }
        Start-Sleep -Milliseconds 100
    }
    $while = for ($i = 0; $i -lt $last.Count; $i++) { $atReturn[$i] - $before[$i] }
    $after = for ($i = 0; $i -lt $last.Count; $i++) { $last[$i] - $atReturn[$i] }
    Note "  MEASURE answers from the internet while the service was gone: $($while -join ', '); after its return: $($after -join ', ')"
    Note "  MEASURE seconds after the return: last answer $(($lastAnswer | ForEach-Object { if ($null -eq $_) { 'none' } else { $_ } }) -join ', '); the old $program ended $(if ($null -eq $ended) { 'not at all' } else { "at $ended" }) (of $($old.Count))"
    return [pscustomobject]@{ Answers = @($after); HasEnded = $null -ne $ended; WasThere = $old.Count -gt 0 }
}

# OpenVPN with all traffic in the tunnel, to the server of Test-OpenVpn, which runs. The app is in Persian. The server lets
# nothing through, so an answer from the internet has gone around the tunnel.
function Test-OpenVpnServiceEnd([string]$name, [string]$profileText, [string]$server, [string]$address, [string]$internetIp) {
    Show-ServiceRestarts
    $conf = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
    $app = $null; $probe = $null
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
            Start-Sleep -Seconds 3
            Check ($probe.State.Successes -eq 0) "${case}: no answer from the internet around the tunnel before"
            $return = Watch-ServiceReturn { $probe.State.Successes } 'openvpn' 20
            $null = Stop-Probe $probe
            $probe = $null
            Check $return.WasThere "${case}: OpenVPN ran before"
            Check (Wait-AppText $app 'به‌طور غیرمنتظره متوقف شد' 20) "${case}: the app says that the service stopped"
            $null = Save-Screenshot "openvpn-service-ended-$(if ($killSwitch) { 'on' } else { 'off' }).png" -InLog
            Check ($return.HasEnded -and (Get-OpenVpnCount) -eq 0) "${case}: the old OpenVPN has ended"
            Check (Invoke-AppButton $app 'بستن') "${case}: the message can be closed"
            Start-Sleep -Seconds 2
            if ($killSwitch) {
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
        if ($app -and -not $app.HasExited) { $app.Kill(); Wait-Exit $app }
        Remove-ItemProperty -LiteralPath $conf -Name 'killSwitchEnabled' -ErrorAction SilentlyContinue
    }
}
