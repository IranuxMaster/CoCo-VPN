# A trial of Open-TrayMenu, not a test: the app connects ten times, its notification comes, and the tray menu has to open.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
$InstallRoot = Join-Path $env:ProgramFiles 'CoCo VPN'
$cocoDir = $InstallRoot
$serviceName = 'CoCoVPN-service'
$appName = 'CoCoVPN'
$appExe = Join-Path $InstallRoot 'CoCoVPN.exe'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$InstallerPath = (Resolve-Path -LiteralPath $InstallerPath).Path
$report = Join-Path $OutputDirectory 'tray.txt'
$failures = New-Object System.Collections.Generic.List[string]
function Note([string]$line) { Write-Host $line; Add-Content -LiteralPath $report -Value $line -Encoding utf8 }
function Check([bool]$passed, [string]$what) { if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) } }
function Save-Screenshot([string]$name, [switch]$InLog) {
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $bitmap = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
        [System.Drawing.Graphics]::FromImage($bitmap).CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
        $small = New-Object System.Drawing.Bitmap $bitmap, ([int]($bounds.Width * 0.75)), ([int]($bounds.Height * 0.75))
        $stream = New-Object System.IO.MemoryStream
        $small.Save($stream, [System.Drawing.Imaging.ImageFormat]::Jpeg)
        Write-Host "PICTURE-BEGIN $name"
        [Convert]::ToBase64String($stream.ToArray()) -split '(.{4000})' | Where-Object { $_ } | ForEach-Object { Write-Host $_ }
        Write-Host "PICTURE-END $name"
        return $true
    } catch { Note "  screenshot $name failed: $($_.Exception.Message)"; return $false }
}
. (Join-Path $PSScriptRoot 'windows-rounds.ps1')
. (Join-Path $PSScriptRoot 'windows-logs.ps1')
. (Join-Path $PSScriptRoot 'windows-service-ends.ps1')
. (Join-Path $PSScriptRoot 'windows-tunnel.ps1')
. (Join-Path $PSScriptRoot 'windows-beside-amnezia.ps1')
. (Join-Path $PSScriptRoot 'windows-service-access.ps1')
Add-WindowType

# A notification of Windows in the same corner as the app's own, short (about 5 s) or long (about 25 s). The app's own did not come
# in ten rounds of the first trial, so nothing ever covered the icon.
function Show-Notification([bool]$isLong) {
    $script = @'
$null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
$null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
$xml = New-Object Windows.Data.Xml.Dom.XmlDocument
$xml.LoadXml('<toast duration="LENGTH"><visual><binding template="ToastGeneric"><text>A notification for the test</text><text>It covers the icons</text></binding></visual></toast>')
$id = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($id).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
'@.Replace('LENGTH', $(if ($isLong) { 'long' } else { 'short' }))
    & powershell.exe -NoProfile -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))) 2>&1 | ForEach-Object { Write-Host "  notification: $_" }
    Start-Sleep -Milliseconds 1200
}

# A new machine starts with "Do not disturb" on (the bell in the taskbar has a z), and then no notification is shown.
function Disable-DoNotDisturb {
    Start-Process 'ms-settings:notifications'
    $everything = [System.Windows.Automation.Condition]::TrueCondition
    $byName = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ClassNameProperty), 'ApplicationFrameWindow'
    $isDone = $false
    for ($i = 0; $i -lt 20 -and -not $isDone; $i++) {
        Start-Sleep -Seconds 1
        foreach ($window in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $byName)) {
            foreach ($element in $window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $everything)) {
                $toggle = $null
                if (-not $element.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$toggle)) { continue }
                if ($element.Current.Name -notmatch 'disturb|^Notifications') { continue }
                $isQuiet = $element.Current.Name -match 'disturb'
                Note "  setting '$($element.Current.Name)' is $($toggle.Current.ToggleState)"
                $wanted = if ($isQuiet) { 'Off' } else { 'On' }
                if ("$($toggle.Current.ToggleState)" -ne $wanted) { $toggle.Toggle(); Start-Sleep -Seconds 1; Note "  now it is $($toggle.Current.ToggleState)" }
                if ($isQuiet) { $isDone = $true }
            }
        }
    }
    $null = Save-Screenshot 'settings.png' -InLog
    Get-Process -Name SystemSettings -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Seconds 2
    Show-Notification $false
    $null = Save-Screenshot 'notification.png' -InLog
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen
    $there = Get-WindowAt ([pscustomobject]@{ X = $screen.Bounds.Width - 200; Y = $screen.WorkingArea.Bottom - 70; Width = 4; Height = 4 })
    Note "  in the corner is '$($there.Current.Name)' [$($there.Current.ClassName)]"
    if ("$($there.Current.Name) $($there.Current.ClassName)" -notmatch 'notification|CoreWindow') { throw 'the notification for the test is not shown' }
    Start-Sleep -Seconds 8
}

