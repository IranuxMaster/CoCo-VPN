# A measuring round, never merged: how other programs end the installed app, and what becomes of a blocked internet.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
$InstallRoot = Join-Path $env:ProgramFiles 'CoCo VPN'
$cocoDir = $InstallRoot
$serviceName = 'CoCoVPN-service'
$appName = 'CoCoVPN'
$appExe = Join-Path $InstallRoot 'CoCoVPN.exe'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$InstallerPath = (Resolve-Path -LiteralPath $InstallerPath).Path
$report = Join-Path $OutputDirectory 'close.txt'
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
Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices; using System.Text;
public static class CloseTrial {
    [StructLayout(LayoutKind.Sequential)] struct Info { public int size; public int flags; public IntPtr active, focus, capture, menuOwner, moveSize, caret; public int left, top, right, bottom; }
    delegate bool Each(IntPtr window, IntPtr data);
    [DllImport("user32.dll")] static extern bool EnumWindows(Each each, IntPtr data);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll")] static extern bool GetGUIThreadInfo(uint thread, ref Info info);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr window, StringBuilder text, int length);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr window, StringBuilder text, int length);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr window);
    [StructLayout(LayoutKind.Sequential)] public struct Area { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr window, out Area area);
    static string Name(IntPtr w) { var t = new StringBuilder(200); GetWindowTextW(w, t, 200); var c = new StringBuilder(200); GetClassNameW(w, c, 200); return "'" + t + "' [" + c + "]"; }
    public static string Describe(IntPtr w) { return w == IntPtr.Zero ? "none" : Name(w); }
    public static IntPtr Active(IntPtr window) { uint p; var info = new Info(); info.size = Marshal.SizeOf(info); return GetGUIThreadInfo(GetWindowThreadProcessId(window, out p), ref info) ? info.active : new IntPtr(-1); }
    // Every top-level window of the program, the hidden ones too, as taskkill finds them.
    public static List<IntPtr> Windows(int process) { var all = new List<IntPtr>(); EnumWindows((w, d) => { uint p; GetWindowThreadProcessId(w, out p); if (p == process) all.Add(w); return true; }, IntPtr.Zero); return all; }
}
'@

function Find-MainWindow([System.Diagnostics.Process]$app) {
    foreach ($window in [CloseTrial]::Windows($app.Id)) { if ([CloseTrial]::Describe($window) -match "^'CoCo VPN' \[Qt.*QWindow") { return $window } }
    return [IntPtr]::Zero
}

function Write-State([System.Diagnostics.Process]$app, [IntPtr]$window, [string]$when) {
    if ($app.HasExited) { Note "  MEASURE ${when}: the app has ended"; return }
    $front = [CloseTrial]::GetForegroundWindow()
    $active = if ($window -ne [IntPtr]::Zero) { [CloseTrial]::Active($window) } else { [IntPtr]::Zero }
    Note "  MEASURE ${when}: window visible $([CloseTrial]::IsWindowVisible($window)), active in its thread $($window -ne [IntPtr]::Zero -and $active -eq $window) ($([CloseTrial]::Describe($active))), in front $($front -eq $window) ($([CloseTrial]::Describe($front)))"
}

function Start-Case([string]$kind, [bool]$isBlocked, [string]$case) {
    $script:peer = Start-Peer $peerExe 31892 $true
    # Another window gets the front first, by a hand's click, so that Windows does not give it to the app that starts.
    if ($kind -ne 'a') { Invoke-EmptyTaskbar }
    $conf = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
    if (-not (Test-Path -LiteralPath $conf)) { New-Item -Path $conf -Force | Out-Null }
    Set-ItemProperty -LiteralPath $conf -Name 'startMinimized' -Value "$($kind -eq 'c')".ToLowerInvariant()
    $more = if ($kind -eq 'c') { @('--autostart') } else { @() }
    $script:app = Start-AppForService $peer.Config $localIp 'en_US' $isBlocked $more
    Check ((Get-TunnelPage $peer.Config.peerIp 60) -eq $peer.Config.token) "${case}: the app connected"
    Start-Sleep -Seconds 2
    if ($isBlocked) {
        @(Get-CimInstance Win32_Service -Filter "$tunnelServiceFilter AND State = 'Running'") | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
        $null = Wait-TunnelGone
        if ($kind -ne 'c') { Check (Invoke-AppButton $app 'Close') "${case}: the error message can be closed" }
        Start-Sleep -Seconds 1
        Check (-not (Test-Internet $internetIp)) "${case}: the internet is blocked"
    }
    $window = Find-MainWindow $app
    Note "  windows of the app: $(([CloseTrial]::Windows($app.Id) | ForEach-Object { "$([CloseTrial]::Describe($_))$(if ([CloseTrial]::IsWindowVisible($_)) { ' visible' })" }) -join ', ')"
    if ($kind -ne 'c') { $null = Get-AppWindow $app }
    if ($kind -eq 'a') {
        $corner = New-Object Smoke.Mouse+Point
        $null = [Smoke.Mouse]::ClientToScreen($window, [ref]$corner)
        Invoke-RealClick ([pscustomobject]@{ X = $corner.X + 4; Y = 60; Width = 4; Height = 4 })
        Start-Sleep -Seconds 1
        Write-State $app $window "$case, clicked"
        Invoke-EmptyTaskbar
    }
    return $window
}

