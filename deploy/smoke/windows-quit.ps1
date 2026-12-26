# Part of windows-tunnel.ps1: the app is closed from its tray menu while the internet is blocked. It must ask first, in
# front of everything, also when its window was hidden. Test-InstallWhileBlocked, which windows-smoke.ps1 calls last, does
# the same while the installer and the uninstaller wait for the app to be closed.

$quitTexts = @{
    'en_US' = @{ Quit = 'Quit CoCo VPN'; Close = 'Close'; Stay = 'Stay'; Open = 'Close and open the internet'; Notice = 'Disconnect and unblock the internet' }
    'fa_IR' = @{ Quit = 'خروج CoCo VPN'; Close = 'بستن'; Stay = 'می‌مانم'; Open = 'بستن و باز کردن اینترنت'; Notice = 'قطع اتصال و باز کردن اینترنت' }
}

# The taskbar and the part behind its arrow
$trayWindows = 'Shell_TrayWnd', 'TopLevelWindowForOverflowXamlIsland', 'NotifyIconOverflowWindow'

function Add-WindowType {
    Add-MouseType
    Add-Type -AssemblyName WindowsBase, UIAutomationClient, UIAutomationTypes
    if (-not ('Smoke.Window' -as [type])) {
        Add-Type -Namespace Smoke -Name Window -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool IsWindowVisible(System.IntPtr window);
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool PostMessageW(System.IntPtr window, uint message, System.IntPtr w, System.IntPtr l);
[System.Runtime.InteropServices.DllImport("user32.dll")] static extern System.IntPtr GetForegroundWindow();
[System.Runtime.InteropServices.DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(System.IntPtr window, out uint process);
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
struct ThreadInfo { public int Size, Flags; public System.IntPtr Active, Focus, Capture, MenuOwner, MoveSize, Caret; public int Left, Top, Right, Bottom; }
[System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool GetGUIThreadInfo(uint thread, ref ThreadInfo info);
public static bool IsActiveInThread(System.IntPtr window) {
    uint process; var info = new ThreadInfo(); info.Size = System.Runtime.InteropServices.Marshal.SizeOf(info);
    return GetGUIThreadInfo(GetWindowThreadProcessId(window, out process), ref info) && info.Active == window;
}
[System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)] static extern System.IntPtr FindWindowExW(System.IntPtr parent, System.IntPtr after, string type, string title);
[System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool GetWindowRect(System.IntPtr window, out Area area);
[System.Runtime.InteropServices.DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(System.IntPtr window, int what, out int value, int size);
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
public struct Area { public int Left, Top, Right, Bottom; }
// A window of Windows' own surface (notifications are such windows) that is shown at this place. UI Automation does not
// find a notification by its place: it names the window behind it.
public static System.IntPtr FindSurfaceAt(int x, int y, out Area area) {
    var window = System.IntPtr.Zero; int hidden;
    while ((window = FindWindowExW(System.IntPtr.Zero, window, "Windows.UI.Core.CoreWindow", null)) != System.IntPtr.Zero) {
        if (!IsWindowVisible(window) || !GetWindowRect(window, out area)) continue;
        if (DwmGetWindowAttribute(window, 14, out hidden, 4) == 0 && hidden != 0) continue; // DWMWA_CLOAKED
        if (x >= area.Left && x < area.Right && y >= area.Top && y < area.Bottom) return window;
    }
    area = new Area(); return System.IntPtr.Zero;
}
public static uint GetFrontProcess() { uint process; GetWindowThreadProcessId(GetForegroundWindow(), out process); return process; }
'@
    }
}

# Moves the mouse to the middle of an element, as a hand does, and clicks. Windows removes the icon of a program that has
# ended when the mouse comes over it.
function Invoke-RealClick($area, [switch]$Right) {
    $x = [int]($area.X + $area.Width / 2); $y = [int]($area.Y + $area.Height / 2)
    for ($i = 8; $i -ge 0; $i--) { $null = [Smoke.Mouse]::SetCursorPos($x - 3 * $i, $y - $i); Start-Sleep -Milliseconds 25 }
    Start-Sleep -Milliseconds 200
    $down = if ($Right) { 8 } else { 2 }
    [Smoke.Mouse]::mouse_event($down, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 60
    [Smoke.Mouse]::mouse_event(2 * $down, 0, 0, 0, [UIntPtr]::Zero)
}

# What $filter lets through on the right half of the taskbar and in the part behind its arrow.
function Find-OnTaskbar([scriptblock]$filter) {
    $everything = [System.Windows.Automation.Condition]::TrueCondition
    $middle = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Width / 2
    foreach ($bar in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $everything)) {
        if ($bar.Current.ClassName -notin $trayWindows) { continue }
        $bar.FindAll([System.Windows.Automation.TreeScope]::Descendants, $everything) | Where-Object $filter |
            ForEach-Object { $_.Current.BoundingRectangle } | Where-Object { $_.Width -gt 0 -and $_.X -gt $middle }
    }
}

# Windows shows a notification above the part behind the arrow, and a right click meant for an icon opens its menu, which
# keeps it there. This waits until the notification has gone, and presses its cross when it stays. The part behind the arrow
# may have closed meanwhile, so the answer is no when it had to wait, and the caller looks for the icons again.
function Wait-Reachable($area) {
    $x = [int]($area.X + $area.Width / 2); $y = [int]($area.Y + $area.Height / 2)
    $place = New-Object Smoke.Window+Area
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $watch.Elapsed.TotalSeconds -lt 12; $i++) {
        $window = [Smoke.Window]::FindSurfaceAt($x, $y, [ref]$place)
        if ($window -eq [IntPtr]::Zero) {
            if ($i -eq 0) { return $true }
            Note "  it has gone after $([int]$watch.Elapsed.TotalSeconds) s"
            return $false
        }
        try {
            $element = [System.Windows.Automation.AutomationElement]::FromHandle($window)
            if ($i -eq 0) {
                Note "  over the icon is '$($element.Current.Name)' at $($place.Left),$($place.Top) to $($place.Right),$($place.Bottom)"
                [System.Windows.Forms.SendKeys]::SendWait('{ESC}') # its menu, from a click that came too early
            }
            if ($i -ge 7) {
                $isCross = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::AutomationIdProperty), 'DismissButton'
                $cross = $element.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $isCross)
                if ($cross) { Note '  pressing its cross'; Invoke-RealClick $cross.Current.BoundingRectangle } else { Note '  its cross was not found' }
            }
        } catch { Write-Host "  the notification: $($_.Exception.Message)" } # it can go while it is read
        $null = [Smoke.Mouse]::SetCursorPos(500, 5) # a notification stays while the mouse is on it
        Start-Sleep -Seconds 1
    }
    return $false
}

