# Installs the built Windows installer from the command line, starts the service and the app, takes a screenshot,
# then uninstalls. Not the user's click path: the installer starts the service and the app from its Finish button
# (componentscript.js), which a command-line install does not press, so this script starts them itself.
# Then it connects the installed service to a throwaway peer on this machine (windows-tunnel.ps1 says what that proves).
# During those connections logging is on, and the logs are searched for the keys afterwards (windows-logs.ps1).
# Then it installs once more beside a stand-in for AmneziaVPN, this time through the installer's own pages
# (windows-beside-amnezia.ps1).
# After that it is installed again and uninstalled while the app blocks the internet (windows-quit.ps1).
# All the while, the background service may only end where a round ends it (windows-service-ends.ps1).
# No part may take longer than its limit (windows-rounds.ps1, windows-guard.ps1).
# -Part runs one piece of it, so that each can be a step of its own on GitHub, which keeps the log of a step that has ended
# (windows-parts.ps1). All pieces in the order of $smokeParts are the whole test, which is also what runs without -Part.
# Needs an elevated shell (GitHub-hosted Windows runners are elevated). Writes its evidence to -OutputDirectory.
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$InstallerPath,
    [Parameter(Mandatory)] [string]$OutputDirectory,
    [string]$InstallRoot = 'C:\CoCo VPN smoke',
    [int]$AliveSeconds = 30,
    [ValidateSet('all', 'app', 'beside', 'beside-app', 'upgrade', 'blocked')] [string]$Part = 'all',
    # The guard steps in when the machine has been offline for this long.
    [int]$SecondsOffline = 240
)

$ErrorActionPreference = 'Stop'
$InstallerPath = (Resolve-Path -LiteralPath $InstallerPath).Path
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$report = Join-Path $OutputDirectory 'smoke.txt'
$isLaterPart = $Part -notin 'all', 'app'
if (-not $isLaterPart) { Set-Content -LiteralPath $report -Value "Windows smoke test of $([IO.Path]::GetFileName($InstallerPath)), $(Get-Date -Format s)" -Encoding utf8 }
$failures = New-Object System.Collections.Generic.List[string]

# GitHub stores the log of a running step in pieces of about 2.1 MB. With FILL_LOG set, lines without a meaning make a piece full
# whenever that many seconds have passed.
$fillClock = [System.Diagnostics.Stopwatch]::StartNew()
$fillBytes = [byte[]]::new(3000)
function Note([string]$line) {
    Write-Host $line; Add-Content -LiteralPath $report -Value $line -Encoding utf8
    if (-not $env:FILL_LOG -or $fillClock.Elapsed.TotalSeconds -lt [int]$env:FILL_LOG) { return }
    for ($i = 0; $i -lt 560; $i++) { [Random]::Shared.NextBytes($fillBytes); Write-Host ([Convert]::ToBase64String($fillBytes)) }
    $fillClock.Restart()
}
function Check([bool]$passed, [string]$what) {
    if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) }
}

# With -InLog, a small copy also goes into the log, as base64 lines between markers: a reviewer without access to the
# artifact can still see it.
function Save-Screenshot([string]$name, [switch]$InLog) {
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $bitmap = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        $graphics.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
        $path = Join-Path $OutputDirectory $name
        $bitmap.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
        if ($InLog) {
            $small = New-Object System.Drawing.Bitmap $bitmap, ([int]($bounds.Width * 0.75)), ([int]($bounds.Height * 0.75))
            $stream = New-Object System.IO.MemoryStream
            $small.Save($stream, [System.Drawing.Imaging.ImageFormat]::Jpeg)
            Write-Host "PICTURE-BEGIN $name"
            [Convert]::ToBase64String($stream.ToArray()) -split '(.{4000})' | Where-Object { $_ } | ForEach-Object { Write-Host $_ }
            Write-Host "PICTURE-END $name"
            $small.Dispose(); $stream.Dispose()
        }
        $graphics.Dispose(); $bitmap.Dispose()
        Note "  screenshot $name ($($bounds.Width)x$($bounds.Height))"
        return $true
    } catch {
        Note "  screenshot $name failed: $($_.Exception.Message)"
        return $false
    }
}

