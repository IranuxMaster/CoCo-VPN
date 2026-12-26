# The part of windows-smoke.ps1 that watches the background service for the whole run: it may end only where a round ends it.
# The rounds that do so write it down first (Add-RoundEnd). Windows' own record is compared with that, and any other end
# fails the build. Windows keeps a crash dump of the service meanwhile. A dump can hold keys and the build log is public, so
# only the exception code and the name of the module are printed; the dump is deleted then and never uploaded.
$endsSince = Get-Date
$roundEndsFile = Join-Path $env:TEMP 'coco-round-ends.txt'
# Not in -OutputDirectory, which is uploaded.
$dumpDirectory = Join-Path $env:TEMP 'coco-service-dumps'
# A later part of windows-smoke.ps1 goes on with the record of the part before.
if (-not $isLaterPart) { Set-Content -LiteralPath $roundEndsFile -Value $null }

# Before every end of the service that a round causes, by Stop-Process or a crash. A normal stop leaves no such
# record; one that ends with an error does (7023, 7024), and that is never expected. Windows must record the end within the
# given time.
function Add-RoundEnd([int]$seconds = 15) { Add-Content -LiteralPath $roundEndsFile -Value "$(Get-Date -Format o)|$seconds" }

# Ends the service and its tunnels.
function Stop-ServiceProcesses {
    Add-RoundEnd
    Get-Process -Name $serviceName -ErrorAction SilentlyContinue | Stop-Process -Force
}

# After each installation; it counts from the service's next start. For the service itself, not for the processes of its
# tunnels, which Windows starts as services of their own.
function Enable-ServiceDumps {
    try { Set-ServiceDumps } catch { Note "  NOT PROVEN: crash dumps could not be switched on: $($_.Exception.Message)" }
}

function Set-ServiceDumps {
    $reporting = 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting'
    $policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Error Reporting'
    $dumps = "$reporting\LocalDumps\$serviceName.exe"
    New-Item -ItemType Directory -Force -Path $dumpDirectory | Out-Null
    foreach ($key in $dumps, "$reporting\Consent") { if (-not (Test-Path -LiteralPath $key)) { New-Item -Path $key -Force | Out-Null } }
    New-ItemProperty -LiteralPath $dumps -Name 'DumpFolder' -PropertyType ExpandString -Value $dumpDirectory -Force | Out-Null
    New-ItemProperty -LiteralPath $dumps -Name 'DumpType' -PropertyType DWord -Value 1 -Force | Out-Null
    New-ItemProperty -LiteralPath $dumps -Name 'DumpCount' -PropertyType DWord -Value 20 -Force | Out-Null
    # Error reporting itself has to be on for that. Nothing is shown and nothing is sent.
    foreach ($key in $reporting, $policy) { if (Test-Path -LiteralPath $key) { New-ItemProperty -LiteralPath $key -Name 'Disabled' -PropertyType DWord -Value 0 -Force | Out-Null } }
    foreach ($name in 'DontShowUI', 'DontSendAdditionalData') { New-ItemProperty -LiteralPath $reporting -Name $name -PropertyType DWord -Value 1 -Force | Out-Null }
    New-ItemProperty -LiteralPath "$reporting\Consent" -Name 'DefaultConsent' -PropertyType DWord -Value 1 -Force | Out-Null
    Set-Service -Name 'WerSvc' -StartupType Manual -ErrorAction SilentlyContinue
    # A debugger registered for crashes, as Visual Studio does, would get the service first.
    foreach ($debug in 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AeDebug', 'HKLM:\SOFTWARE\Wow6432Node\Microsoft\Windows NT\CurrentVersion\AeDebug') {
        if (-not (Test-Path -LiteralPath "$debug\AutoExclusionList")) { New-Item -Path "$debug\AutoExclusionList" -Force | Out-Null }
        New-ItemProperty -LiteralPath "$debug\AutoExclusionList" -Name "$serviceName.exe" -PropertyType DWord -Value 1 -Force | Out-Null
    }
    # XRay's library is written in Go, and Go switches these reports off for its whole process unless it is told not to.
    New-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$serviceName" -Name 'Environment' -PropertyType MultiString -Value @('GOTRACEBACK=wer') -Force | Out-Null
}