# Opens the app's tray menu with a right click on its icon and returns where the entry $text is. The icon has no name for
# UI Automation, and icons of programs that were ended by force can still be there, so it tries them one after another.
function Open-TrayMenu([System.Diagnostics.Process]$app, [string]$text) {
    $isIcon = { $_.Current.AutomationId -eq 'NotifyItemIcon' -and ($_.Current.Name -match '^CoCo' -or -not $_.Current.Name.Trim()) }
    $ofApp = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ProcessIdProperty), $app.Id
    $byName = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::NameProperty), $text
    $next = 0
    $watch = [System.Diagnostics.Stopwatch]::StartNew() # the machine may be offline meanwhile
    for ($try = 0; $watch.Elapsed.TotalSeconds -lt 30; $try++) {
        $icons = @(Find-OnTaskbar $isIcon)
        if ($icons.Count -eq 0) {
            $arrow = @(Find-OnTaskbar { $_.Current.Name -match 'hidden icons' })
            if ($arrow.Count) { Invoke-RealClick $arrow[0] }
            Start-Sleep -Seconds 2
            $icons = @(Find-OnTaskbar $isIcon)
            if ($icons.Count -eq 0) { Note "  try $($try + 1): no icon to click"; continue }
        }
        if ($next -ge $icons.Count) { $next = 0 }
        if (-not (Wait-Reachable $icons[$next])) { Note "  try $($try + 1): no click, because the icon was covered"; continue }
        Invoke-RealClick $icons[$next] -Right
        for ($i = 0; $i -lt 4; $i++) {
            Start-Sleep -Milliseconds 300
            foreach ($window in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofApp)) {
                $entry = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $byName)
                if ($entry -and $entry.Current.BoundingRectangle.Width -gt 0) {
                    Note "  the tray menu opened at try $($try + 1), icon $($next + 1) of $($icons.Count)"
                    return $entry.Current.BoundingRectangle
                }
            }
        }
        Note "  try $($try + 1): no menu after the right click on icon $($next + 1) of $($icons.Count)"
        # An icon that is gone now has left its place to the next one.
        if (@(Find-OnTaskbar $isIcon).Count -ge $icons.Count) { $next++ }
    }
    $null = Save-Screenshot 'quit-no-menu.png' -InLog
    Note '  the tray menu of the app did not open'
    return $null
}