function Run([string]$name, [string]$file, [string[]]$arguments, [int]$seconds) {
    $out = Join-Path $OutputDirectory "$name.out.log"
    $err = Join-Path $OutputDirectory "$name.err.log"
    $process = Start-Process -FilePath $file -ArgumentList $arguments -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    if (-not $process.WaitForExit($seconds * 1000)) {
        $process.Kill()
        Note "  $name did not finish in $seconds s"
        return -1
    }
    Note "  $name exit code $($process.ExitCode)"
    return $process.ExitCode
}

. (Join-Path $PSScriptRoot 'windows-rounds.ps1')
. (Join-Path $PSScriptRoot 'windows-logs.ps1')
. (Join-Path $PSScriptRoot 'windows-service-ends.ps1')
. (Join-Path $PSScriptRoot 'windows-tunnel.ps1')
. (Join-Path $PSScriptRoot 'windows-beside-amnezia.ps1')
. (Join-Path $PSScriptRoot 'windows-service-access.ps1')
. (Join-Path $PSScriptRoot 'windows-import.ps1')
. (Join-Path $PSScriptRoot 'windows-openssl.ps1')
. (Join-Path $PSScriptRoot 'windows-parts.ps1')

if ($isLaterPart) {
    Read-Parts
    Start-Guard $SecondsOffline
    Invoke-Part
    exit (Complete-Part)
}
Remove-Item -LiteralPath $partsFile -Force -ErrorAction SilentlyContinue
Start-Guard $SecondsOffline

# 1. Install
Start-Round 'installation' 1560
Test-TakenFolder
$exit = Run 'install' $InstallerPath @('install', '--root', "`"$InstallRoot`"", '--accept-licenses', '--default-answer', '--confirm-command') 900
Check ($exit -eq 0) 'installer finished with exit code 0'

$serviceExe = Get-ChildItem -LiteralPath $InstallRoot -Filter '*-service.exe' -File -ErrorAction SilentlyContinue | Select-Object -First 1
Check ($null -ne $serviceExe) 'the service executable is installed'
if ($null -eq $serviceExe) {
    Get-ChildItem -LiteralPath $InstallRoot -ErrorAction SilentlyContinue | ForEach-Object { Note "  found: $($_.Name)" }
    throw "Smoke test stopped: nothing usable was installed to $InstallRoot."
}
$serviceName = $serviceExe.BaseName
$appName = $serviceName -replace '-service$', ''
$appExe = Join-Path $InstallRoot "$appName.exe"
Note "  app: $appName, service: $serviceName"
Check (Test-Path -LiteralPath $appExe) "$appName.exe is installed"
Check (Test-Path -LiteralPath (Join-Path $InstallRoot 'maintenancetool.exe')) 'the uninstaller (maintenancetool.exe) is installed'
# Before the service starts for the first time, because it repairs the folder, too: this is the installer's work alone.
Check ((Get-Service -Name $serviceName -ErrorAction SilentlyContinue).Status -eq 'Stopped') 'the service has not started yet'
Test-FolderRights $InstallRoot 'after the installation'
Get-Content -LiteralPath (Join-Path $InstallRoot 'InstallationLog.txt') -ErrorAction SilentlyContinue | Where-Object { $_ -match 'Writing maintenance tool:|rights of the|replaced files|left alone' } |
    ForEach-Object { Note "  installer: $_" }
Test-LastStep
Check (Get-Acl -LiteralPath $InstallRoot).AreAccessRulesProtected 'the installation folder takes no rights from the folder above it'
$dnstt = @(Get-ChildItem -LiteralPath $InstallRoot -Recurse -Filter 'dnstt-client*' -File -ErrorAction SilentlyContinue)
Check ($dnstt.Count -gt 0) 'the DNS tunnel client (dnstt-client) is installed'
# The licence texts must be installed whole, not as a link or a part: the same text as in this repository.
foreach ($licence in @(@('LICENSE.txt', 'LICENSE'), @('GO-LICENSES.txt', 'deploy/licenses/GO-LICENSES.txt'),
        @('OTHER-LICENSES.txt', 'deploy/licenses/OTHER-LICENSES.txt'), @('THIRD_PARTY_LICENSES.md', 'THIRD_PARTY_LICENSES.md'))) {
    $installed = Join-Path $InstallRoot $licence[0]
    $text = if (Test-Path -LiteralPath $installed) { [IO.File]::ReadAllText($installed).Replace("`r`n", "`n") } else { '' }
    $expected = [IO.File]::ReadAllText((Join-Path $PSScriptRoot "../../$($licence[1])")).Replace("`r`n", "`n")
    Check ($expected.Length -gt 1000 -and $text -ceq $expected) "$($licence[0]) is installed with its full text ($($text.Length) characters)"
}
# The address of Amnezia's gateway must not be in the program. The settings key beside it in the source shows that the
# search works. Text in a program is stored with one or with two bytes per character.
$programText = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($appExe))
function Test-ProgramText([string]$text) { $programText.Contains($text) -or $programText.Contains($text.ToCharArray() -join "`0") }
Check (Test-ProgramText 'Conf/gatewayEndpoint') 'text can be found in the program'
Check (-not (Test-ProgramText 'gw.amnezia.org')) "the program does not hold the address of Amnezia's gateway"
$programText = $null
Get-ChildItem -LiteralPath $InstallRoot -Filter '*.exe' -File | ForEach-Object { Note "  exe: $($_.Name) $($_.Length) bytes" }