# The exception code and the module of a minidump, for example '0xc0000005 in Qt6Core.dll'.
function Get-DumpReason([byte[]]$dump) {
    $exception = 0; $modules = 0
    $directory = [BitConverter]::ToUInt32($dump, 12)
    for ($i = 0; $i -lt [BitConverter]::ToUInt32($dump, 8); $i++) {
        $entry = $directory + 12 * $i
        switch ([BitConverter]::ToUInt32($dump, $entry)) {
            4 { $modules = [BitConverter]::ToUInt32($dump, $entry + 8) }
            6 { $exception = [BitConverter]::ToUInt32($dump, $entry + 8) }
        }
    }
    if ($exception -eq 0) { return 'no exception' }
    $code = '0x{0:x8}' -f [BitConverter]::ToUInt32($dump, $exception + 8)
    $address = [BitConverter]::ToUInt64($dump, $exception + 24)
    for ($i = 0; $modules -ne 0 -and $i -lt [BitConverter]::ToUInt32($dump, $modules); $i++) {
        $module = $modules + 4 + 108 * $i
        $base = [BitConverter]::ToUInt64($dump, $module)
        if ($address -ge $base -and $address - $base -lt [BitConverter]::ToUInt32($dump, $module + 8)) {
            $name = [BitConverter]::ToUInt32($dump, $module + 20)
            $path = [Text.Encoding]::Unicode.GetString($dump, $name + 4, [BitConverter]::ToUInt32($dump, $name))
            return "$code in $(($path -split '[\\/]')[-1])"
        }
    }
    return "$code in no module"
}

# The reasons of all dumps since the last call.
function Read-ServiceDumps {
    foreach ($file in @(Get-ChildItem -LiteralPath $dumpDirectory -Filter '*.dmp' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)) {
        # Windows may still be writing it.
        $reason = $null
        for ($i = 0; $i -lt 20 -and -not $reason; $i++) {
            try { $reason = Get-DumpReason ([IO.File]::ReadAllBytes($file.FullName)) } catch { Start-Sleep -Milliseconds 500 }
        }
        if ($reason) { $reason } else { 'a dump that could not be read' }
        Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
    }
}

# Shows whether a crash of the service leaves a dump that can be read: a breakpoint, in a thread made for it. Without one the
# build does not fail, because the ends themselves are found without dumps, but the report says so.
function Test-ServiceDump {
    try { Invoke-ServiceCrash } catch { Note "  NOT PROVEN: the crash made on purpose did not work: $($_.Exception.Message)" }
}