# Hides the window as its close button does, and takes Quit in the tray menu. The window has to come to the front by itself.
function Invoke-TrayQuit([System.Diagnostics.Process]$app, [IntPtr]$window, [string]$language, [string]$case, [string]$picture) {
    $texts = $quitTexts[$language]
    # Only with the window in front does the app take this message for its own close button.
    if ([Smoke.Window]::GetFrontProcess() -ne $app.Id) { Invoke-WindowEdge $window }
    $null = [Smoke.Window]::PostMessageW($window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero) # WM_CLOSE
    Start-Sleep -Seconds 2
    Check (-not $app.HasExited -and -not [Smoke.Window]::IsWindowVisible($window)) "${case}: the window is hidden and the app runs on"
    $entry = Open-TrayMenu $app $texts.Quit
    Check ($null -ne $entry) "${case}: the tray menu has '$($texts.Quit)'"
    if ($null -eq $entry) { return $false }
    Invoke-RealClick $entry
    Start-Sleep -Seconds 2
    # Before anything else here touches the window.
    $front = [Smoke.Window]::GetFrontProcess()
    $null = Save-Screenshot $picture -InLog
    Check (-not $app.HasExited) "${case}: the app does not close without asking"
    if ($app.HasExited) { return $false }
    Check ([Smoke.Window]::IsWindowVisible($window)) "${case}: Quit in the tray shows the window"
    Check ($front -eq $app.Id) "${case}: the window is in front, with the keyboard (process $front, the app is $($app.Id))"
    $isAsked = (Test-AppText $app $texts.Stay) -and (Test-AppText $app $texts.Open)
    Check $isAsked "${case}: the app asks, with both answers"
    return $isAsked
}

# The empty end of the taskbar takes the front from every window.
function Invoke-EmptyTaskbar {
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen
    Invoke-RealClick ([pscustomobject]@{ X = 30; Y = $screen.WorkingArea.Bottom + 10; Width = 4; Height = 4 })
    Start-Sleep -Seconds 1
}

# A click on the empty edge of the window, as a user goes to it.
function Invoke-WindowEdge([IntPtr]$window) {
    $corner = New-Object Smoke.Mouse+Point
    $null = [Smoke.Mouse]::ClientToScreen($window, [ref]$corner)
    Invoke-RealClick ([pscustomobject]@{ X = $corner.X + 4; Y = 60; Width = 4; Height = 4 })
    Start-Sleep -Seconds 1
}

# The user has used the window and then went to another one. Not covered: a window that was never in front since the start.
function Set-Behind([System.Diagnostics.Process]$app, [IntPtr]$window, [string]$case) {
    Invoke-WindowEdge $window
    Check ([Smoke.Window]::GetFrontProcess() -eq $app.Id) "${case}: a click brings the app's window to the front"
    Invoke-EmptyTaskbar
    Check ([Smoke.Window]::GetFrontProcess() -ne $app.Id -and -not [Smoke.Window]::IsActiveInThread($window)) "${case}: then another window is in front"
}

# Where the app shows this button, or nothing.
function Find-AppButton([System.Diagnostics.Process]$app, [string]$text) {
    $ofApp = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ProcessIdProperty), $app.Id
    $byName = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::NameProperty), $text
    foreach ($window in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofApp)) {
        $button = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $byName)
        if ($button -and -not $button.Current.IsOffscreen) { return $button.Current.BoundingRectangle }
    }
}

