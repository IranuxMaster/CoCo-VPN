# The import part of windows-smoke.ps1: opens an OpenVPN file through the app's own pages, in Persian, and looks at the
# warning on the import page. Then it leaves the page without pressing Connect: no server may have been added.
# A second file names a plugin: the app must refuse it, name the setting, start nothing and add no server.
# The warning is read as a screen reader reads it; how it looks is only in the screenshot (import-warning-fa.png).

# The server and the two programs do not exist, and nothing here connects.
$importFile = @('client', 'dev tun', 'proto udp', 'remote 192.0.2.10 1194', 'up example-first.cmd', 'down example-second.cmd')

function Find-AppElement([System.Diagnostics.Process]$app, [scriptblock]$filter) {
    $everything = [System.Windows.Automation.Condition]::TrueCondition
    $ofApp = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ProcessIdProperty), $app.Id
    foreach ($window in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofApp)) {
        try {
            $found = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $everything) | Where-Object $filter | Select-Object -First 1
            if ($found) { return $found }
        } catch { Write-Host "  app window: $($_.Exception.Message)" } # pages change while they are read
    }
}

function Wait-AppElement([System.Diagnostics.Process]$app, [scriptblock]$filter, [int]$seconds = 15) {
    for ($i = 0; $i -lt $seconds; $i++) {
        $found = Find-AppElement $app $filter
        if ($found) { return $found }
        Start-Sleep -Seconds 1
    }
}

# Clicks with the mouse, unlike Invoke-AppButton: a button that opens a file window would keep UI Automation waiting
# until that window closes. Scrolls down first when the element is below the visible part.
function Invoke-AppElementClick([System.Diagnostics.Process]$app, [string]$name) {
    $byName = { $_.Current.Name -eq $name }.GetNewClosure()
    $element = Wait-AppElement $app $byName
    if (-not $element) { $null = Test-AppText $app $name; return $false } # Test-AppText notes what the app shows
    Add-MouseType
    $app.Refresh()
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    for ($i = 0; $i -lt 10; $i++) {
        $window = [System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle).Current.BoundingRectangle
        $area = $element.Current.BoundingRectangle
        $middle = $area.Y + $area.Height / 2
        $isInWindow = $middle -gt $window.Top -and $middle -lt $window.Bottom - 20
        if ($isInWindow -and ($middle -lt $screen.Top + 20 -or $middle -gt $screen.Bottom - 20)) {
            # The window is taller than the runner's screen, and a click there would meet the taskbar.
            $null = [Smoke.Mouse]::SetWindowPos($app.MainWindowHandle, [IntPtr]::Zero, 0, [int]($window.Top + $screen.Top + $screen.Height / 2 - $middle), 0, 0, 0x15)
            Start-Sleep -Seconds 1
            $element = Wait-AppElement $app $byName
            if (-not $element) { break }
            continue
        }
        if (-not $element.Current.IsOffscreen -and $isInWindow) {
            [Smoke.Pointer]::Click([int]($area.X + $area.Width / 2), [int]$middle)
            return $true
        }
        [Smoke.Pointer]::ScrollDown([int]($window.X + $window.Width / 2), [int]($screen.Top + $screen.Height / 2))
        Start-Sleep -Seconds 1
        $element = Wait-AppElement $app $byName
        if (-not $element) { break }
    }
    Note "  '$name' could not be brought into view"
    return $false
}

