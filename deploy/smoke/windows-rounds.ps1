# The time limits of windows-smoke.ps1. Each part of the test begins with Start-Round, which prints the time and tells
# windows-guard.ps1, a process of its own, how long this part may take. When that has passed, or the machine has been offline
# for too long, the guard writes down where things stand, ends the connection and makes the run red.
$roundFile = Join-Path $OutputDirectory 'round.json'
$guardRecord = Join-Path $OutputDirectory 'guard.txt'
$roundNumber = 0

function Start-Guard {
    # The runner ends every process that has this variable; the guard is to outlive the step if the step is cut off.
    $tracking = $env:RUNNER_TRACKING_ID
    try {
        $env:RUNNER_TRACKING_ID = ''
        $null = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-File',
            "`"$(Join-Path $PSScriptRoot 'windows-guard.ps1')`"", '-OutputDirectory', "`"$OutputDirectory`"", '-ParentId', $PID)
    } finally { $env:RUNNER_TRACKING_ID = $tracking }
    for ($i = 0; $i -lt 60 -and -not (Test-Path -LiteralPath "$roundFile.guard"); $i++) { Start-Sleep -Milliseconds 500 }
    Check (Test-Path -LiteralPath "$roundFile.guard") 'the guard is watching'
}

function Set-RoundLimit([int]$seconds) {
    $script:roundNumber++
    @{ number = $roundNumber; name = $roundName; seconds = $seconds; end = $false } | ConvertTo-Json | Set-Content -LiteralPath "$roundFile.new" -Encoding utf8
    for ($i = 0; ; $i++) {
        try { [IO.File]::Move("$roundFile.new", $roundFile, $true); return } catch { if ($i -ge 20) { throw }; Start-Sleep -Milliseconds 100 }
    }
}

function Start-Round([string]$name, [int]$seconds = 300) {
    if (Test-Path -LiteralPath $guardRecord) { throw "$name does not start, because the guard has ended an earlier part" }
    $script:roundName = $name
    Set-RoundLimit $seconds
    Note "Part: $name ($((Get-Date).ToUniversalTime().ToString('HH:mm:ss')), at most $seconds s)"
}

# The limit of a round that takes the machine offline. It looks like the process it once was: it has "exited" when the
# guard had to step in.
function Start-Watchdog([int]$seconds) {
    Set-RoundLimit $seconds
    $watchdog = [pscustomobject]@{}
    $watchdog | Add-Member -MemberType ScriptProperty -Name HasExited -Value { Test-Path -LiteralPath $guardRecord }
    $watchdog | Add-Member -MemberType ScriptMethod -Name Kill -Value { }
    return $watchdog
}

function Stop-Guard {
    Set-Content -LiteralPath "$roundFile.done" -Value ''
    Check (-not (Test-Path -LiteralPath $guardRecord)) 'no part of the test ran out of time'
}

# After Kill: a process can hang even then.
function Wait-Exit([System.Diagnostics.Process]$process) {
    if ($process.WaitForExit(15000)) { return }
    Note "  after 15 s $($process.ProcessName) has still not ended (line $($MyInvocation.ScriptLineNumber))"
}