# Another program asks the window to close while it is not in front, as "Close window" in the taskbar does. The app must ask,
# too. Windows may keep the window behind the one in front, and the question comes when the user goes to the window.
function Test-CloseFromOutside([System.Diagnostics.Process]$app, [IntPtr]$window, [string]$case, [string]$answer) {
    $texts = $quitTexts['en_US']
    Set-Behind $app $window $case
    $null = [Smoke.Window]::PostMessageW($window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero) # WM_CLOSE
    Start-Sleep -Seconds 2
    # Before anything else here touches the window.
    $isFront = -not $app.HasExited -and [Smoke.Window]::GetFrontProcess() -eq $app.Id
    $null = Save-Screenshot "quit-from-outside-$($answer.ToLower()).png" -InLog
    $isAsked = -not $app.HasExited -and (Test-AppText $app $texts.Stay) -and (Test-AppText $app $texts.Open)
    $focus = try { [System.Windows.Automation.AutomationElement]::FocusedElement.Current } catch { }
    $hasFocus = $focus -and $focus.ProcessId -eq $app.Id -and $focus.Name -eq $texts.Stay
    Note "  MEASURE after a close from outside: window visible $([Smoke.Window]::IsWindowVisible($window)), in front $isFront, question shown $isAsked, keyboard on '$($texts.Stay)' $([bool]$hasFocus)"
    Check (-not $app.HasExited -and [Smoke.Window]::IsWindowVisible($window)) "${case}: closed from outside, the app stays and shows its window"
    if ($app.HasExited) { return $false }
    # When Windows keeps it behind, the user goes to it with the mouse: to an answer if the question is there, because a click
    # beside the question closes it. That click has to reach the answer.
    $isClicked = $isAsked -and -not $isFront
    if ($isClicked) {
        $area = Find-AppButton $app $texts[$answer]
        if ($area) { Invoke-RealClick $area }
        Check ($null -ne $area) "${case}: closed from outside, the app asks, and '$($texts[$answer])' can be clicked"
    } else {
        if (-not $isFront) { Invoke-WindowEdge $window }
        Check ([Smoke.Window]::GetFrontProcess() -eq $app.Id) "${case}: the app's window is in front"
        Check ((Test-AppText $app $texts.Stay) -and (Test-AppText $app $texts.Open)) "${case}: closed from outside, the app asks"
        Check (Invoke-AppButton $app $texts[$answer]) "${case}: '$($texts[$answer])' can be pressed"
    }
    Start-Sleep -Seconds 1
    if ($answer -eq 'Stay') { Check (-not $app.HasExited -and [Smoke.Window]::GetFrontProcess() -eq $app.Id -and -not (Find-AppButton $app $texts.Stay)) "${case}: after '$($texts.Stay)' the app is in front without the question" }
    return $answer -eq 'Stay' -and -not $app.HasExited
}

# The same while the internet is open: the app ends, as before.
function Test-CloseWhileOpen([System.Diagnostics.Process]$app, [string]$case) {
    Add-WindowType
    $window = Get-AppWindow $app
    Set-Behind $app $window "$case, with the internet open"
    $null = [Smoke.Window]::PostMessageW($window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero) # WM_CLOSE
    Check ($app.WaitForExit(15000)) "${case}: closed from outside with the internet open, the app ends"
}