# 2. Service
Start-Round 'service and app' 420
$service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
Check ($null -ne $service) "the Windows service $serviceName is registered"
if ($null -ne $service -and $service.Status -ne 'Running') {
    Note "  NOT TESTED the installer's own service start: status after install is $($service.Status); this script starts it"
    try { Start-Service -Name $serviceName; $service.WaitForStatus('Running', [TimeSpan]::FromSeconds(30)) } catch { Note "  start failed: $($_.Exception.Message)" }
    $service.Refresh()
}
Check ($null -ne $service -and $service.Status -eq 'Running') "the Windows service $serviceName can run"
$servicePath = (Get-CimInstance Win32_Service -Filter "Name = '$serviceName'").PathName
Check ($servicePath -eq "`"$($serviceExe.FullName)`"") "the path of the service is quoted ($servicePath)"
$restarts = & sc.exe qfailure $serviceName | Out-String
Check ([regex]::Matches($restarts, 'RESTART -- Delay = 2000').Count -eq 3) 'Windows is set to start the service again, three times after 2 seconds'
Check ($restarts -match 'RESET_PERIOD[^\r\n]*:\s*86400\b') 'Windows counts such ends anew after a day without one'
# The next start of the service is the one that can leave a dump.
Enable-ServiceDumps
$old = [int](Get-CimInstance Win32_Service -Filter "Name = '$serviceName'").ProcessId
$killed = Get-Date
Add-RoundEnd
Stop-Process -Id $old -Force
$new = 0
for ($i = 0; $i -lt 30 -and $new -in 0, $old; $i++) { Start-Sleep -Seconds 1; $new = [int](Get-CimInstance Win32_Service -Filter "Name = '$serviceName'").ProcessId }
Check ($new -notin 0, $old) 'Windows starts the service again after an unexpected end'
# Test-ServiceEnds looks for such ends in the same record.
$record = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; Id = 7031, 7034; StartTime = $killed } -ErrorAction SilentlyContinue | Where-Object { $_.Message -match 'CoCo' })
Check ($record.Count -gt 0) "Windows records such an end ($(($record | ForEach-Object { $_.Id }) -join ', '))"
Test-ServiceDump
Start-Sleep -Seconds 3
Test-NoAppDriver 'the service has started'

Test-FolderRepair

# This version does not offer the strict kill switch. If an earlier one left it on, the service switches it off when it
# starts, instead of blocking the internet.
$serviceKey = "HKLM:\Software\$appName\$appName"
$internetIp = Get-InternetIp
try {
    if (-not (Test-Path -LiteralPath $serviceKey)) { New-Item -Path $serviceKey -Force | Out-Null }
    Set-ItemProperty -LiteralPath $serviceKey -Name 'strictKillSwitchEnabled' -Value 'true'
    Restart-Service -Name $serviceName -Force
    $deadline = (Get-Date).AddSeconds(20)
    do { Start-Sleep -Seconds 1; $strict = "$((Get-ItemProperty -LiteralPath $serviceKey).strictKillSwitchEnabled)" } while ($strict -eq 'true' -and (Get-Date) -lt $deadline)
    Check ($strict -eq 'false') "the service switches a strict kill switch from before off when it starts (value '$strict')"
    Check ((Get-Service -Name $serviceName).Status -eq 'Running') 'the service runs after that'
    Start-Sleep -Seconds 3
    Check (Wait-Internet $internetIp 5) 'the internet is open after that'
} catch {
    Check $false "strict kill switch from before: $($_.Exception.Message)"
} finally {
    Remove-ItemProperty -LiteralPath $serviceKey -Name 'strictKillSwitchEnabled' -ErrorAction SilentlyContinue
    if (-not (Test-Internet $internetIp)) {
        Note '  the internet is blocked: starting the service again without the value'
        Restart-Service -Name $serviceName -Force
    }
}

# 3. App
# The autostart entry of an older test build, which had another name: the app removes it because it starts this program.
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
if (-not (Test-Path -LiteralPath $runKey)) { New-Item -Path $runKey -Force | Out-Null }
Set-ItemProperty -LiteralPath $runKey -Name 'AmneziaVPN' -Value "$appExe --autostart"
$app = Get-Process -Name $appName -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -eq $app) {
    Note "  NOT TESTED the installer's own app start; this script starts it"
    $app = Start-Process -FilePath $appExe -WorkingDirectory $InstallRoot -PassThru
} else {
    Note '  the installer started the app'
}
$deadline = (Get-Date).AddSeconds($AliveSeconds)
$window = [IntPtr]::Zero
while ((Get-Date) -lt $deadline -and -not $app.HasExited) {
    Start-Sleep -Seconds 2
    $app.Refresh()
    if ($app.MainWindowHandle -ne [IntPtr]::Zero) { $window = $app.MainWindowHandle }
}
Check (-not $app.HasExited) "$appName.exe is still running after $AliveSeconds s"
if ($app.HasExited) { Note "  app exit code $($app.ExitCode)" }
Check ($window -ne [IntPtr]::Zero) "$appName.exe opened a window"
$app.Refresh()
$title = if ($app.HasExited) { '' } else { $app.MainWindowTitle }
Check ($title -like '*CoCo VPN*') "the window is the app's own (title '$title')"
Check (-not $app.HasExited -and $app.Responding) "$appName.exe is responding"
if (-not $app.HasExited) { Note "  window title: '$($app.MainWindowTitle)', working set $([int]($app.WorkingSet64 / 1MB)) MB" }
Check ($null -eq (Get-ItemProperty -LiteralPath $runKey).AmneziaVPN) "the app removed the autostart entry of an older test build"
Check (Save-Screenshot 'app-running.png') 'screenshot of the running app saved'

Test-OpenSslFiles
Test-OpenSslProcess $appName
Test-OpenSslProcess $serviceName

# Windows' own record of a crash, if any
Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; StartTime = (Get-Date).AddMinutes(-20) } -ErrorAction SilentlyContinue |
    Where-Object { $_.Message -match [regex]::Escape("$appName.exe") } |
    ForEach-Object { Note "  crash event: $(($_.Message -split "`n")[0..2] -join ' | ')" ; $failures.Add('Windows recorded an application crash') }