function Invoke-ServiceCrash {
    Add-Type -Namespace Smoke -Name Breakpoint -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
static extern System.IntPtr OpenProcess(uint access, bool inherit, int id);
[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
static extern System.IntPtr GetModuleHandleW(string name);
[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Ansi)]
static extern System.IntPtr GetProcAddress(System.IntPtr module, string name);
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
static extern System.IntPtr CreateRemoteThread(System.IntPtr process, System.IntPtr attributes, System.UIntPtr stack, System.IntPtr start, System.IntPtr parameter, uint flags, System.IntPtr id);
[System.Runtime.InteropServices.DllImport("kernel32.dll")]
static extern bool CloseHandle(System.IntPtr handle);
public static bool Set(int id) {
    // Windows' own libraries are at the same address in every process.
    var start = GetProcAddress(GetModuleHandleW("kernel32.dll"), "DebugBreak");
    var process = OpenProcess(0x1FFFFF, false, id);
    if (process == System.IntPtr.Zero || start == System.IntPtr.Zero) return false;
    var thread = CreateRemoteThread(process, System.IntPtr.Zero, System.UIntPtr.Zero, start, System.IntPtr.Zero, 0, System.IntPtr.Zero);
    if (thread != System.IntPtr.Zero) CloseHandle(thread);
    CloseHandle(process);
    return thread != System.IntPtr.Zero;
}
'@
    Read-ServiceDumps | ForEach-Object { Note "  dump of the service's program from before: $_" }
    # Only a service that has finished starting is started again by Windows.
    for ($i = 0; $i -lt 60 -and (Get-Service -Name $serviceName).Status -ne 'Running'; $i++) { Start-Sleep -Milliseconds 500 }
    Start-Sleep -Seconds 2
    $old = [int](Get-CimInstance Win32_Service -Filter "Name = '$serviceName'").ProcessId
    $since = Get-Date
    # Windows records the end only after it has written the dump.
    Add-RoundEnd 90
    $isSet = [Smoke.Breakpoint]::Set($old)
    $now = $null
    for ($i = 0; $i -lt 180 -and $isSet -and ($now.State -ne 'Running' -or [int]$now.ProcessId -in 0, $old); $i++) {
        Start-Sleep -Milliseconds 500
        $now = Get-CimInstance Win32_Service -Filter "Name = '$serviceName'"
    }
    if (-not $isSet) { throw 'no thread could be made in the service' }
    Check ($now.State -eq 'Running' -and [int]$now.ProcessId -notin 0, $old) 'the service runs again after a crash'
    $reasons = @(Read-ServiceDumps)
    if ($reasons.Count -eq 1 -and $reasons[0] -match '^0x80000003 in (kernelbase|kernel32|ntdll)\.dll$') {
        Note "PASS Windows keeps a dump of a crash of the service ($($reasons[0]))"
        return
    }
    Note "  NOT PROVEN: Windows keeps a dump of a crash of the service (dumps: $($reasons.Count) $($reasons -join ', '))"
    # What Windows did instead: names and numbers only.
    Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = $since } -ErrorAction SilentlyContinue |
        Group-Object ProviderName, Id | ForEach-Object { Note "  event since the crash: $($_.Name), $($_.Count) times" }
    $debug = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AeDebug' -ErrorAction SilentlyContinue
    Note "  a debugger for crashes is registered: $([bool]$debug.Debugger), started by itself: $($debug.Auto)"
}

# Compares what Windows recorded since the last call with what the rounds wrote down.
function Test-ServiceEnds([string]$when) {
    Start-Sleep -Seconds 2 # an end just now may not be in the record yet
    $since = $endsSince
    $script:endsSince = Get-Date
    $caused = New-Object System.Collections.ArrayList
    Get-Content -LiteralPath $roundEndsFile | Where-Object { $_ } | ForEach-Object {
        $at, $seconds = $_ -split '\|'
        $at = [DateTime]::Parse($at, $null, 'RoundtripKind')
        $null = $caused.Add([pscustomobject]@{ From = $at.AddSeconds(-1); To = $at.AddSeconds([int]$seconds) })
    }
    Set-Content -LiteralPath $roundEndsFile -Value $null
    $records = @(@{ LogName = 'System'; ProviderName = 'Service Control Manager'; Id = 7000, 7009, 7011, 7023, 7024, 7031, 7034; StartTime = $since },
        @{ LogName = 'Application'; ProviderName = 'Application Error'; StartTime = $since } |
        ForEach-Object { Get-WinEvent -FilterHashtable $_ -ErrorAction SilentlyContinue } | Where-Object { $_.TimeCreated -lt $endsSince } | Sort-Object TimeCreated)
    $unexpected = 0
    foreach ($record in $records) {
        $values = @($record.Properties | ForEach-Object { "$($_.Value)" })
        $time = $record.TimeCreated.ToUniversalTime().ToString('HH:mm:ss.fff')
        if ($record.ProviderName -eq 'Application Error') {
            if ($values[0] -eq "$serviceName.exe") { Note "  $time crash of the service's program: 0x$($values[6] -replace '^0x') in $($values[3])" }
            continue
        }
        if ($values -notcontains $serviceName -and $record.Message -notmatch [regex]::Escape($serviceName)) {
            if ($record.Message -match 'CoCo') { Note "  $time event $($record.Id) of a tunnel" }
            continue
        }
        $cause = $null
        if ($record.Id -in 7023, 7024, 7031, 7034) {
            # Each end that was written down explains one event.
            $cause = $caused | Where-Object { $record.TimeCreated -gt $_.From -and $record.TimeCreated -lt $_.To } | Select-Object -First 1
        }
        if ($cause) { $caused.Remove($cause); Note "  $time event $($record.Id), a round ended the service" }
        elseif ($record.Id -in 7023, 7024) { $unexpected++; Note "  $time event $($record.Id), the service stopped with an error ($($values[-1]))" }
        else { $unexpected++; Note "  $time event $($record.Id), no round ended the service" }
    }
    $reasons = @(Read-ServiceDumps)
    $reasons | ForEach-Object { Note "  dump of the service's program: $_" }
    if ($unexpected -gt 0 -and $reasons.Count -eq 0) { Note '  no dump: the program left by itself, or something else ended it' }
    Check ($unexpected -eq 0) "the service ran without a break ${when}, except where a round ended it (other events: $unexpected)"
}