function Stop-Case([bool]$isBlocked) {
    Clear-BlockedApp $app $peer $internetIp
    $script:app = $null; $script:peer = $null
    if ($isBlocked) { Wait-OnlineBreak }
}

# What the installer or the uninstaller shows now.
function Get-Setup([System.Diagnostics.Process]$setup) {
    @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.ProcessId -eq $setup.Id } | ForEach-Object { $_.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) })
}
function Wait-Active([System.Diagnostics.Process]$setup, [int]$seconds) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $seconds -and -not $setup.HasExited) {
        try {
            $text = Get-Setup $setup | Where-Object { $_.Current.Name -match 'is active' } | Select-Object -First 1
            if ($text) { return $text.Current.Name }
        } catch { Write-Host "  setup window: $($_.Exception.Message)" }
        Start-Sleep -Milliseconds 500
    }
    return ''
}
function Invoke-Retry([System.Diagnostics.Process]$setup) {
    $button = Get-Setup $setup | Where-Object { $_.Current.Name -match '^&?Retry$' } | Select-Object -First 1
    if ($button) { $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke(); Start-Sleep -Seconds 2 }
}

$stay = $quitTexts['en_US'].Stay; $open = $quitTexts['en_US'].Open
function Send-Close([IntPtr]$window) { $null = [Smoke.Window]::PostMessageW($window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero) }

# How often the app shows a text now.
function Get-TextCount([string]$text) {
    $ofApp = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ProcessIdProperty), $app.Id
    try {
        return @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofApp) |
            ForEach-Object { $_.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) } |
            Where-Object { $_.Current.Name -eq $text -and -not $_.Current.IsOffscreen -and $_.GetSupportedPatterns() -contains [System.Windows.Automation.InvokePattern]::Pattern }).Count
    } catch { Note "  reading the window: $($_.Exception.Message)"; return -1 }
}

# As the user starts it from the desktop: the window comes back.
function Show-Again([IntPtr]$window, [string]$case) {
    $null = Start-Process -FilePath $appExe -WorkingDirectory $InstallRoot -PassThru
    Start-Sleep -Seconds 3
    Check ([CloseTrial]::IsWindowVisible($window)) "${case}: started again, the window is back"
}

function Test-GoesToTray([IntPtr]$window, [bool]$isBlocked, [string]$case) {
    Start-Sleep -Seconds 2
    Write-State $app $window "$case, after"
    Check (-not $app.HasExited -and -not [CloseTrial]::IsWindowVisible($window)) "${case}: the app goes to the tray and runs on"
    if ($isBlocked) { Check (-not (Test-Internet $internetIp)) "${case}: the internet is still blocked" }
}

# A real click on the X of the title bar, which the other cases leave above the screen.
function Invoke-X([IntPtr]$window, [string]$case) {
    $null = [Smoke.Mouse]::SetWindowPos($window, [IntPtr]::Zero, 0, 0, 0, 0, 0x15)
    Start-Sleep -Milliseconds 500
    # The whole window with its title bar: UI Automation gives only what is inside.
    $area = New-Object CloseTrial+Area
    $null = [CloseTrial]::GetWindowRect($window, [ref]$area)
    Write-State $app $window "$case, before"
    $null = Save-Screenshot "close-$($case -replace '[^A-Za-z0-9]+', '-').png" -InLog
    Invoke-RealClick ([pscustomobject]@{ X = $area.Right - 34; Y = $area.Top + 14; Width = 4; Height = 4 })
}

