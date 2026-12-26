# What the installer and the uninstaller do in their windows when the user says no: Abort while the app runs, Cancel when an
# installation is found. Needs an elevated PowerShell 7 with a desktop and a machine without CoCo. No tunnel.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory, [int]$Watch = 20)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms, System.Drawing
$root = Join-Path $env:ProgramFiles 'CoCo VPN'
$tool = Join-Path $root 'maintenancetool.exe'
$appExe = Join-Path $root 'CoCoVPN.exe'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$all = [System.Windows.Automation.Condition]::TrueCondition

function Get-Elements([int[]]$ids) {
    foreach ($window in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $all)) {
        if ($window.Current.ProcessId -in $ids) { $window; $window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $all) }
    }
}
function Save-Picture([string]$name) {
    $size = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bitmap = New-Object System.Drawing.Bitmap $size.Width, $size.Height
    [System.Drawing.Graphics]::FromImage($bitmap).CopyFromScreen($size.Location, [System.Drawing.Point]::Empty, $size.Size)
    $bitmap.Save((Join-Path $OutputDirectory "$name.png"), [System.Drawing.Imaging.ImageFormat]::Png); $bitmap.Dispose()
}
function Show-State { Write-Host "  app runs: $([bool](Get-Process -Name CoCoVPN -ErrorAction SilentlyContinue)); app file there: $(Test-Path -LiteralPath $appExe); service: $((Get-Service CoCoVPN-service -ErrorAction SilentlyContinue).Status)" }

# Files of the installation with their content, and CoCo's services and drivers as they are set (not the process number).
function Get-Installation {
    Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object { "file $($_.FullName) $((Get-FileHash -LiteralPath $_.FullName -ErrorAction SilentlyContinue).Hash)" }
    @(Get-CimInstance Win32_Service) + @(Get-CimInstance Win32_SystemDriver) | Where-Object { $_.Name -match 'CoCo' } | ForEach-Object { "service $($_.Name) $($_.State) $($_.StartMode) $($_.PathName)" }
}

function Measure-No([string]$name, [string]$file, [string]$answer) {
    $before = @(Get-Installation)
    $process = Start-Process -FilePath $file -PassThru
    $null = $process.Handle
    $pressed = $false
    for ($i = 0; $i -lt 30 -and -not $pressed -and -not $process.HasExited; $i++) {
        Start-Sleep -Seconds 1
        try {
            $button = Get-Elements $process.Id | Where-Object { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button -and ($_.Current.Name -replace '&') -eq $answer } | Select-Object -First 1
            if ($button) { Save-Picture "$name-asked"; $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke(); $pressed = $true }
        } catch { Write-Host "  $($_.Exception.Message)" }
    }
    # The framework may ask once more whether to quit; nothing else is pressed.
    for ($i = 0; $i -lt $Watch -and -not $process.WaitForExit(1000); $i++) {
        try {
            $yes = Get-Elements $process.Id | Where-Object { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button -and ($_.Current.Name -replace '&') -eq 'Yes' } | Select-Object -First 1
            if ($yes) { Save-Picture "$name-sure"; Write-Host "  asked again ($((Get-Elements $process.Id | ForEach-Object { $_.Current.Name } | Where-Object { $_ }) -join ' | ')): pressing Yes"; $yes.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
        } catch { Write-Host "  $($_.Exception.Message)" }
    }
    $isDone = $process.HasExited
    Write-Host "MEASURE ${name}: '$answer' pressed: $pressed; $(if ($isDone) { "ended with exit code $($process.ExitCode)" } else { "STILL OPEN after $Watch s" })"
    if (-not $isDone) {
        $names = Get-Elements $process.Id | ForEach-Object { $_.Current.Name } | Where-Object { $_ }
        Write-Host "  it shows: $($names -join ' | ')"
        Save-Picture "$name-after"
        $process.Kill($true); Start-Sleep -Seconds 2
    }
    Show-State
    $changes = @(Compare-Object $before @(Get-Installation))
    Write-Host "  MEASURE changed files and services: $($changes.Count) (of $($before.Count) compared)"
    $changes | Select-Object -First 20 | ForEach-Object { Write-Host "    $($_.SideIndicator) $($_.InputObject)" }
}

$setup = Start-Process -FilePath $InstallerPath -ArgumentList 'install', '--root', "`"$root`"", '--accept-licenses', '--default-answer', '--confirm-command' -PassThru -Wait
Write-Host "first install: exit code $($setup.ExitCode)"
Start-Service CoCoVPN-service
Measure-No 'installer, app closed' $InstallerPath 'Cancel'
$null = Start-Process -FilePath $appExe -WorkingDirectory $root -PassThru
Start-Sleep -Seconds 8
Show-State
Measure-No 'installer, app runs' $InstallerPath 'Abort'
Measure-No 'uninstaller, app runs' $tool 'Abort'

# The app closed: the uninstaller shows its first page.
Get-Process -Name CoCoVPN -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 2
Measure-No 'uninstaller, first page' $tool 'Cancel'