# A first connection to a server that never answers, several times, with logging on: the service must outlive every one.
function Test-SilentServer([string]$name, [string]$peerExe, [string]$localIp, [int]$port, [int]$count) {
    Start-Round $name (90 * $count)
    $peer = $null; $app = $null
    try {
        $peer = Start-Peer $peerExe $port $true
        $peer.Process.Kill() # only its keys are needed
        for ($round = 1; $round -le $count -and -not (Test-Path -LiteralPath $guardRecord); $round++) {
            $id = [int](Get-CimInstance Win32_Service -Filter "Name = '$serviceName'").ProcessId
            $length = Get-LogLength 'service'
            $app = Start-AppForService $peer.Config $localIp 'en_US' $false
            for ($i = 0; $i -lt 60 -and (Get-TunnelServiceCount) -eq 0; $i++) { Start-Sleep -Milliseconds 500 }
            $isStarted = (Get-TunnelServiceCount) -eq 1
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            while ($watch.Elapsed.TotalSeconds -lt 90 -and (Get-TunnelServiceCount) -gt 0) { Start-Sleep -Milliseconds 500 }
            $seconds = [int]$watch.Elapsed.TotalSeconds
            $isGone = (Get-TunnelServiceCount) -eq 0
            Start-Sleep -Seconds 2
            $app.Kill(); Wait-Exit $app
            $service = Get-CimInstance Win32_Service -Filter "Name = '$serviceName'"
            Check ($isStarted -and $isGone -and $seconds -ge 20) "${name}, $round of ${count}: the app waited and gave up ($seconds s)"
            Check ($id -ne 0 -and $service.State -eq 'Running' -and [int]$service.ProcessId -eq $id) "${name}, $round of ${count}: the service is still the same process"
            Check ((Get-LogLength 'service') -gt $length) "${name}, $round of ${count}: the service wrote its log"
            if (-not $isGone) { throw 'a tunnel is left, so the next one could not be told apart' }
        }
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($app -and -not $app.HasExited) { $app.Kill() }
        if ((Get-TunnelServiceCount) -gt 0) {
            try { $service = Connect-Service; Send-Service $service @{ type = 'deactivate' }; $null = Wait-TunnelGone; $service.Pipe.Dispose() } catch { Note "  $($_.Exception.Message)" }
        }
        Stop-Peer $peer
        Remove-ItemProperty -LiteralPath 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf' -Name 'killSwitchEnabled' -ErrorAction SilentlyContinue
    }
}