# As Get-AppWindow, which does not find a hidden window: the lower end, where the question is, above the taskbar.
function Set-Place([IntPtr]$window) {
    $title = New-Object Smoke.Mouse+Point
    $null = [Smoke.Mouse]::SetWindowPos($window, [IntPtr]::Zero, 0, 0, 0, 0, 0x15)
    $null = [Smoke.Mouse]::ClientToScreen($window, [ref]$title)
    $null = [Smoke.Mouse]::SetWindowPos($window, [IntPtr]::Zero, 0, [Math]::Min(0, [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea.Bottom - 800 - $title.Y), 0, 0, 0x15)
}

# After a close from outside: the question, first as it stands there, then as the user finds it, and the answer.
function Test-Question([IntPtr]$window, [string]$case, [string]$answer) {
    Start-Sleep -Seconds 2
    $null = Save-Screenshot "close-$($case -replace '[^A-Za-z0-9]+', '-').png" -InLog
    Write-State $app $window "$case, after"
    if ($app.HasExited) { Check $false "${case}: the app is still there"; return }
    $count = Get-TextCount $stay
    Note "  MEASURE RESULT ${case}: window visible $([CloseTrial]::IsWindowVisible($window)), questions in sight $count, in front $([Smoke.Window]::GetFrontProcess() -eq $app.Id)"
    Check ([CloseTrial]::IsWindowVisible($window)) "${case}: the window is in sight"
    if ([Smoke.Window]::GetFrontProcess() -ne $app.Id) {
        $title = if ($count -gt 0) {
            [System.Windows.Automation.AutomationElement]::FromHandle($window).FindFirst([System.Windows.Automation.TreeScope]::Descendants,
                (New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::NameProperty), 'Close CoCo VPN?')) }
        if ($title) { Invoke-RealClick $title.Current.BoundingRectangle; Start-Sleep -Seconds 1 } else { Invoke-WindowEdge $window }
    }
    Check ((Get-TextCount $stay) -eq 1 -and (Get-TextCount $open) -eq 1) "${case}: one question, with both answers"
    $focus = try { [System.Windows.Automation.AutomationElement]::FocusedElement.Current } catch { }
    Check ($focus -and $focus.ProcessId -eq $app.Id -and $focus.Name -eq $stay) "${case}: the keyboard is on '$stay' (it is on '$($focus.Name)')"
    Check (-not (Test-Internet $internetIp)) "${case}: the internet is still blocked"
    if ($answer -eq 'Stay') {
        Check (Invoke-AppButton $app $stay) "${case}: '$stay' can be pressed"
        Start-Sleep -Seconds 1
        Check (-not $app.HasExited -and (Get-TextCount $stay) -eq 0) "${case}: the app stays and the question is gone"
        Check (-not (Test-Internet $internetIp)) "${case}: the internet is blocked after '$stay'"
    } elseif ($answer -eq 'Open') {
        Check (Invoke-AppButton $app $open) "${case}: '$open' can be pressed"
        Check ($app.WaitForExit(15000)) "${case}: the app has ended"
        Check (Wait-Internet $internetIp 15) "${case}: the internet is open after that"
    }
}

function Invoke-Case([string]$name, [bool]$isBlocked, [scriptblock]$steps) {
    $case = "$name, $(if ($isBlocked) { 'blocked' } else { 'open' })"
    Start-Round $case 420
    try { $window = Start-Case 'b' $isBlocked $case; & $steps $window $case }
    catch { Check $false "${case}: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)" }
    finally { Stop-Case $isBlocked }
}

