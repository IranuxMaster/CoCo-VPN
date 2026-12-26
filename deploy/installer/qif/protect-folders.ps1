# CoCo: run by the installer (componentscript.js, beginInstallation) with administrator rights, before the files are unpacked.
# The build puts this text into the component script, because nothing is unpacked yet. For Windows PowerShell 5.1.
#
# -Target is the installation folder. The service runs from it as the system, so only the system and administrators may
# change it. A folder that is not empty and that others can write to is refused with exit code 2.
# -Fixed are folders that the installer framework has built in (cmake/CPack.cmake reads them from it). Missing ones are made
# empty and with the same rights. One that others can write to is moved aside, never deleted.
#
# With -Last it runs once more, after the installer's last file. The installer moves some files in from the folder for
# temporary files, and a file that is moved keeps its rights. What others could change gets the owner and the rights that the
# folder passes on, and such a file is replaced by a copy of it. Everything else stays as it is, also what is stricter than the
# folder. Links are named and left alone. The service has the same rule (protectedfolder.cpp).
param([string]$Target, [string[]]$Fixed = @(), [switch]$Last)

$ErrorActionPreference = 'Stop'
$trusted = 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464' # the last: TrustedInstaller
$rights = 'O:BAG:SYD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)'
$harmless = 0x1200A9 -bor 0x20000000 -bor -2147483648 # read and execute, also as generic rights

# Whether an account other than the trusted ones can change the folder. A link counts as such.
function Test-Open([string]$path) {
    if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return $true }
    $acl = [IO.Directory]::GetAccessControl($path)
    # What the administrator who installs has made can belong to that account instead of the group.
    $owners = $trusted + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $owners) { return $true }
    foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin $trusted -and
            -not ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -and
            ([int]$rule.FileSystemRights -band -bnot $harmless)) { return $true }
    }
    return $false
}

function Test-Empty([string]$path) { return @(Get-ChildItem -LiteralPath $path -Force).Count -eq 0 }

# What the folder above passes on, and nothing else.
function Reset-Rights($item) {
    if ($item.PSIsContainer) {
        $security = New-Object Security.AccessControl.DirectorySecurity
        $security.SetSecurityDescriptorSddlForm('O:BAD:AI', 'Owner, Access')
        [IO.Directory]::SetAccessControl($item.FullName, $security)
    } else {
        $security = New-Object Security.AccessControl.FileSecurity
        $security.SetSecurityDescriptorSddlForm('O:BAD:AI', 'Owner, Access')
        [IO.File]::SetAccessControl($item.FullName, $security)
    }
}

# Whether the owner or an entry of the file or folder gives others more than reading.
function Test-Changeable($item) {
    $sid = [Security.Principal.SecurityIdentifier]
    $acl = if ($item.PSIsContainer) { [IO.Directory]::GetAccessControl($item.FullName) } else { [IO.File]::GetAccessControl($item.FullName) }
    if ($acl.GetOwner($sid).Value -notin $trusted) { return $true }
    return @($acl.GetAccessRules($true, $true, $sid) | Where-Object {
        $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -notin $trusted -and ([int]$_.FileSystemRights -band -bnot $harmless)
    }).Count -gt 0
}

# A program that has the old file open keeps the old file, not the new one.
function Update-File([string]$path) {
    $copy = $path + '.new-' + [guid]::NewGuid().ToString('N')
    $old = $path + '.old-' + [guid]::NewGuid().ToString('N')
    [IO.File]::Copy($path, $copy)
    try {
        [IO.File]::Move($path, $old)
        try { [IO.File]::Move($copy, $path) } catch { [IO.File]::Move($old, $path); throw }
    } catch {
        [IO.File]::Delete($copy)
        throw
    }
    [IO.File]::Delete($old)
}

function Reset-Content([string]$top) {
    $replaced = 0
    $reset = 0
    $failed = 0
    $folders = New-Object Collections.Generic.Queue[string]
    $folders.Enqueue($top)
    while ($folders.Count -gt 0) {
        foreach ($item in @(Get-ChildItem -LiteralPath $folders.Dequeue() -Force)) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { Write-Output "a link, left alone: $($item.Name)"; continue }
            if ($item.PSIsContainer) { $folders.Enqueue($item.FullName) }
            try { if (-not (Test-Changeable $item)) { continue } } catch { $failed++; Write-Output "rights not read: $($item.Name)"; continue }
            try { if (-not $item.PSIsContainer) { Update-File $item.FullName; $replaced++ } } catch { $failed++; Write-Output "not replaced: $($item.Name)" }
            try { Reset-Rights $item; $reset++ } catch { $failed++; Write-Output "rights not set: $($item.Name)" }
        }
    }
    Write-Output "rights set: $reset, replaced files: $replaced, failed: $failed"
}

function New-Protection {
    $security = New-Object Security.AccessControl.DirectorySecurity
    $security.SetSecurityDescriptorSddlForm($rights, 'Owner, Group, Access')
    return $security
}

try {
    if ($Last) {
        if ((Get-Item -LiteralPath $Target -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { exit 2 }
        [IO.Directory]::SetAccessControl($Target, (New-Protection))
        Reset-Content $Target
        exit 0
    }
    $isOpen = Test-Open $Target
    if ($isOpen -and ((Get-Item -LiteralPath $Target -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { exit 2 }
    if ($isOpen -and -not (Test-Empty $Target)) { exit 2 }
    [IO.Directory]::SetAccessControl($Target, (New-Protection))
    # Again, now that nobody else can add anything.
    if ($isOpen -and -not (Test-Empty $Target)) { exit 2 }

    $protected = @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $Target | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') + '\' })
    foreach ($name in $Fixed) {
        $path = $name.Replace('/', '\').TrimEnd('\')
        # Without a drive Windows takes the current one, which is the system's when the tool is started from Windows.
        if ($path -match '^\\[^\\]') { $path = $env:SystemDrive + $path }
        if ($path -notmatch '^[A-Za-z]:\\.' -or -not (Test-Path -LiteralPath $path.Substring(0, 3))) { continue }
        $path = [IO.Path]::GetFullPath($path)
        if (@($protected | Where-Object { ($path + '\').StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count) { continue }
        if (Test-Path -LiteralPath $path) {
            if ((Test-Path -LiteralPath $path -PathType Container) -and -not (Test-Open $path)) { continue }
            Rename-Item -LiteralPath $path -NewName ((Split-Path $path -Leaf) + '.old-' + [guid]::NewGuid().ToString('N'))
        }
        # Missing folders above it get the same rights.
        $null = [IO.Directory]::CreateDirectory($path, (New-Protection))
        if (Test-Open $path) { exit 3 }
    }
    exit 0
} catch {
    Write-Output $_.Exception.Message
    exit 1
}
