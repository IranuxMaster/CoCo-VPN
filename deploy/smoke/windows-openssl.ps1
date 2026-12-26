# The part of windows-smoke.ps1 about the folders where OpenSSL looks for its settings and modules. Each file with OpenSSL
# holds three folders of the machine that built it. The programs name folders of their own instead, which are read from
# the environment of the running program. windows-smoke.ps1 provides Note and Check.

$opensslVariables = 'OPENSSL_CONF', 'OPENSSL_MODULES', 'OPENSSL_ENGINES'

function Test-ProtectedPath([string]$path) {
    if (-not $path) { return $false }
    # The programs are built with paths without a drive, too: Windows takes the drive the program is on.
    try { $full = [IO.Path]::GetFullPath($path, "$env:SystemDrive\") } catch { return $false }
    $roots = $env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $InstallRoot
    return @($roots | Where-Object { $_ -and $full.StartsWith("$($_.TrimEnd('\'))\", [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
}

# The value of a variable in the environment of a running 64-bit process.
function Get-ProcessVariables([int]$id) {
    if (-not ('Smoke.Environment' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
namespace Smoke {
    public static class Environment {
        [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int id);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool ReadProcessMemory(IntPtr process, IntPtr address, byte[] buffer, IntPtr size, out IntPtr read);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
        [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr process, int kind, IntPtr[] info, int size, out int length);
        static byte[] ReadAt(IntPtr process, long address, int size) {
            var buffer = new byte[size];
            IntPtr read;
            if (!ReadProcessMemory(process, new IntPtr(address), buffer, new IntPtr(size), out read)) throw new Win32Exception();
            return buffer;
        }
        public static string[] Read(int id) {
            IntPtr process = OpenProcess(0x1010, false, id);
            if (process == IntPtr.Zero) throw new Win32Exception();
            try {
                var info = new IntPtr[6];
                int length;
                if (NtQueryInformationProcess(process, 0, info, 6 * IntPtr.Size, out length) != 0) throw new InvalidOperationException("no process information");
                long parameters = BitConverter.ToInt64(ReadAt(process, info[1].ToInt64() + 0x20, 8), 0);
                long environment = BitConverter.ToInt64(ReadAt(process, parameters + 0x80, 8), 0);
                long size = BitConverter.ToInt64(ReadAt(process, parameters + 0x3F0, 8), 0);
                if (size <= 0 || size > 1048576) throw new InvalidOperationException("no environment");
                return Encoding.Unicode.GetString(ReadAt(process, environment, (int)size)).Split('\0');
            } finally { CloseHandle(process); }
        }
    }
}
'@
    }
    return [Smoke.Environment]::Read($id)
}

function Test-OpenSslProcess([string]$name) {
    $processes = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
    Check ($processes.Count -gt 0) "OpenSSL: $name runs"
    foreach ($process in $processes) {
        try {
            $lines = @(Get-ProcessVariables $process.Id)
            $values = @(foreach ($variable in $opensslVariables) {
                "$($lines | Where-Object { $_.StartsWith("$variable=", [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)".Split('=', 2)[1] })
            Note "  ${name}: $($values -join ', ')"
            Check (@($values | Where-Object { Test-ProtectedPath $_ }).Count -eq 3) "OpenSSL: $name names folders that only administrators can make"
        } catch { Check $false "OpenSSL: the environment of $name was read ($($_.Exception.Message))" }
    }
}

# Programs that never start by themselves: the app or the service starts them and hands on its own three values.
$opensslChildren = @{
    'openvpn' = 'started by the service; its values are read while it runs'
    'tun2socks' = 'started by the service'
    'dnstt-client' = 'started by the app'
}

# The fixed folders in a program file that holds OpenSSL; nothing for other files.
function Get-OpenSslFolders([string]$path) {
    $text = [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($path))
    [regex]::Matches($text, '(OPENSSLDIR|ENGINESDIR|MODULESDIR): "([^"\x00]{1,300})"') |
        ForEach-Object { [pscustomobject]@{ Name = $_.Groups[1].Value; Path = $_.Groups[2].Value } } | Sort-Object Name, Path -Unique
    if ($text.Contains('OPENSSL_CONF')) { [pscustomobject]@{ Name = 'uses'; Path = '' } }
}

# Whether an ordinary account could make or change the folder.
function Test-ClosedFolder([string]$path) {
    if (Test-ProtectedPath $path) { return $true }
    $full = [IO.Path]::GetFullPath($path, "$env:SystemDrive\")
    if (-not (Test-Path -LiteralPath $full -PathType Container)) { return $false }
    $acl = Get-Acl -LiteralPath $full
    $others = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object {
        $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -notin 'S-1-5-18', 'S-1-5-32-544' -and
        ($_.FileSystemRights -band -bnot ([Security.AccessControl.FileSystemRights]'ReadAndExecute, Synchronize')) })
    return $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -in 'S-1-5-18', 'S-1-5-32-544' -and $others.Count -eq 0
}

# The two programs of the installer framework: the installer sets the rights of their folders
# (deploy/installer/qif/protect-folders.ps1).
function Test-OpenSslInstaller {
    foreach ($path in $InstallerPath, (Join-Path $InstallRoot 'maintenancetool.exe')) {
        $name = Split-Path $path -Leaf
        $folders = @(Get-OpenSslFolders $path)
        $fixed = @($folders | Where-Object { $_.Path })
        if ($folders.Count -eq 0) { Note "  ${name}: holds no OpenSSL"; continue }
        Note "  ${name}: holds OpenSSL; $(($fixed | ForEach-Object { "$($_.Name) $($_.Path)" }) -join ', ')"
        Check ($fixed.Count -ge 3) "OpenSSL: the fixed folders of $name are known"
        Check (@($fixed | Where-Object { -not (Test-ClosedFolder $_.Path) }).Count -eq 0) "OpenSSL: no ordinary account can make or change the folders of $name"
    }
}

# Prints the fixed folders of every installed file that holds OpenSSL, and refuses a program that nobody has looked at.
function Test-OpenSslFiles {
    Note 'Round: the folders of OpenSSL'
    $found = 0
    foreach ($file in Get-ChildItem -LiteralPath $InstallRoot -Recurse -File -Force | Where-Object { $_.Extension -in '.exe', '.dll' }) {
        if ($file.Name -eq 'maintenancetool.exe') { continue } # Test-OpenSslInstaller
        $folders = @(Get-OpenSslFolders $file.FullName)
        if ($folders.Count -eq 0) { continue }
        $found++
        Note "  $($file.Name): $(($folders | ForEach-Object { "$($_.Name) $($_.Path)" }) -join ', ')"
        # A library is loaded by these programs only.
        if ($file.Extension -ne '.exe' -or $file.BaseName -in $appName, $serviceName) { continue }
        $reason = $opensslChildren[$file.BaseName]
        Check ($null -ne $reason) "OpenSSL: it is known how $($file.Name) starts$(if ($reason) { " ($reason)" })"
    }
    Check ($found -gt 0) 'OpenSSL: the fixed folders were found in the installed files'
    Test-OpenSslInstaller
}