# Opens a file with these lines through the app's pages and hands the app to $look.
function Test-ImportFile([string]$name, [string[]]$lines, [scriptblock]$look) {
    Note "Round: $name (an OpenVPN file opened in the app, in Persian)"
    $settings = 'HKCU:\Software\CoCoVPN\CoCoVPN'
    $kept = 'HKCU:\Software\CoCoVPN\CoCoVPN-kept'
    $file = Join-Path $env:TEMP 'import-example.ovpn'
    $app = $null
    try {
        Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
        if (-not ('Smoke.Pointer' -as [type])) { Add-Type -Namespace Smoke -Name Pointer -MemberDefinition @'
[DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
[DllImport("user32.dll")] static extern void mouse_event(uint flags, uint x, uint y, int data, UIntPtr extra);
public static void Click(int x, int y) {
    SetCursorPos(x, y);
    System.Threading.Thread.Sleep(200);
    mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero);
    System.Threading.Thread.Sleep(100);
    mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero);
}
public static void ScrollDown(int x, int y) {
    SetCursorPos(x, y);
    System.Threading.Thread.Sleep(200);
    mouse_event(0x0800, 0, 0, -120, UIntPtr.Zero);
}
'@
        }
        # As after a first install, but in Persian: without a server the app opens with its start page.
        if (Test-Path -LiteralPath $settings) { Rename-Item -LiteralPath $settings -NewName 'CoCoVPN-kept' }
        New-Item -Path "$settings\Conf" -Force | Out-Null
        New-ItemProperty -LiteralPath "$settings\Conf" -Name 'appLanguage' -PropertyType String -Value 'fa_IR' | Out-Null
        Set-Content -LiteralPath $file -Value $lines -Encoding ascii

        $app = Start-Process -FilePath $appExe -WorkingDirectory $InstallRoot -PassThru
        $start = 'بیایید شروع کنیم'
        Check ($null -ne (Wait-AppElement $app { $_.Current.Name -eq $start } 60)) "${name}: the app opened its start page"
        Start-Sleep -Seconds 2
        Check (Invoke-AppElementClick $app $start) "${name}: the start button was pressed"
        Start-Sleep -Seconds 2
        $null = Save-Screenshot 'import-after-start.png' -InLog
        Check (Invoke-AppElementClick $app 'فایل شامل تنظیمات اتصال') "${name}: the button for a file was pressed"

        # Windows' own window for opening a file: 1148 is the box for the file's name with its list. The field in
        # the box has another number, or none, depending on the version of Windows; it has the keyboard when the window opens.
        $box = Wait-AppElement $app { $_.Current.AutomationId -eq '1148' -or $_.Current.Name -match '^File name:?$' }
        $null = Save-Screenshot 'import-file-window.png' -InLog
        Check ($null -ne $box) "${name}: the window for opening a file came up"
        if (-not $box) { $null = Test-AppText $app 'import-example.ovpn'; return }
        Note "  the box for the file's name: '$($box.Current.Name)', $($box.Current.ControlType.ProgrammaticName), id '$($box.Current.AutomationId)'"
        Check ($null -ne (Find-AppElement $app { $_.Current.Name.StartsWith('فایل‌های اتصال') })) "${name}: the kind of file is named in Persian"
        Start-Sleep -Seconds 1
        # Typed, as a user does. These signs mean keys to SendKeys, for example ~ in a short name of a folder.
        [System.Windows.Forms.SendKeys]::SendWait(($file -replace '[+^%~(){}\[\]]', '{$0}'))
        Start-Sleep -Seconds 1
        $null = Save-Screenshot 'import-file-typed.png' -InLog
        # Enter, not the button: a list of suggestions can lie over it. It may take the first Enter for itself.
        for ($i = 0; $i -lt 2 -and (Find-AppElement $app { $_.Current.AutomationId -eq '1148' -or $_.Current.Name -match '^File name:?$' }); $i++) {
            [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
            Start-Sleep -Seconds 3
        }

        if (-not (& $look $app)) { return }
        Check (-not $app.HasExited) "${name}: the app is still running"

        # With a server the app would open with its home page.
        $app.Kill()
        Wait-Exit $app
        $app = Start-Process -FilePath $appExe -WorkingDirectory $InstallRoot -PassThru
        Check ($null -ne (Wait-AppElement $app { $_.Current.Name -eq $start } 60)) "${name}: no server was added"
    } catch {
        Check $false "${name}: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
    } finally {
        if ($app -and -not $app.HasExited) { $app.Kill(); Wait-Exit $app }
        Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $kept) {
            Remove-Item -LiteralPath $settings -Recurse -ErrorAction SilentlyContinue
            Rename-Item -LiteralPath $kept -NewName 'CoCoVPN'
        }
    }
}

function Test-ImportWarning {
    Test-ImportFile 'import warning' $importFile {
        param($app)
        $text = 'این فایل اتصال از نوع OpenVPN است.'
        $warning = Wait-AppElement $app { $_.Current.Name.Contains($text) } 20
        Start-Sleep -Seconds 1
        $null = Save-Screenshot 'import-warning-fa.png' -InLog
        Check ($null -ne $warning) "${name}: the page shows the warning in Persian"
        if (-not $warning) { $null = Test-AppText $app $text; return $false }
        $shown = $warning.Current.Name
        Check (-not $warning.Current.IsOffscreen) "${name}: the warning is in view"
        Check ($shown.Contains('این خط‌های فایل ممکن است خطرناک باشند:')) "${name}: it introduces the file's lines in Persian"
        $first = $shown.IndexOf('up example-first.cmd')
        Check ($first -ge 0 -and $shown.IndexOf('down example-second.cmd') -gt $first) "${name}: it quotes both lines, in the file's order"
        Check (-not $shown.Contains('192.0.2.10')) "${name}: it quotes no other line"
        return $true
    }
}

function Test-ImportRefused {
    Test-ImportFile 'refused file' @('client', 'dev tun', 'proto udp', 'remote 192.0.2.10 1194', 'plugin example.dll') {
        param($app)
        $text = 'اجازه نمی‌دهد'
        $message = Wait-AppElement $app { $_.Current.Name.Contains($text) } 20
        $null = Save-Screenshot 'import-refused-fa.png' -InLog
        Check ($null -ne $message) "${name}: the app refuses the file in Persian"
        if (-not $message) { $null = Test-AppText $app $text; return $false }
        Check ($message.Current.Name.Contains('plugin')) "${name}: it names the setting"
        Check ((Get-OpenVpnCount) -eq 0) "${name}: OpenVPN was not started"
        Check ((Get-OpenVpnCopyCount) -eq 0) "${name}: nothing is left in the service's folder"
        return $true
    }
}
