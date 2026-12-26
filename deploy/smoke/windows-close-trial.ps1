# A measuring round, not a test: what the app does when another program asks its window to close, by what Windows counts as
# the active window. Three states: (a) the window was in front and has lost the front, (b) it was shown but never in front,
# (c) the app was started into the tray. Each with the internet open and blocked. After that: the installer and the
# uninstaller while the app sits in the tray, and the ways out for the user.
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

# One close request to the app's window, or by taskkill without /F when it has none that can be asked.
function Send-Close([System.Diagnostics.Process]$app, [IntPtr]$window, [string]$when, [bool]$isBlocked, [string]$picture) {
    Write-State $app $window "$when, before"
    if ($window -ne [IntPtr]::Zero) { $null = [Smoke.Window]::PostMessageW($window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero) }
    else { & taskkill.exe /PID $app.Id 2>&1 | ForEach-Object { Note "  taskkill: $_" } }
    $null = $app.WaitForExit(4000)
    $null = Save-Screenshot $picture -InLog
    Write-State $app $window "$when, after"
    $isAsked = -not $app.HasExited -and $isBlocked -and (Test-AppText $app $quitTexts['en_US'].Stay)
    $result = if ($app.HasExited) { 'ENDED' } elseif ($isAsked) { 'ASKED' } elseif ([CloseTrial]::IsWindowVisible($window)) { 'STAYED VISIBLE' } else { 'WENT TO THE TRAY' }
    Note "  MEASURE RESULT ${when}: $result"
    return $result
}

function Invoke-EmptyTaskbar {
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen
    Invoke-RealClick ([pscustomobject]@{ X = 30; Y = $screen.WorkingArea.Bottom + 10; Width = 4; Height = 4 })
    Start-Sleep -Seconds 1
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

# The app has gone to the tray, and the installer or the uninstaller asks for it to be closed. The program is ended before it
# changes anything.
function Test-SetupWithTray([string]$file, [string]$case) {
    $setup = Start-Process -FilePath $file -PassThru
    try {
        Note "  MEASURE ${case}: it says '$(Wait-Active $setup 30)'"
        Invoke-Retry $setup
        Note "  MEASURE ${case}: after Retry with the app in the tray it says '$(Wait-Active $setup 5)'"
        $null = Save-Screenshot "close-$($case -replace '[^a-z]+', '-').png" -InLog
        # As the user starts it from the desktop
        $second = Start-Process -FilePath $appExe -WorkingDirectory $InstallRoot -PassThru
        Start-Sleep -Seconds 3
        $window = Find-MainWindow $app
        Write-State $app $window "$case, CoCo started again"
        Note "  MEASURE ${case}: the second start $(if ($second.HasExited) { 'has ended' } else { 'still runs' })"
        $null = Save-Screenshot "close-$($case -replace '[^a-z]+', '-')-started-again.png" -InLog
        # Quit in the tray and the answer
        if (Invoke-TrayQuit $app $window 'en_US' $case "close-$($case -replace '[^a-z]+', '-')-quit.png") {
            Check (Invoke-AppButton $app $quitTexts['en_US'].Open) "${case}: the answer can be pressed"
        }
        Check ($app.WaitForExit(10000)) "${case}: the app has closed"
        Check (Wait-Internet $internetIp 15) "${case}: the internet is open after that"
        Invoke-Retry $setup
        Note "  MEASURE ${case}: after Retry with the app closed it says '$(Wait-Active $setup 2)', and shows: $((Get-Setup $setup | Where-Object { $_.Current.Name } | ForEach-Object { $_.Current.Name } | Select-Object -First 12) -join ' | ')"
        if ($file -like '*maintenancetool.exe') {
            # This one goes on to its end, on the machine that was blocked until a moment ago.
            Check (Invoke-SetupPages $setup 180 { }).Finished "${case}: the uninstaller finished"
            for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath $appExe); $i++) { Start-Sleep -Seconds 1 }
            Check (-not (Test-Path -LiteralPath $appExe) -and -not (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)) "${case}: the app and the service are removed"
            Check (Wait-Internet $internetIp 5) "${case}: the internet is open after the uninstallation"
        }
    } finally { if (-not $setup.HasExited) { $setup.Kill(); Wait-Exit $setup } }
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
    # The app as the installer started it: nobody has touched it yet.
    $app = Get-Process -Name $appName | Select-Object -First 1
    $window = Find-MainWindow $app
    $null = Send-Close $app $window 'started by the installer, open' $false 'close-installer-open.png'
    if (-not $app.HasExited) { $app.Kill(); Wait-Exit $app }

    foreach ($isBlocked in $false, $true) {
        foreach ($kind in 'a', 'b', 'c') {
            $case = "($kind) $(if ($isBlocked) { 'blocked' } else { 'open' })"
            Start-Round $case 420
            try {
                $window = Start-Case $kind $isBlocked $case
                $name = "close-$kind-$(if ($isBlocked) { 'blocked' } else { 'open' })"
                $result = Send-Close $app $window "$case, first close" $isBlocked "$name-1.png"
                if ($result -eq 'WENT TO THE TRAY') { $null = Send-Close $app (Find-MainWindow $app) "$case, second close" $isBlocked "$name-2.png" }
                if ($isBlocked -and -not $app.HasExited) { Note "  MEASURE ${case}: the internet is still blocked $(-not (Test-Internet $internetIp))" }
            } catch { Check $false "${case}: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)" }
            finally { Stop-Case $isBlocked }
        }
    }

    foreach ($what in 'installer', 'uninstaller') {
        Start-Round "$what, the app in the tray" 420
        try {
            $window = Start-Case 'b' $true $what
            $null = Send-Close $app $window "$what, close" $true "close-$what-1.png"
            # Whatever the close did: from here on the window is hidden, as its close button does.
            if (-not $app.HasExited -and [CloseTrial]::IsWindowVisible($window)) { $null = Invoke-AppButton $app $quitTexts['en_US'].Stay; $null = [Smoke.Window]::PostMessageW($window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero); Start-Sleep -Seconds 1 }
            if (-not $app.HasExited) { Test-SetupWithTray $(if ($what -eq 'installer') { $InstallerPath } else { Join-Path $InstallRoot 'maintenancetool.exe' }) "$what with the app in the tray" }
        } catch { Check $false "${what}: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)" }
        finally { Stop-Case $true }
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
