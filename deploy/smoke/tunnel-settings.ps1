# Part of windows-tunnel.ps1: how the background service gives a tunnel its settings (client/core/utils/tunnelSettings.h).
# The settings go through memory that only Windows' own system account can open, and that is gone once the tunnel runs.
# These checks try that memory from this script's account, and search the machine for the keys of a round.
# The build log is public: a check that fails says only that it failed. Numbers are shown for a made-up key only.

# The ways in which a key could be written down.
function Get-KeyForms([string[]]$keys) {
    foreach ($key in $keys) {
        $bytes = [Convert]::FromBase64String($key)
        $plain = $key.TrimEnd('=')
        $bits = -join ($bytes | ForEach-Object { [Convert]::ToString($_, 2).PadLeft(8, '0') })
        $base32 = -join (0..([Math]::Floor($bits.Length / 5) - 1) | ForEach-Object { 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'[[Convert]::ToInt32($bits.Substring($_ * 5, 5), 2)] })
        $plain
        $plain.Replace('+', '-').Replace('/', '_')
        [Convert]::ToHexString($bytes)
        $base32
    }
}

function Test-ContainsForm([string]$text, [string[]]$forms) {
    foreach ($form in $forms) { if ($text.Contains($form, [StringComparison]::OrdinalIgnoreCase)) { return $true } }
    return $false
}

# The tunnel's own log, and the log of the background service, which windows-logs.ps1 turns on for the rounds.
$tunnelLog = Join-Path $env:ProgramFiles 'AmneziaWG\Data\log.bin'
# Where CoCo's programs run or write, besides the folders of the system account.
function Get-OwnFolders { $InstallRoot; Join-Path $env:ProgramFiles 'AmneziaWG'; Join-Path $env:ProgramData $appName }
function Get-ServiceLog { Join-Path $env:ProgramData "$appName\log\$serviceName.log" }

# The app round gives the app its profile when it starts it. This made-up word goes first on that start, and nowhere else;
# the app ignores it. Another program's file that holds it was written from the start that this script made.
function New-StartMark { 'start-mark-' + [guid]::NewGuid().ToString('N') }

# The number of the place of a file: 5 for CoCo's own files and the folders of the system account, 7 for other programs'
# files, 6 for those of them that hold the start mark.
function Get-FilePlace([string]$path, [string]$text, [string]$mark, [string[]]$always) {
    $own = @($env:SystemRoot) + @(Get-OwnFolders) | Where-Object { $path.StartsWith("$_\", [StringComparison]::OrdinalIgnoreCase) }
    if ($own -or $path -in $always) { return 5 }
    if ($mark -and (Test-ContainsForm $text $mark)) { return 6 }
    return 7
}

# The places of the files that hold a form: the given files and the new files in the folders, read as one character per
# byte. Text with two bytes per character is found without its zeros.
function Test-FilesContainForm([string[]]$folders, [string[]]$forms, [datetime]$since, [string[]]$always = @(), [string]$mark = '') {
    $places = @()
    $unread = 0
    $cut = 0
    $files = if ($folders) { Get-ChildItem -LiteralPath $folders -Recurse -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $since } }
    # Windows may show an old time for a log that is still open.
    foreach ($path in @(@($files | ForEach-Object FullName) + $always | Where-Object { $_ } | Select-Object -Unique)) {
        try {
            $stream = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite, Delete')
            try {
                if ($stream.Length -gt 64MB) { $cut++ }
                $bytes = New-Object byte[] ([Math]::Min($stream.Length, 64MB))
                $stream.ReadExactly($bytes, 0, $bytes.Length)
            } finally { $stream.Dispose() }
            $text = [Text.Encoding]::Latin1.GetString($bytes).Replace("`0", '')
            if (Test-ContainsForm $text $forms) { $places += Get-FilePlace $path $text $mark $always }
        } catch {
            $unread++
        }
    }
    Note "  files looked at: $(@($files).Count), of them not readable: $unread, longer than the searched 64 MB: $cut"
    return $places | Select-Object -Unique
}

# How many starts of a tunnel the service's log holds. A round takes the number before its start and expects more after it.
function Get-LoggedStartCount {
    try { return @(Select-String -LiteralPath (Get-ServiceLog) -SimpleMatch 'Starting the tunnel service' -ErrorAction Stop).Count } catch { return 0 }
}

# Numbers of the places that hold one of the forms. $ignoredProcess is a process that this script itself gave the keys to.
function Find-KeyForms([string[]]$forms, [datetime]$since, [int]$ignoredProcess = 0, [string[]]$logs = @(), [string]$mark = '') {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $places = @()
    if (Get-CimInstance Win32_Service | Where-Object { Test-ContainsForm $_.PathName $forms }) { $places += 1 }
    if (Get-CimInstance Win32_Process | Where-Object { $_.ProcessId -ne $ignoredProcess -and (Test-ContainsForm $_.CommandLine $forms) }) { $places += 2 }
    $values = Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services' -ErrorAction SilentlyContinue | ForEach-Object { try { [string]$_.GetValue('ImagePath') } catch { } } # a service may just have gone
    if ($values | Where-Object { Test-ContainsForm $_ $forms }) { $places += 3 }
    $records = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = $since } -ErrorAction SilentlyContinue)
    if ($records | Where-Object { Test-ContainsForm (($_.Properties | ForEach-Object { [string]$_.Value }) -join ' ') $forms }) { $places += 4 }
    $places += @(Test-FilesContainForm (@($env:ProgramData, "$env:SystemRoot\Temp", "$env:SystemRoot\System32\config\systemprofile") + @(Get-OwnFolders)) $forms $since $logs $mark)
    Note "  searched in $([Math]::Round($watch.Elapsed.TotalSeconds, 1)) s; system records looked at: $($records.Count)"
    return $places
}

function Test-CanRead([string]$path) {
    try { [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite, Delete').Dispose(); return $true } catch { return $false }
}

# Place 6 is this script's own doing, so it does not count.
function Test-NoKeyForms([string]$name, [string]$when, [string[]]$keys, [datetime]$since, [int]$ignoredProcess = 0, [string[]]$logs = @($tunnelLog), [string]$mark = '') {
    $places = @(Find-KeyForms (Get-KeyForms $keys) $since $ignoredProcess $logs $mark)
    foreach ($log in $logs) { Check (Test-CanRead $log) "${name}: a log can be read $when" }
    Check (@($places | Where-Object { $_ -ne 6 }).Count -eq 0) "${name}: the settings check $when"
}

# Shows that the search works: a made-up key is put in each place, and must be found there.
function Test-KeySearch {
    $since = (Get-Date).AddSeconds(-1)
    $madeUp = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Fill($madeUp)
    $key = [Convert]::ToBase64String($madeUp)
    $file = Join-Path $env:ProgramData 'tunnel-search-check.txt'
    $ownFile = Join-Path $env:SystemRoot 'Temp\tunnel-search-check.txt'
    $markedFile = Join-Path $env:ProgramData 'tunnel-search-check-marked.txt'
    $mark = New-StartMark
    $process = $null
    try {
        $null = New-Service -Name 'TunnelSearchCheck' -BinaryPathName "$env:SystemRoot\System32\cmd.exe /c rem $key" -StartupType Manual
        $process = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile', '-Command', "Start-Sleep 120 # $key"
        [IO.File]::WriteAllText($file, [Convert]::ToHexString($madeUp), [Text.Encoding]::Unicode)
        [IO.File]::WriteAllText($markedFile, "$mark $key", [Text.Encoding]::Unicode)
        [IO.File]::WriteAllText($ownFile, "$mark $key")
        Start-Sleep -Seconds 3
        $places = @(Find-KeyForms (Get-KeyForms $key) $since 0 @() $mark)
        # Place 4 is up to Windows, so it is only shown; that its records can be read is checked.
        $isRecorded = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = $since } -ErrorAction SilentlyContinue).Count -gt 0
        Check $isRecorded 'key search: the records of Windows can be read'
        Note "  places of the made-up key: $($places -join ', ')"
        Check (-not (Compare-Object @(1, 2, 3, 5, 6, 7) @($places | Where-Object { $_ -ne 4 }))) 'key search: a made-up key is found'
    } finally {
        if ($process -and -not $process.HasExited) { $process.Kill() }
        Remove-Service -Name 'TunnelSearchCheck' -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $file, $markedFile, $ownFile -ErrorAction SilentlyContinue
    }
}

# Waits in the background for the next tunnel, and tries to open the memory with its settings until Stop-MemoryWatch.
function Start-MemoryWatch {
    $state = [hashtable]::Synchronized(@{ Ready = $false; Stop = $false; Id = ''; Opened = 0; Refused = 0; Missing = 0; Other = '' })
    $job = Start-ThreadJob -ArgumentList $state -ScriptBlock {
        param($state)
        $state.Ready = $true
        while (-not $state.Stop) {
            if (-not $state.Id) {
                $command = [Microsoft.Win32.Registry]::GetValue('HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\AmneziaWGTunnel$CoCoVPN', 'ImagePath', '')
                if ($command -match ' tunneldaemon ([0-9a-f]{32})$') { $state.Id = $Matches[1] } else { Start-Sleep -Milliseconds 2; continue }
            }
            try {
                [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting("Global\CoCoVPN-tunnel-$($state.Id)", 'Read').Dispose()
                $state.Opened++
            } catch {
                $reason = $_.Exception.GetBaseException()
                if ($reason -is [UnauthorizedAccessException]) { $state.Refused++ }
                elseif ($reason -is [IO.FileNotFoundException]) { $state.Missing++ }
                else { $state.Other = $reason.GetType().Name }
            }
            Start-Sleep -Milliseconds 10
        }
    }
    for ($i = 0; $i -lt 100 -and -not $state.Ready; $i++) { Start-Sleep -Milliseconds 100 }
    return [pscustomobject]@{ Job = $job; State = $state }
}

function Stop-MemoryWatch($watch, [string]$name) {
    $before = $watch.State.Missing
    Start-Sleep -Milliseconds 500
    $isGone = $watch.State.Missing -gt $before
    $watch.State.Stop = $true
    $watch.Job | Wait-Job -Timeout 10 | Out-Null
    $watch.Job | Remove-Job -Force
    $state = $watch.State
    # The three parts: the tunnel got its settings through memory, no other account could open it, and it is gone afterwards.
    Check ($state.Id -ne '' -and $state.Opened -eq 0 -and $state.Refused -gt 0 -and $isGone) "${name}: the hand-over of the settings"
}