$app = $null; $peer = $null; $rule = $null
Start-Guard
try {
    Start-Round 'installation' 900
    $internetIp = Get-InternetIp
    $peerExe = Join-Path $env:TEMP 'tunnel-peer.exe'
    Push-Location (Join-Path $PSScriptRoot 'tunnel-peer')
    try { & go build -mod=readonly -o $peerExe . 2>&1 | ForEach-Object { Write-Host $_ } } finally { Pop-Location }
    $route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    $localIp = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
    $rule = New-NetFirewallRule -DisplayName 'CoCo VPN smoke test peer' -Direction Inbound -Protocol UDP -LocalPort 31892 -Action Allow
    Check (Install-ByHand 300) 'the installer finished'
    for ($i = 0; $i -lt 30 -and -not (Get-Process -Name $appName -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Seconds 1 }
    Start-Sleep -Seconds 5
    Get-Process -Name $appName | Stop-Process -Force
    Disable-DoNotDisturb
    foreach ($i in 1..10) {
        $case = "round $i"
        Start-Round $case 300
        try {
            $peer = Start-Peer $peerExe 31892 $true
            $conf = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
            if (-not (Test-Path -LiteralPath $conf)) { New-Item -Path $conf -Force | Out-Null }
            $app = Start-AppForService $peer.Config $localIp 'en_US' $false
            Check ((Get-TunnelPage $peer.Config.peerIp 60) -eq $peer.Config.token) "${case}: the app connected"
            Start-Sleep -Seconds ($i % 5) # the notification comes some seconds after the connection
            Show-Notification ($i % 2 -eq 0)
            $null = Save-Screenshot "tray-$i.png" -InLog
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $entry = Open-TrayMenu $app $quitTexts['en_US'].Quit
            Check ($null -ne $entry) "${case}: the tray menu opened"
            Note "  MEASURE ${case}: after $([Math]::Round($watch.Elapsed.TotalSeconds, 1)) s"
            [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
            # Again with the window hidden, and Quit taken: the way of the real test
            $window = Get-AppWindow $app
            if ([Smoke.Window]::GetFrontProcess() -ne $app.Id) { Invoke-WindowEdge $window }
            $null = [Smoke.Window]::PostMessageW($window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)
            Start-Sleep -Seconds 1
            Show-Notification ($i % 2 -eq 1)
            $watch.Restart()
            $entry = Open-TrayMenu $app $quitTexts['en_US'].Quit
            Check ($null -ne $entry) "${case}: the tray menu opened with the window hidden"
            Note "  MEASURE ${case}: with the window hidden after $([Math]::Round($watch.Elapsed.TotalSeconds, 1)) s"
            if ($entry) { Invoke-RealClick $entry; Check ($app.WaitForExit(15000)) "${case}: Quit ends the app" }
        } catch { Check $false "${case}: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)" }
        finally { Clear-BlockedApp $app $peer $internetIp; $app = $null; $peer = $null }
    }
} catch {
    Check $false "stopped: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
    if ($app -or $peer) { Clear-BlockedApp $app $peer $internetIp }
    if ($rule) { $rule | Remove-NetFirewallRule }
}
$covered = @(Get-Content -LiteralPath $report | Where-Object { $_ -match 'over the icon is' }).Count
Note "  MEASURE a notification covered the icon $covered times"
Check ($covered -ge 5) 'a notification really covered the icon, five times or more'
Stop-Guard
Show-JobNotes
if ($failures.Count) { Note "RESULT: FAILED ($($failures.Count)): $($failures -join '; ')"; exit 1 }
Note 'RESULT: PASSED'