# The app is connected with the kill switch on, and then its tunnel ends: the internet is blocked and the message is closed.
function Start-BlockedApp($config, [string]$localIp, [string]$language, [string]$internetIp, [string]$case) {
    Add-WindowType
    $conf = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
    if (-not (Test-Path -LiteralPath $conf)) { New-Item -Path $conf -Force | Out-Null }
    $app = Start-AppForService $config $localIp $language $true
    Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${case}: the app connected"
    Start-Sleep -Seconds 3
    # Still online: this also clears away the icons of programs that have ended.
    $null = Open-TrayMenu $app $quitTexts[$language].Quit
    [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
    Note "  state: '$((Get-CimInstance Win32_SystemDriver -Filter "Name = 'CoCoVPNSplitTunnel'").State)', $("$((Get-ItemProperty -LiteralPath $conf).appsSplitTunnelingEnabled)" -eq 'true')"
    @(Get-CimInstance Win32_Service -Filter "$tunnelServiceFilter AND State = 'Running'") | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    $null = Wait-TunnelGone
    Check (Invoke-AppButton $app $quitTexts[$language].Close) "${case}: the error message can be closed"
    Start-Sleep -Seconds 1
    Check (-not (Test-Internet $internetIp)) "${case}: the internet is blocked"
    return $app
}

function Get-AppWindow([System.Diagnostics.Process]$app) {
    $app.Refresh()
    $window = $app.MainWindowHandle
    # The window is taller than the runner's screen: its lower end, where the question is, goes above the taskbar, without
    # giving the window the focus.
    $title = New-Object Smoke.Mouse+Point
    $null = [Smoke.Mouse]::SetWindowPos($window, [IntPtr]::Zero, 0, 0, 0, 0, 0x15)
    $null = [Smoke.Mouse]::ClientToScreen($window, [ref]$title)
    $top = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea.Bottom - 800 - $title.Y
    $null = [Smoke.Mouse]::SetWindowPos($window, [IntPtr]::Zero, 0, [Math]::Min(0, $top), 0, 0, 0x15)
    return $window
}

# Whatever has gone wrong before: no app, no tunnel, and the internet open.
function Clear-BlockedApp($app, $peer, [string]$internetIp) {
    if ($app -and -not $app.HasExited) { $app.Kill(); Wait-Exit $app }
    Stop-Peer $peer
    Remove-ItemProperty -LiteralPath 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf' -Name 'killSwitchEnabled' -ErrorAction SilentlyContinue
    if ((Get-TunnelServiceCount) -gt 0) {
        try { $service = Connect-Service; Send-Service $service @{ type = 'deactivate' }; $null = Wait-TunnelGone; $service.Pipe.Dispose() } catch { Note "  $($_.Exception.Message)" }
    }
    if (-not (Wait-Internet $internetIp 15)) {
        Note '  the internet did not come back: ending the service'
        Stop-ServiceProcesses
    }
}

function Test-QuitWhileBlocked([string]$name, [string]$peerExe, [string]$localIp, [int]$port) {
    foreach ($language in 'en_US', 'fa_IR') {
        $case = "$name, $language"
        Start-Round $case
        $texts = $quitTexts[$language]
        $internetIp = Get-InternetIp
        $peer = $null; $app = $null; $watchdog = $null; $probe = $null
        try {
            $watchdog = Start-Watchdog 240
            $peer = Start-Peer $peerExe $port $true
            $app = Start-BlockedApp $peer.Config $localIp $language $internetIp $case
            $probe = Start-Probe $internetIp
            $window = Get-AppWindow $app
            if (Invoke-TrayQuit $app $window $language $case "quit-question-$language.png") {
                Check (Invoke-AppButton $app $texts.Stay) "${case}: '$($texts.Stay)' can be pressed"
                Start-Sleep -Seconds 3
                Check (-not $app.HasExited) "${case}: the app stays"
                Check (Test-AppText $app $texts.Notice) "${case}: the notice is still there"
                Check (-not (Test-Internet $internetIp)) "${case}: the internet is still blocked"
                $null = Save-Screenshot "quit-stay-$language.png" -InLog
                $isAsked = Invoke-TrayQuit $app $window $language "$case, the second time" "quit-again-$language.png"
                $state = Stop-Probe $probe
                $probe = $null
                Check ($state.Tries -gt 0 -and $state.Successes -eq 0) "${case}: nothing answered from the internet until the user opened it"
                if ($isAsked) {
                    Check (Invoke-AppButton $app $texts.Open) "${case}: '$($texts.Open)' can be pressed"
                    Check ($app.WaitForExit(15000)) "${case}: the app has closed"
                    Check (Wait-Internet $internetIp 15) "${case}: the internet is open after that"
                }
            }
            Check (-not $watchdog.HasExited) "${case}: the watchdog was not needed"
        } catch {
            Check $false "${case}: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
        } finally {
            if ($probe) { $null = Stop-Probe $probe }
            Clear-BlockedApp $app $peer $internetIp
            if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
        }
        if ($language -eq 'en_US') {
            Start-Round 'a break with the internet open' 120
            Wait-OnlineBreak
        }
    }
}

# Clicks through the pages of the installer or the uninstaller, and of the uninstaller that the installer starts, until
# $program closes. When it says that the app is still active, $closeApp runs once; Retry comes after that.
function Invoke-SetupPages([System.Diagnostics.Process]$program, [int]$seconds, [scriptblock]$closeApp) {
    $everything = [System.Windows.Automation.Condition]::TrueCondition
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $state = [pscustomobject]@{ Finished = $false; Asked = $false; SecondsAfter = 0 }
    $names = @()
    while ($watch.Elapsed.TotalSeconds -lt $seconds -and -not $program.HasExited) {
        Start-Sleep -Seconds 1
        $button = $null
        try {
            $programs = @($program.Id) + @(Get-Process -Name 'maintenancetool' -ErrorAction SilentlyContinue | ForEach-Object Id)
            $elements = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $everything) |
                Where-Object { $_.Current.ProcessId -in $programs } | ForEach-Object { $_.FindAll([System.Windows.Automation.TreeScope]::Descendants, $everything) })
            $names = @($elements | Where-Object { $_.Current.Name } | ForEach-Object { $_.Current.Name })
            foreach ($wanted in '^Retry$', '^OK$', '^Yes$', '^Finish$', '^Install$', '^Uninstall$', '^Next') {
                $button = $elements | Where-Object {
                    $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button -and ($_.Current.Name -replace '&') -match $wanted -and
                    $_.Current.IsEnabled -and -not $_.Current.IsOffscreen } | Select-Object -First 1
                if ($button) { break }
            }
            $text = if ($button) { $button.Current.Name -replace '&' }
        } catch { Write-Host "  setup window: $($_.Exception.Message)"; continue } # pages change while they are read
        if (-not $button) { continue }
        if ($text -eq 'Retry' -and -not $state.Asked) {
            $state.Asked = $true
            $null = Save-Screenshot 'setup-app-active.png' -InLog
            & $closeApp
            $watch.Restart()
        }
        Note "  setup: pressing '$text'"
        try { $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() } catch { Write-Host "  setup window: $($_.Exception.Message)" }
    }
    $state.SecondsAfter = [int]$watch.Elapsed.TotalSeconds
    $state.Finished = $program.HasExited
    if (-not $program.HasExited) {
        Note "  it is still open and shows: $($names -join ' | ')"
        $null = Save-Screenshot 'setup-stuck.png' -InLog
        $program.Kill()
    }
    return $state
}

