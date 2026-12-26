# The pieces of windows-smoke.ps1 that can be steps of their own on GitHub. A step is a new process, so what a later piece needs
# is kept in a file: the names, the failures so far, and which pieces came to their end. A piece whose predecessor did not
# come to its end does not start, as when all of them run in one process.
$smokeParts = 'app', 'beside', 'beside-app', 'upgrade', 'blocked'
$partsFile = Join-Path $OutputDirectory 'parts.json'
$partsDone = @()
$failuresBefore = 0

function Read-Parts {
    $kept = if (Test-Path -LiteralPath $partsFile) { Get-Content -LiteralPath $partsFile -Raw -Encoding utf8 | ConvertFrom-Json }
    $needed = @($smokeParts | Select-Object -First $smokeParts.IndexOf($Part))
    $missing = @($needed | Where-Object { $_ -notin $kept.Done })
    if ($missing.Count) {
        Note "FAIL the part '$Part' does not start, because these did not come to their end: $($missing -join ', ')"
        exit 1
    }
    $script:partsDone = @($kept.Done)
    $kept.Failures | Where-Object { $_ } | ForEach-Object { $failures.Add($_) }
    $script:failuresBefore = $failures.Count
    $script:serviceName = $kept.ServiceName
    $script:appName = $kept.AppName
    $script:InstallRoot = $kept.InstallRoot
    $script:appExe = $kept.AppExe
    $script:endsSince = ([DateTime]$kept.EndsSince).ToLocalTime()
    $script:beside = if ($kept.Beside) { @{ Before = @($kept.Beside.Before); LocalIp = $kept.Beside.LocalIp } }
}

function Save-Parts {
    @{ Done = $partsDone; Failures = @($failures); ServiceName = $serviceName; AppName = $appName; InstallRoot = $InstallRoot; AppExe = $appExe
        EndsSince = $endsSince.ToUniversalTime().ToString('o'); Beside = $beside } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $partsFile -Encoding utf8
}

function Invoke-Part {
    switch ($Part) {
        # The same beside an installed AmneziaVPN
        'beside' { Test-BesideAmnezia }
        'beside-app' { Test-BesideApp }
        'upgrade' { Test-BesideUpgrade }
        # Installing again and uninstalling with the app in the tray and the internet blocked
        'blocked' {
            if ($env:REPEAT_SETTINGS -in 'D', 'E') { . (Join-Path $PSScriptRoot 'repeat-connected.ps1'); Test-InstallWhileConnected; break }
            Test-InstallWhileBlocked
            Test-ServiceEnds 'from the tunnel rounds to the end'
        }
    }
}

# Ends this process's piece and returns its exit code. The last piece gives the result of all.
function Complete-Part {
    Stop-Guard
    # The next piece takes back the sign that ends the guard, so this one has to be gone by then.
    if (-not $guard.WaitForExit(60000)) { $guard.Kill($true) }
    $script:partsDone += $Part
    Save-Parts
    if ($Part -ne $smokeParts[-1]) {
        $count = $failures.Count - $failuresBefore
        Note "End of the part '$Part', failures in it: $count"
        return [int]($count -gt 0)
    }
    Show-JobNotes
    if ($failures.Count -gt 0) {
        Note "RESULT: FAILED ($($failures.Count)): $($failures -join '; ')"
        return 1
    }
    Note 'RESULT: PASSED'
    return 0
}
