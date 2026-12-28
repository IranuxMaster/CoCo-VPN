# The log part of windows-smoke.ps1: during the tunnel rounds of windows-tunnel.ps1 the app and the background service
# write their logs, and afterwards neither log may hold a private key or a preshared key of those rounds.
# The logs are never printed or uploaded (only the guard of windows-rounds.ps1 prints some lines when a part hangs, and windows-quick-clicks.ps1 the end of the app's log when a round fails, with what is secret hidden), and the build log is public: when a key is found, it says only that the log
# check failed. Afterwards a made-up value is written into both logs, to show in the same run that the search finds it.

$logSettings = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
$logFolders = [ordered]@{
    app     = Join-Path $env:APPDATA 'CoCoVPN\CoCoVPN\log'
    service = Join-Path $env:ProgramData 'CoCoVPN\log'
}
# Each form a key may be written in, and the kind of key it belongs to.
$logSecrets = New-Object 'System.Collections.Generic.Dictionary[string,string]'
# 32 bytes like a key, but of no connection. As base64 it has a '+' and a '/', so that all four forms differ.
$madeUpKind = 'made-up value'
$madeUpValue = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes('Real key? No -> made up for test'))

function Add-LogSecret([string]$kind, [string]$base64) {
    $bytes = [Convert]::FromBase64String($base64)
    if ($bytes.Length -ne 32) { throw "the $kind should have 32 bytes, not $($bytes.Length)" }
    $plain = $base64.TrimEnd('=')
    foreach ($form in @($plain, $plain.Replace('+', '-').Replace('/', '_'), $plain.Replace('/', '\/'), [Convert]::ToHexString($bytes))) {
        $logSecrets[$form] = $kind
    }
}

# The kind of each form found in a text. Upper and lower case count as the same, which hexadecimal needs.
function Find-LogSecret([string]$text) {
    $logSecrets.Keys | Where-Object { $text.Contains($_, [StringComparison]::OrdinalIgnoreCase) } | ForEach-Object { $logSecrets[$_] }
}

# All log files of the app or of the service. The program may still have them open.
function Read-Logs([string]$who) {
    $files = @(Get-ChildItem -LiteralPath $logFolders[$who] -Recurse -File -Filter '*.log' -ErrorAction SilentlyContinue)
    foreach ($file in $files) {
        $stream = New-Object System.IO.FileStream $file.FullName, 'Open', 'Read', 'ReadWrite, Delete'
        $reader = New-Object System.IO.StreamReader $stream
        try { [pscustomobject]@{ Text = $reader.ReadToEnd() } } finally { $reader.Dispose() }
    }
}

function Get-LogLength([string]$who) { [int](Read-Logs $who | ForEach-Object { $_.Text.Length } | Measure-Object -Sum).Sum }

# Writes every form of the made-up value into the newest log file, one per line.
function Add-MadeUpLines([string]$who) {
    $file = Get-ChildItem -LiteralPath $logFolders[$who] -Recurse -File -Filter '*.log' | Sort-Object LastWriteTime | Select-Object -Last 1
    $stream = New-Object System.IO.FileStream $file.FullName, 'Append', 'Write', 'ReadWrite, Delete'
    $writer = New-Object System.IO.StreamWriter $stream
    try {
        $writer.WriteLine()
        $logSecrets.Keys | Where-Object { $logSecrets[$_] -eq $madeUpKind } | ForEach-Object { $writer.WriteLine("log check, not a real key: $_") }
    } finally { $writer.Dispose() }
}

function Enable-Logs {
    if (-not (Test-Path -LiteralPath $logSettings)) { New-Item -Path $logSettings -Force | Out-Null }
    New-ItemProperty -LiteralPath $logSettings -Name 'saveLogs' -PropertyType String -Value 'true' -Force | Out-Null
    # The app switches logging off again 14 days after this date, or at once without it.
    New-ItemProperty -LiteralPath $logSettings -Name 'logEnableDate' -PropertyType String -Value (Get-Date -Format s) -Force | Out-Null
}

# Switches logging on, as the user can in the app's settings, and starts the app once: it passes the setting on to the service.
function Start-LogCheck {
    $logSecrets.Clear()
    Add-LogSecret $madeUpKind $madeUpValue
    Enable-Logs
    $app = Start-Process -FilePath $appExe -WorkingDirectory $InstallRoot -PassThru
    for ($i = 0; $i -lt 60 -and ((Get-LogLength 'app') -eq 0 -or @(Read-Logs 'service').Count -eq 0); $i++) { Start-Sleep -Milliseconds 500 }
    Start-Sleep -Seconds 3
    if (-not $app.HasExited) { $app.Kill(); Wait-Exit $app }
    $script:logLengthBefore = @{}
    foreach ($who in $logFolders.Keys) {
        $script:logLengthBefore[$who] = Get-LogLength $who
        # Only the file: the service opens it now, but has nothing to write before the first connection. Test-Logs
        # checks that both logs grew.
        Check (@(Read-Logs $who).Count -gt 0) "logs: the $who has opened its log"
    }
}

function Test-Logs {
    foreach ($kind in 'private key', 'preshared key') {
        Check ($logSecrets.Values -contains $kind) "logs: the rounds gave a $kind to look for"
    }
    # Both logs are searched before anything is written into them.
    $found = @()
    foreach ($who in $logFolders.Keys) {
        $logs = @(Read-Logs $who)
        $length = [int]($logs | ForEach-Object { $_.Text.Length } | Measure-Object -Sum).Sum
        Note "  the log of the ${who}: $length characters, $($length - $logLengthBefore[$who]) of them from the rounds"
        Check ($length -gt $logLengthBefore[$who]) "logs: the $who wrote its log during the rounds"
        $found += @($logs | ForEach-Object { Find-LogSecret $_.Text })
    }
    Check (-not ((Read-Logs 'service').Text -match 'WindowsSplitTunnel')) 'logs: the service did not use the split tunnel driver during the rounds'
    # Says no more than this on purpose, see the top of this file.
    Check ($found.Count -eq 0) 'logs: the log check'

    $forms = @($logSecrets.Values | Where-Object { $_ -eq $madeUpKind }).Count
    foreach ($who in $logFolders.Keys) {
        Add-MadeUpLines $who
        $seen = @(Read-Logs $who | ForEach-Object { Find-LogSecret $_.Text } | Where-Object { $_ -eq $madeUpKind }).Count
        Check ($forms -eq 4 -and $seen -eq $forms) "logs: a made-up value written into the log of the $who is found in $seen of 4 forms"
    }
}

function Stop-LogCheck {
    Remove-ItemProperty -LiteralPath $logSettings -Name 'saveLogs', 'logEnableDate' -ErrorAction SilentlyContinue
}