# How the app is ended by programs that do not use its window's close button, and what follows for a blocked internet.
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text;
public static class RestartManager {
    [StructLayout(LayoutKind.Sequential)] struct Unique { public int process; public System.Runtime.InteropServices.ComTypes.FILETIME start; }
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmStartSession(out uint session, int flags, StringBuilder key);
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmRegisterResources(uint session, uint files, string[] names, uint apps, Unique[] unique, uint services, string[] serviceNames);
    [DllImport("rstrtmgr.dll")] static extern int RmShutdown(uint session, uint flags, IntPtr status);
    [DllImport("rstrtmgr.dll")] static extern int RmEndSession(uint session);
    // As an installer asks a program to make way, without force.
    public static string Ask(System.Diagnostics.Process app) {
        uint session; var key = new StringBuilder(64);
        int started = RmStartSession(out session, 0, key);
        if (started != 0) return "session " + started;
        try {
            long time = app.StartTime.ToFileTime();
            var unique = new Unique { process = app.Id, start = new System.Runtime.InteropServices.ComTypes.FILETIME { dwLowDateTime = (int)(time & 0xffffffff), dwHighDateTime = (int)(time >> 32) } };
            int registered = RmRegisterResources(session, 0, null, 1, new[] { unique }, 0, null);
            return "registered " + registered + ", shutdown " + (registered == 0 ? RmShutdown(session, 0, IntPtr.Zero) : -1);
        } finally { RmEndSession(session); }
    }
}
'@

function Get-Texts([int]$process) {
    $of = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ProcessIdProperty), $process
    try {
        return (@([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $of) |
            ForEach-Object { $_.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) } |
            Where-Object { $_.Current.Name -and -not $_.Current.IsOffscreen } | ForEach-Object { $_.Current.Name } | Select-Object -Unique -First 30) -join ' | ')
    } catch { return "not read: $($_.Exception.Message)" }
}

# Task Manager, as a user goes through it: the app's row, then "End task".
function Invoke-EndTask {
    $isWindow = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ClassNameProperty), 'TaskManagerWindow'
    $everything = [System.Windows.Automation.Condition]::TrueCondition
    $isPictured = $false
    Start-Process taskmgr.exe
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt 25) {
        Start-Sleep -Seconds 1
        try {
            $manager = [System.Windows.Automation.AutomationElement]::RootElement.FindFirst([System.Windows.Automation.TreeScope]::Children, $isWindow)
            if (-not $manager) { continue }
            $all = @($manager.FindAll([System.Windows.Automation.TreeScope]::Descendants, $everything))
            # The list moves while it settles, so the row is chosen by what it is and not by where it was.
            if ($watch.Elapsed.TotalSeconds -lt 8) { continue }
            $row = $all | Where-Object { $_.Current.Name -match '^CoCo VPN( \(\d+\))?$' -and $_.GetSupportedPatterns() -contains [System.Windows.Automation.SelectionItemPattern]::Pattern } | Select-Object -First 1
            if (-not $row) { continue }
            $choice = $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
            $choice.Select()
            Start-Sleep -Milliseconds 700
            $button = @($manager.FindAll([System.Windows.Automation.TreeScope]::Descendants, $everything)) |
                Where-Object { $_.Current.Name -match '^End task' -and $_.Current.IsEnabled -and $_.GetSupportedPatterns() -contains [System.Windows.Automation.InvokePattern]::Pattern } | Select-Object -First 1
            if (-not $button) { Note '  Task Manager: no "End task" that can be pressed'; continue }
            if (-not $isPictured) { $null = Save-Screenshot 'end-task-row.png' -InLog; $isPictured = $true }
            $chosen = @($manager.FindAll([System.Windows.Automation.TreeScope]::Descendants, $everything) | Where-Object {
                $_.GetSupportedPatterns() -contains [System.Windows.Automation.SelectionItemPattern]::Pattern -and
                $_.Current.ControlType -eq $row.Current.ControlType -and
                $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected } | ForEach-Object { $_.Current.Name })
            if ($chosen.Count -ne 1 -or $chosen[0] -notmatch '^CoCo VPN( \(\d+\))?$') { Note "  Task Manager: chosen is '$($chosen -join "', '")'"; continue }
            Note "  Task Manager: 'End task' for '$($chosen[0])'"
            $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
            return $true
        } catch { Write-Host "  Task Manager: $($_.Exception.Message)" }
    }
    $manager = [System.Windows.Automation.AutomationElement]::RootElement.FindFirst([System.Windows.Automation.TreeScope]::Children, $isWindow)
    $null = Save-Screenshot 'end-task-none.png' -InLog
    Note "  Task Manager could not be driven; it shows: $(if ($manager) { Get-Texts $manager.Current.ProcessId } else { 'no window' })"
    return $false
}

