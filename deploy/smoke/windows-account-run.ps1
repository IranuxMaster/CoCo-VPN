# Part of windows-account.ps1, which runs it as the account that installs. It writes down how Windows signed this account in,
# starts the program that the file 'program.json' beside it names, waits for its end and writes down the exit code. With
# -Elevated it is what the account starts "as administrator": it writes down the same and who owns a file made there.
param([Parameter(Mandatory)] [string]$Directory, [switch]$Elevated)
$ErrorActionPreference = 'Stop'
$result = @{}
$name = if ($Elevated) { 'elevated' } else { 'result' }
try {
    # These names can still lead to the folders of the account that started this one.
    $local = [Environment]::GetFolderPath('LocalApplicationData', 'Create')
    $env:LOCALAPPDATA = $local
    $env:APPDATA = [Environment]::GetFolderPath('ApplicationData', 'Create')
    $env:USERPROFILE = [Environment]::GetFolderPath('UserProfile', 'Create')
    $env:TEMP = $env:TMP = Join-Path $local 'Temp'
    $null = New-Item -ItemType Directory -Force -Path $env:TEMP
    $null = [Environment]::GetFolderPath('Desktop', 'Create')

    Add-Type -Namespace Smoke -Name Token -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("advapi32.dll")]
static extern bool GetTokenInformation(System.IntPtr token, int kind, out int value, int size, out int needed);
public static int GetElevationType(System.IntPtr token) { int value, needed; return GetTokenInformation(token, 18, out value, 4, out needed) ? value : 0; }
'@
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $result.elevation = [Smoke.Token]::GetElevationType($identity.Token) # 1: Windows makes no difference, 2: elevated, 3: limited
    $result.isAdministrator = ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $result.owner = $identity.Owner.Value
    $result.session = [System.Diagnostics.Process]::GetCurrentProcess().SessionId

    if ($Elevated) {
        $file = Join-Path $Directory 'made-elevated.txt'
        Set-Content -LiteralPath $file -Value 'made'
        $result.fileOwner = (Get-Acl -LiteralPath $file).GetOwner([Security.Principal.SecurityIdentifier]).Value
    } else {
        $program = Get-Content -LiteralPath (Join-Path $Directory 'program.json') -Raw | ConvertFrom-Json
        if ($program.file) {
            $more = @{}
            if ($program.arguments) { $more.ArgumentList = $program.arguments }
            $process = Start-Process -FilePath $program.file -PassThru -WorkingDirectory $env:TEMP @more `
                -RedirectStandardOutput (Join-Path $Directory 'out.log') -RedirectStandardError (Join-Path $Directory 'err.log')
        } else {
            $process = Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs -PassThru -WindowStyle Hidden `
                -ArgumentList "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Directory `"$Directory`" -Elevated"
        }
        $null = $process.Handle # without it the exit code is lost
        Set-Content -LiteralPath (Join-Path $Directory 'started.txt') -Value $process.Id
        $process.WaitForExit()
        $result.exitCode = $process.ExitCode
    }
} catch {
    $result.error = $_.Exception.Message
}
$path = Join-Path $Directory "$name.json"
$result | ConvertTo-Json | Set-Content -LiteralPath "$path.new"
Move-Item -LiteralPath "$path.new" -Destination $path -Force
