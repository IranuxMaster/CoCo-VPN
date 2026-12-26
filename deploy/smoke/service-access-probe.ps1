# Run by windows-service-access.ps1, partly as another account. Writes one JSON object to -Output.
# connect: opens the service's pipes and notes whether the service speaks to this program, and which files it may change.
# serve: takes the place of the service on its main pipe, says what the service says first, and counts what comes back.
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('connect', 'serve')] [string]$Mode,
    [Parameter(Mandatory)] [string]$Output,
    [string]$InstallRoot,
    [string]$Greeting,
    [int]$Seconds = 30
)

$ErrorActionPreference = 'Stop'
$result = [ordered]@{
    account = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    session = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
    isAdministrator = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# What the service sends first, or after $request; '' when it closes the pipe or stays silent.
function Read-Pipe([string]$name, [string]$request) {
    $pipe = [System.IO.Pipes.NamedPipeClientStream]::new('.', $name, 'InOut', 'Asynchronous')
    try {
        $pipe.Connect(10000)
        $result.opened++
        if ($request) {
            $bytes = [Text.Encoding]::UTF8.GetBytes("$request`n")
            $pipe.Write($bytes, 0, $bytes.Length)
        }
        # Until the service is silent: it speaks in several pieces.
        $all = [System.IO.MemoryStream]::new()
        $buffer = [byte[]]::new(65536)
        $read = $pipe.ReadAsync($buffer, 0, $buffer.Length)
        while ($read.Wait($(if ($all.Length) { 1000 } else { 5000 })) -and $read.Result -gt 0) {
            $all.Write($buffer, 0, $read.Result)
            $read = $pipe.ReadAsync($buffer, 0, $buffer.Length)
        }
        return [Convert]::ToBase64String($all.ToArray())
    } catch {
        return ''
    } finally {
        $pipe.Dispose()
    }
}

function Test-Write([string]$path) {
    try { [IO.File]::Open($path, 'OpenOrCreate', 'Write', 'ReadWrite').Dispose(); return $true } catch { return $false }
}
function Test-Read([string]$path) {
    try { $null = [IO.Directory]::GetFileSystemEntries($path); return $true } catch { return $false }
}

try {
    if ($Mode -eq 'connect') {
        $result.opened = 0
        $result.main = Read-Pipe 'local:CoCoVpnIpcInterface' ''
        $result.tunnels = Read-Pipe 'cocovpn' '{"type":"status"}'
        $data = Join-Path $env:ProgramData 'CoCoVPN'
        $run = Join-Path $InstallRoot 'run'
        $result.writable = @(@("$InstallRoot\new.txt", "$InstallRoot\post_install.cmd", "$InstallRoot\CoCoVPN-service.exe", "$data\new.txt",
                "$data\log\new.txt", "$data\log\CoCoVPN-service.log", "$run\new.txt") | Where-Object { Test-Write $_ })
        $result.readsPrivateFolder = Test-Read $run
        # A second program that answers under the names of the service.
        $result.served = @('local:CoCoVpnIpcInterface', 'cocovpn' | Where-Object {
            try { [System.IO.Pipes.NamedPipeServerStream]::new($_, 'InOut', -1).Dispose(); $true } catch { $false }
        })
    } else {
        $security = [System.IO.Pipes.PipeSecurity]::new()
        $everyone = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
        $security.AddAccessRule([System.IO.Pipes.PipeAccessRule]::new($everyone, 'ReadWrite', 'Allow'))
        $security.AddAccessRule([System.IO.Pipes.PipeAccessRule]::new([Security.Principal.WindowsIdentity]::GetCurrent().User, 'FullControl', 'Allow'))
        $hello = [Convert]::FromBase64String($Greeting)
        $result.connections = 0
        $result.received = 0
        $deadline = (Get-Date).AddSeconds($Seconds)
        while ((Get-Date) -lt $deadline) {
            try {
                $pipe = [System.IO.Pipes.NamedPipeServerStreamAcl]::Create('local:CoCoVpnIpcInterface', 'InOut', 10, 'Byte', 'Asynchronous', 0, 0, $security)
            } catch {
                # The name can still belong to the service that has just stopped.
                $result.waited = $_.Exception.GetType().Name
                Start-Sleep -Milliseconds 500
                continue
            }
            Set-Content -LiteralPath "$Output.ready" -Value 'ready'
            try {
                $wait = $pipe.WaitForConnectionAsync()
                while (-not $wait.Wait(500) -and (Get-Date) -lt $deadline) { }
                if (-not $pipe.IsConnected) { continue }
                $result.connections++
                $pipe.Write($hello, 0, $hello.Length)
                $buffer = [byte[]]::new(4096)
                $read = $pipe.ReadAsync($buffer, 0, $buffer.Length)
                if ($read.Wait(3000)) { $result.received += $read.Result }
            } catch {
                # The app closed the pipe.
            } finally {
                $pipe.Dispose()
            }
        }
    }
} catch {
    $result.error = $_.Exception.GetType().Name
}
$result | ConvertTo-Json -Compress | Set-Content -LiteralPath "$Output.part" -Encoding utf8
Move-Item -LiteralPath "$Output.part" -Destination $Output -Force
