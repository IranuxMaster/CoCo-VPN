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

# A notification from another icon, sent the way the app sends its own.
function Show-Notification {
    if (-not $script:other) {
        $script:other = New-Object System.Windows.Forms.NotifyIcon
        $script:other.Icon = [System.Drawing.SystemIcons]::Information
        $script:other.Text = 'Another program'
        $script:other.Visible = $true
        Start-Sleep -Seconds 1
    }
    $script:other.ShowBalloonTip(10000, 'Another program', "A notification for the test $(Get-Date -Format HH:mm:ss)", 'Info')
    $corner = $null
    for ($k = 0; $k -lt 12; $k++) {
        Start-Sleep -Milliseconds 400
        $corner = Get-WindowInCorner
        if ($corner -match 'notification') { break }
    }
    Write-Host "  in the corner after $($k + 1) looks: $corner"
}

function Get-WindowInCorner {
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen
    $place = New-Object Smoke.Window+Area
    $window = [Smoke.Window]::FindSurfaceAt($screen.Bounds.Width - 100, $screen.WorkingArea.Bottom - 60, [ref]$place)
    if ($window -eq [IntPtr]::Zero) { return 'nothing' }
    $element = [System.Windows.Automation.AutomationElement]::FromHandle($window)
    $buttons = $element.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object { "$($_.Current.AutomationId)='$($_.Current.Name)'" }
    "'$($element.Current.Name)' with $($buttons -join ', ')"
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
    Show-Notification
    $null = Save-Screenshot 'notification.png' -InLog
    Start-Sleep -Seconds 8
}

$app = $null; $peer = $null; $rule = $null; $other = $null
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
            Write-Host "  in the corner: $(Get-WindowInCorner)"
            if ($i % 2 -eq 0) { Show-Notification }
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
            Show-Notification
            if ($i % 3 -eq 0) { # its menu is open, as after a click that came too early: it stays until the cross is pressed
                $bounds = [System.Windows.Forms.Screen]::PrimaryScreen
                Invoke-RealClick ([pscustomobject]@{ X = $bounds.Bounds.Width - 200; Y = $bounds.WorkingArea.Bottom - 60; Width = 4; Height = 4 }) -Right
                Start-Sleep -Seconds 1
                $null = Save-Screenshot "menu-$i.png" -InLog
            }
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
    if ($script:other) { $script:other.Dispose() }
    if ($rule) { $rule | Remove-NetFirewallRule }
}
$covered = @(Get-Content -LiteralPath $report | Where-Object { $_ -match 'over the icon is' }).Count
Note "  MEASURE a notification covered the icon $covered times"
Check ($covered -ge 5) 'a notification really covered the icon, five times or more'
Stop-Guard
Show-JobNotes
if ($failures.Count) { Note "RESULT: FAILED ($($failures.Count)): $($failures -join '; ')"; exit 1 }
Note 'RESULT: PASSED'
