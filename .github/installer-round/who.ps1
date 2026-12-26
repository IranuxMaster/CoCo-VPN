# What the installer leaves behind: in a folder that it refuses, and in the installed one, the files that others own or can change.
param([string]$InstallerPath)
function Show([string]$folder) {
    Write-Host "== $folder"
    foreach ($item in @(Get-Item -LiteralPath $folder) + @(Get-ChildItem -LiteralPath $folder -Recurse -Force)) {
        $acl = Get-Acl -LiteralPath $item.FullName
        $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
        $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.AccessControlType -eq 'Allow' -and ($_.FileSystemRights -band -bnot ([Security.AccessControl.FileSystemRights]'ReadAndExecute, Synchronize')) -and $_.IdentityReference.Value -notin 'S-1-5-18', 'S-1-5-32-544' })
        if ($folder -like '*taken*' -or $owner -notin 'S-1-5-18', 'S-1-5-32-544' -or $rules) { Write-Host "$($item.FullName) $($item.Length) made $($item.CreationTime.ToString('HH:mm:ss.fff')) owner $($acl.Owner) others with write: $($rules.IdentityReference.Value -join ',')" }
    }
}
Write-Host "I am $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"
$folder = 'C:\CoCo VPN taken'
$null = New-Item -ItemType Directory $folder; Set-Content "$folder\version.dll" 'not from CoCo'
$null = & icacls.exe $folder /grant '*S-1-5-32-545:(OI)(CI)F'
foreach ($root in $folder, 'C:\CoCo VPN smoke') {
    Write-Host "start $(Get-Date -Format HH:mm:ss.fff)"
    $process = Start-Process -FilePath $InstallerPath -ArgumentList 'install', '--root', "`"$root`"", '--accept-licenses', '--auto-answer', 'OverwriteTargetDirectory=Yes', '--default-answer', '--confirm-command' -PassThru -Wait -RedirectStandardOutput "$env:TEMP\out.txt"
    Write-Host "exit code $($process.ExitCode), $(Get-Date -Format HH:mm:ss.fff)"
    Get-Content "$env:TEMP\out.txt" | Select-Object -Last 12 | Write-Host
    Show $root
}
