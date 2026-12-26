# The time limits of windows-smoke.ps1 and windows-network.ps1. Each part of the test begins with Start-Round, which prints the time and tells
# windows-guard.ps1, a process of its own, how long this part may take. When that has passed, or the machine has been offline
# for too long, the guard writes down where things stand, ends the connection and makes the run red. No later part starts
# then, and the uninstallation is left out too: the installed service is no longer in its usual state.
$roundFile = Join-Path $OutputDirectory 'round.json'
$guardRecord = Join-Path $OutputDirectory 'guard.txt'
. (Join-Path $PSScriptRoot 'windows-online.ps1')
$roundNumber = 0

# How long the machine may be offline is counted across the parts.
function Start-Guard([int]$secondsOffline = 240) {
    Remove-Item -LiteralPath $roundFile, "$roundFile.guard", "$roundFile.done", "$roundFile.online", "$roundFile.offline" -Force -ErrorAction SilentlyContinue
    # What the guard of an earlier part of windows-smoke.ps1 wrote stays: no later part starts then.
    if (-not $isLaterPart) { Remove-Item -Path $guardRecord, (Join-Path $OutputDirectory 'guard-*.jpg') -Force -ErrorAction SilentlyContinue }
    $script:guard = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-File',
        "`"$(Join-Path $PSScriptRoot 'windows-guard.ps1')`"", '-OutputDirectory', "`"$OutputDirectory`"", '-ParentId', $PID, '-SecondsOffline', $secondsOffline)
    for ($i = 0; $i -lt 120 -and -not (Test-Path -LiteralPath "$roundFile.guard"); $i++) { Start-Sleep -Milliseconds 500 }
    Check (Test-Path -LiteralPath "$roundFile.guard") 'the guard is watching'
}

function Set-RoundLimit([int]$seconds) {
    $script:roundNumber++
    @{ number = $roundNumber; name = $roundName; seconds = $seconds; end = $false } | ConvertTo-Json | Set-Content -LiteralPath "$roundFile.new" -Encoding utf8
    for ($i = 0; ; $i++) {
        try { [IO.File]::Move("$roundFile.new", $roundFile, $true); return } catch { if ($i -ge 20) { throw }; Start-Sleep -Milliseconds 100 }
    }
}

# For the guard: the internet was there just now.
function Set-Online { Set-Content -LiteralPath "$roundFile.online" -Value (Get-Date -Format o) }

# After a part that takes the machine offline, with the internet open again. GitHub's program on this machine reports about
# once a minute. It gave jobs up when it could not for 100 s in a row, so no part stays offline for more than about 80 s, and in
# two runs after two and a half minutes, although the internet had been there for a second now and then. So a break lasts longer than a minute, and no two such parts go without one between.
function Wait-OnlineBreak {
    $tries = 0
    $online = 0
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt 75) {
        Start-Sleep -Seconds 5
        $tries++
        if (Test-Online) { $online++; Set-Online }
    }
    # Not a check: a machine that is offline here is shown by the checks around it, and by this line when the run is lost.
    Note "  a break of 75 s: the internet could be reached $online of $tries times"
}

function Start-Round([string]$name, [int]$seconds = 300) {
    if (Test-Path -LiteralPath $guardRecord) { throw "$name does not start, because the guard has ended an earlier part" }
    $script:roundName = $name
    Set-RoundLimit $seconds
    Note "Part: $name ($((Get-Date).ToUniversalTime().ToString('HH:mm:ss')), at most $seconds s)"
}

# The limit of a round that takes the machine offline, until Kill; what follows then has the usual one. It looks like the
# process it once was: it has "exited" when the guard had to step in.
function Start-Watchdog([int]$seconds) {
    Set-RoundLimit $seconds
    $watchdog = [pscustomobject]@{}
    $watchdog | Add-Member -MemberType ScriptProperty -Name HasExited -Value { Test-Path -LiteralPath $guardRecord }
    $watchdog | Add-Member -MemberType ScriptMethod -Name Kill -Value { Set-RoundLimit 300 }
    return $watchdog
}

function Stop-Guard {
    $longest = [int](Get-Content -LiteralPath "$roundFile.offline" -ErrorAction SilentlyContinue)
    Note "  the guard saw the machine offline for at most $longest s at a time"
    Check (-not $guard.HasExited) 'the guard was watching to the end'
    Set-Content -LiteralPath "$roundFile.done" -Value ''
    Check (-not (Test-Path -LiteralPath $guardRecord)) 'no part of the test ran out of time'
}

# After Kill: a process can hang even then.
function Wait-Exit([System.Diagnostics.Process]$process) {
    if ($process.WaitForExit(15000)) { return }
    Note "  after 15 s $($process.ProcessName) has still not ended (line $($MyInvocation.ScriptLineNumber))"
}

# The failures and the measured numbers, also as notes of the job on GitHub: those stay when the log of a job is lost.
function Show-JobNotes {
    $measured = @(Get-Content -LiteralPath $report -ErrorAction SilentlyContinue | Where-Object { $_ -match 'MEASURE|NOT PROVEN|the service runs again after|longest' })
    if ($measured.Count) { Write-Host "::notice title=Measured::$($measured -join '%0A')" }
    if ($failures.Count) { Write-Host "::error title=Failed ($($failures.Count))::$($failures -join '%0A')" }
}
