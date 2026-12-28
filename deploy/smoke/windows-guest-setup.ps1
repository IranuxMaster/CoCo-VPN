# What the tests with a Linux guest need before they connect: the guest, and the installed app. Each is a step of its own in
# the workflow, so that the times of the steps say where a machine stopped that sends no log any more.
param([Parameter(Mandatory)] [ValidateSet('guest', 'app')] [string]$Part, [string]$InstallerDirectory = 'installer', [string]$InstallRoot = 'C:\CoCo VPN smoke')
$ErrorActionPreference = 'Stop'

function Note([string]$line) { Write-Host $line }

if ($Part -eq 'guest') {
    . (Join-Path $PSScriptRoot 'openvpn-guest/guest.ps1')
    New-Guest
    exit 0
}

$installer = Get-ChildItem $InstallerDirectory -Recurse -Filter CoCoVPN_*_windows_x64.exe | Select-Object -First 1
$install = Start-Process -FilePath $installer.FullName -PassThru -RedirectStandardOutput "$env:TEMP\install.log" -RedirectStandardError "$env:TEMP\install.err" `
    -ArgumentList @('install', '--root', "`"$InstallRoot`"", '--accept-licenses', '--default-answer', '--confirm-command')
if (-not $install.WaitForExit(600000)) { Note 'FAIL the installer did not end within 10 minutes'; exit 1 }
$service = Get-Service 'CoCoVPN-service' -ErrorAction SilentlyContinue
if (-not $service) { Note "FAIL the app was not installed (exit code $($install.ExitCode))"; exit 1 }
if ($service.Status -ne 'Running') { Start-Service $service.Name }
Get-Process -Name 'CoCoVPN' -ErrorAction SilentlyContinue | Stop-Process -Force
Note 'PASS the app was installed'