# On the command line nobody can answer, so both refuse at once: they do not wait, and the app and the block stay.
function Test-CommandLineWhileBlocked([System.Diagnostics.Process]$app, [string]$internetIp, [string]$name) {
    $runs = [ordered]@{
        'install-blocked' = @($InstallerPath, @('install', '--root', "`"$cocoDir`"", '--accept-licenses', '--default-answer', '--confirm-command'))
        'uninstall-blocked' = @((Join-Path $cocoDir 'maintenancetool.exe'), @('purge', '--default-answer', '--confirm-command'))
    }
    # The first one is a failed installation, the second one a run of the maintenance tool that changes nothing.
    foreach ($run in $runs.Keys) {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $exit = Run $run $runs[$run][0] $runs[$run][1] 30 # -1 when it has not ended by then
        Check ($exit -notin 0, -1) "${name}, ${run} on the command line: it refuses and ends by itself (exit code $exit, $([int]$watch.Elapsed.TotalSeconds) s)"
        Check (-not $app.HasExited -and (Test-Path -LiteralPath $appExe)) "${name}, ${run} on the command line: the app is still there and runs"
        Check (-not (Test-Internet $internetIp)) "${name}, ${run} on the command line: the internet is still blocked"
        $watch.Restart()
        Test-FolderRights $cocoDir "${name}, after ${run}"
        Note "  the reading took $([Math]::Round($watch.Elapsed.TotalSeconds, 1)) s"
    }
}

# The app sits in the tray with the internet blocked when the user installs CoCo again, or uninstalls it. Both ask for the
# app to be closed; Quit in the tray asks its question, and after the answer both go on without another wait.
function Test-InstallWhileBlocked {
    $name = 'installed while blocked'
    Start-Round $name 600
    $internetIp = Get-InternetIp
    $peerExe = Join-Path $env:TEMP 'tunnel-peer.exe'
    $route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    $localIp = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
    $rule = New-NetFirewallRule -DisplayName 'CoCo VPN smoke test peer' -Direction Inbound -Protocol UDP -LocalPort 31892 -Action Allow
    $peer = $null; $app = $null; $watchdog = $null
    try {
        Check (Install-ByHand 300) "${name}: the installer finished"
        $script:InstallRoot = $cocoDir
        $script:appExe = Join-Path $cocoDir "$appName.exe"
        foreach ($step in 'installing again', 'uninstalling') {
            $case = "$name, $step"
            for ($i = 0; $i -lt 30 -and -not (Get-Process -Name $appName -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Seconds 1 }
            Start-Sleep -Seconds 5
            Check ((Get-Service -Name $serviceName).Status -eq 'Running') "${case}: the installer started the service"
            $running = Get-Process -Name $appName -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($running -and $step -eq 'uninstalling') { Test-CloseWhileOpen $running $case }
            Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
            Wait-OnlineBreak

            Enable-Logs
            $watchdog = Start-Watchdog 600
            $peer = Start-Peer $peerExe 31892 $true
            $app = Start-BlockedApp $peer.Config $localIp 'en_US' $internetIp $case
            # An app is still chosen from Test-AppsBesideAmnezia, and AmneziaVPN is gone.
            Test-NoAppDriver $case -AppChosen
            $window = Get-AppWindow $app
            if ($step -eq 'installing again') {
                Test-CommandLineWhileBlocked $app $internetIp $name
                # A break before the windows of the installer, so that the machine is not offline for too long in a row.
                Clear-BlockedApp $app $peer $internetIp
                $peer = $null
                Wait-OnlineBreak
                $peer = Start-Peer $peerExe 31892 $true
                $app = Start-BlockedApp $peer.Config $localIp 'en_US' $internetIp $case
                $window = Get-AppWindow $app
            }
            $file = if ($step -eq 'uninstalling') { Join-Path $cocoDir 'maintenancetool.exe' } else { $InstallerPath }
            $setup = Start-Process -FilePath $file -PassThru
            $state = Invoke-SetupPages $setup 180 {
                Check (-not (Test-Internet $internetIp)) "${case}: the internet is still blocked while it waits"
                # The second time the answer comes on this way, the first time in the tray.
                $answer = if ($step -eq 'uninstalling') { 'Open' } else { 'Stay' }
                if ((Test-CloseFromOutside $app $window $case $answer) -and (Invoke-TrayQuit $app $window 'en_US' $case "quit-$($step -replace ' ', '-').png")) {
                    Check (Invoke-AppButton $app $quitTexts['en_US'].Open) "${case}: the answer can be pressed"
                }
                $isClosed = $app.WaitForExit(15000)
                Check $isClosed "${case}: the app has closed"
                if (-not $isClosed) { $app.Kill() } # so that the rest does not go on offline
                Check (Wait-Internet $internetIp 15) "${case}: the internet is open after that"
            }
            Check $state.Asked "${case}: it asks for the app to be closed"
            Check $state.Finished "${case}: it finished"
            if ($step -eq 'installing again') { Test-FolderRights $cocoDir "${case}, afterwards" }
            Note "  MEASURE seconds of $step after the app has closed: $($state.SecondsAfter)"
            Check (Test-Internet $internetIp) "${case}: the internet is open at the end"
            Stop-Peer $peer
            $peer = $null
            $watchdog.Kill()
        }
        # The uninstaller's own program goes a moment after its window.
        for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath $appExe); $i++) { Start-Sleep -Seconds 1 }
        Check ($null -eq (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)) "${name}: the service is removed at the end"
        Check (-not (Test-Path -LiteralPath $appExe)) "${name}: the app is removed at the end"
    } catch {
        Check $false "${name}: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
    } finally {
        Clear-BlockedApp $app $peer $internetIp
        Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
        if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
        $rule | Remove-NetFirewallRule
    }
}