# What became of the app, and of the internet second by second, and what the app shows when it is started again.
function Write-End([IntPtr]$window, [string]$case) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $null = $app.WaitForExit(6000)
    $null = Save-Screenshot "end-$($case -replace '[^A-Za-z0-9]+', '-').png" -InLog
    if (-not $app.HasExited) {
        Write-State $app $window "$case, after"
        Note "  MEASURE RESULT ${case}: the app runs on, questions in sight $(Get-TextCount $stay), the internet is open $(Test-Internet $internetIp)"
        return
    }
    $ended = $app.ExitTime
    $opened = $null
    while (-not $opened -and ((Get-Date) - $ended).TotalSeconds -lt 40) {
        if (Test-Internet $internetIp) { $opened = Get-Date } else { Start-Sleep -Milliseconds 300 }
    }
    Note "  MEASURE RESULT ${case}: the app has ended (code $($app.ExitCode)) without the question, $(if ($opened) { "the internet was open $([Math]::Round(($opened - $ended).TotalSeconds, 1)) s after that at the latest" } else { 'the internet is still blocked after 40 s' })"
    $script:app = Start-Process -FilePath $appExe -WorkingDirectory $InstallRoot -PassThru
    Start-Sleep -Seconds 8
    $null = Save-Screenshot "end-$($case -replace '[^A-Za-z0-9]+', '-')-next-start.png" -InLog
    Note "  MEASURE RESULT ${case}, the next start: the internet is open $(Test-Internet $internetIp); the app shows: $(Get-Texts $app.Id)"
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
    Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Seconds 2

    Invoke-Case 'the question behind, by the taskbar' $true {
        param($window, $case)
        Set-Behind $app $window $case
        Send-Close $window
        Start-Sleep -Seconds 2
        Write-State $app $window "$case, before"
        Note "  the app shows: $(Get-Texts $app.Id)"
        $bar = [System.Windows.Automation.AutomationElement]::RootElement.FindFirst([System.Windows.Automation.TreeScope]::Children,
            (New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ClassNameProperty), 'Shell_TrayWnd'))
        $button = $bar.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.Name -match '^CoCo VPN' -and $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button -and $_.Current.AutomationId -ne 'NotifyItemIcon' } | Select-Object -First 1
        Check ($null -ne $button) "${case}: the app has a button in the taskbar"
        if ($button) {
            Invoke-RealClick $button.Current.BoundingRectangle
            $null = [Smoke.Mouse]::SetCursorPos(500, 5)
            Start-Sleep -Seconds 2
            $null = Save-Screenshot 'close-by-the-taskbar.png' -InLog
            Write-State $app $window "$case, after"
            Check ([Smoke.Window]::GetFrontProcess() -eq $app.Id) "${case}: the window is in front"
            Check ((Get-TextCount $stay) -eq 1) "${case}: the question is still there"
            $focus = try { [System.Windows.Automation.AutomationElement]::FocusedElement.Current } catch { }
            Check ($focus -and $focus.ProcessId -eq $app.Id -and $focus.Name -eq $stay) "${case}: the keyboard is on '$stay' (it is on '$($focus.Name)')"
        }
        Check (-not (Test-Internet $internetIp)) "${case}: the internet is still blocked"
    }
    Invoke-Case 'an installer asks for the files' $true {
        param($window, $case)
        Set-Behind $app $window $case
        Note "  Restart Manager: $([RestartManager]::Ask($app))"
        Write-End $window $case
    }
    foreach ($isBlocked in $false, $true) {
        Invoke-Case 'End task in Task Manager' $isBlocked {
            param($window, $case)
            try { if (Invoke-EndTask) { Write-End $window $case } } finally { Get-Process -Name Taskmgr -ErrorAction SilentlyContinue | Stop-Process -Force }
        }
    }
} catch {
    Check $false "stopped: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
    if ($app -or $peer) { Clear-BlockedApp $app $peer $internetIp }
    if ($rule) { $rule | Remove-NetFirewallRule }
}
Stop-Guard
Show-JobNotes
if ($failures.Count) { Note "RESULT: FAILED ($($failures.Count)): $($failures -join '; ')"; exit 1 }
Note 'RESULT: MEASURED'
