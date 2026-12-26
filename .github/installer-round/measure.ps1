# Measures what the installer and the uninstaller do on the command line while the app runs: how long each takes, how it
# ends, what it prints and which windows it opens. Needs an elevated PowerShell 7 and a machine without CoCo. No tunnel.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory, [int]$Limit = 120)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$root = Join-Path $env:ProgramFiles 'CoCo VPN' # the only folder that the installer's script looks in
$tool = Join-Path $root 'maintenancetool.exe'
$appExe = Join-Path $root 'CoCoVPN.exe'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null

function Show-Windows {
    $all = [System.Windows.Automation.Condition]::TrueCondition
    foreach ($window in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $all)) {
        $owner = (Get-Process -Id $window.Current.ProcessId -ErrorAction SilentlyContinue).Name
        if ($owner -notmatch 'maintenancetool|CoCo') { continue }
        $names = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $all) | ForEach-Object { $_.Current.Name } | Where-Object { $_ }
        Write-Host "  window of ${owner}: $($names -join ' | ')"
    }
}

function Measure-Setup([string]$name, [string]$file, [string[]]$arguments) {
    $out = Join-Path $OutputDirectory "$name.out.log"; $err = Join-Path $OutputDirectory "$name.err.log"
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $process = Start-Process -FilePath $file -ArgumentList $arguments -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    $null = $process.Handle # otherwise the exit code is lost
    $isDone = $process.WaitForExit($Limit * 1000)
    $seconds = [Math]::Round($watch.Elapsed.TotalSeconds, 1)
    Write-Host "MEASURE ${name}: $(if ($isDone) { "ended after $seconds s with exit code $($process.ExitCode)" } else { "NOT ended after $Limit s, memory $([int]($process.WorkingSet64 / 1MB)) MB" })"
    if (-not $isDone) { Show-Windows; $process.Kill($true); Start-Sleep -Seconds 2 }
    Write-Host "  app runs: $([bool](Get-Process -Name CoCoVPN -ErrorAction SilentlyContinue)); app file there: $(Test-Path -LiteralPath $appExe); service: $((Get-Service CoCoVPN-service -ErrorAction SilentlyContinue).Status)"
    foreach ($file in $out, $err) {
        $lines = @(Get-Content -LiteralPath $file -ErrorAction SilentlyContinue)
        Write-Host "  $([IO.Path]::GetFileName($file)): $($lines.Count) lines"
        # The first lines say whether the installer's own script ran ("OS:", "Check if app already installed").
        @($lines | Where-Object { $_ -match 'OS:|already installed|Created|active|answer|Starting uninstall|Uninstall|Error|Warning|abort|cancel' } | Select-Object -First 25) + @($lines | Select-Object -Last 8) |
            ForEach-Object { Write-Host "    $($_.Substring(0, [Math]::Min(250, $_.Length)))" }
    }
}

function Start-App {
    Get-Process -Name CoCoVPN -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Service CoCoVPN-service -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $appExe) { $null = Start-Process -FilePath $appExe -WorkingDirectory $root -PassThru; Start-Sleep -Seconds 8 }
    Write-Host "  the app was started: $([bool](Get-Process -Name CoCoVPN -ErrorAction SilentlyContinue))"
}

$install = @('install', '--root', "`"$root`"", '--accept-licenses', '--default-answer', '--confirm-command')
$purge = @('purge', '--default-answer', '--confirm-command')
Measure-Setup 'first install' $InstallerPath $install
Get-Process -Name CoCoVPN -ErrorAction SilentlyContinue | Stop-Process -Force
Measure-Setup 'install over, app closed' $InstallerPath $install
if (-not (Test-Path -LiteralPath $appExe)) { Measure-Setup 'install again' $InstallerPath $install }
Start-App
Measure-Setup 'install over, app runs' $InstallerPath $install
if (-not (Test-Path -LiteralPath $appExe)) { Measure-Setup 'install again 2' $InstallerPath $install }
Start-App
Measure-Setup 'uninstall, app runs' $tool $purge
if (Test-Path -LiteralPath $tool) {
    Get-Process -Name CoCoVPN -ErrorAction SilentlyContinue | Stop-Process -Force
    Measure-Setup 'uninstall, app closed' $tool $purge
}