# 4. VPN connection, with the app closed: the service answers every program connected to it
Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 2
try { Test-AllTunnels } catch { Check $false "VPN connection test: $($_.Exception.Message)" }
Start-Round 'import' 600
Test-ImportWarning
Test-ImportRefused
Start-Round 'access to the service' 600
Test-ServiceAccess

# 5. Uninstall
Start-Round 'uninstallation' 660
$movedAside = @(New-MovedAside)
$exit = Run 'uninstall' (Join-Path $InstallRoot 'maintenancetool.exe') @('purge', '--default-answer', '--confirm-command') 600
Check ($exit -eq 0) 'uninstaller finished with exit code 0'
Start-Sleep -Seconds 5
Check ($null -eq (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)) "the Windows service $serviceName is removed"
Check (-not (Test-Path -LiteralPath $appExe)) "$appName.exe is removed"
Check ($movedAside.Count -eq 2 -and @($movedAside | Where-Object { -not (Test-Path -LiteralPath $_) }).Count -eq 0) 'the uninstaller left the folders of others that were moved aside'
$movedAside | ForEach-Object { Remove-Item -LiteralPath (Split-Path $_) -Recurse -Force -ErrorAction SilentlyContinue }
$left = @(Get-Process -Name $appName, $serviceName -ErrorAction SilentlyContinue)
Check ($left.Count -eq 0) "no app or service process is left running$(if ($left) { ": $($left.Name -join ', ')" })"
& sc.exe query CoCoVPNSplitTunnel | Out-Null
Check ($LASTEXITCODE -eq 1060) "no split tunnel driver is left (sc query: $LASTEXITCODE)"

# 6. The other parts (windows-parts.ps1)
if ($Part -eq 'all') { $smokeParts | Select-Object -Skip 1 | ForEach-Object { $script:Part = $_; Invoke-Part } }
exit (Complete-Part)
