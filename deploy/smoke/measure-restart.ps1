# Temporary measurement, not a check: how the service that the installer set up comes back after it ends unexpectedly, and
# what the app does then. To be removed before the merge.
Add-Type -Namespace Smoke -Name Remote -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
public static extern System.IntPtr OpenProcess(uint access, bool inherit, int id);
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
public static extern System.IntPtr CreateRemoteThread(System.IntPtr process, System.IntPtr attributes, System.UIntPtr stack, System.IntPtr start, System.IntPtr parameter, uint flags, System.IntPtr id);
[System.Runtime.InteropServices.DllImport("kernel32.dll")]
public static extern bool CloseHandle(System.IntPtr handle);
'@

function Show-RecoverySettings([string]$when) {
    Note "  recovery settings ${when}: $(((& sc.exe qfailure $serviceName 5000) | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ' | ')"
}

function Get-ServiceProcessId { [int](Get-CimInstance Win32_Service -Filter "Name = '$serviceName'").ProcessId }

# Ends the test machine's own service: by force, or by a thread that has no code, so that Windows sees a crash.
function Stop-Unexpectedly([int]$id, [bool]$crash) {
    if (-not $crash) { Stop-Process -Id $id -Force; return }
    $process = [Smoke.Remote]::OpenProcess(0x1FFFFF, $false, $id)
    $thread = [Smoke.Remote]::CreateRemoteThread($process, [IntPtr]::Zero, [UIntPtr]::Zero, [IntPtr]1, [IntPtr]::Zero, 0, [IntPtr]::Zero)
    Note "  thread made: $($thread -ne [IntPtr]::Zero)"
    [void][Smoke.Remote]::CloseHandle($process)
}

function Test-ProcessGone([int]$id) { $null -eq (Get-Process -Id $id -ErrorAction SilentlyContinue) }

function Measure-Return([string]$name, [bool]$crash) {
    $old = Get-ServiceProcessId
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Stop-Unexpectedly $old $crash
    $gone = $null; $new = $null; $pipe = $null
    while ($watch.Elapsed.TotalSeconds -lt 90 -and $null -eq $pipe) {
        if ($null -eq $gone -and (Test-ProcessGone $old)) { $gone = $watch.Elapsed.TotalSeconds }
        $id = Get-ServiceProcessId
        if ($null -eq $new -and $id -ne 0 -and $id -ne $old) { $new = $watch.Elapsed.TotalSeconds }
        if ($null -ne $new -and (Test-Path '\\.\pipe\cocovpn')) { $pipe = $watch.Elapsed.TotalSeconds }
        Start-Sleep -Milliseconds 200
    }
    Note ("  RETURN {0}: old process gone after {1:n1} s, new process after {2:n1} s, ready after {3:n1} s" -f $name, $gone, $new, $pipe)
}

function Measure-ServiceRestart([string]$peerExe, [string]$localIp, [int]$port) {
    Note 'Measurement: the service ends unexpectedly'
    $since = Get-Date
    $otherVpn = 'AmneziaWGTunnel$AmneziaVPN'
    $settings = 'HKCU:\Software\CoCoVPN\CoCoVPN'
    $peer = $null
    $app = $null
    try {
        Show-RecoverySettings 'after the installer was clicked through'
        Stop-Service -Name $otherVpn
        Measure-Return 'ended by force' $false
        Measure-Return 'crashed' $true

        $peer = Start-Peer $peerExe $port $true
        $config = $peer.Config
        Remove-Item -LiteralPath $settings -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -Path "$settings\Conf" -Force | Out-Null
        New-ItemProperty -LiteralPath "$settings\Conf" -Name 'appLanguage' -PropertyType String -Value 'en_US' -Force | Out-Null
        $lines = @('[Interface]', "PrivateKey = $($config.clientPrivateKey)", "Address = $($config.clientIp)/32", 'DNS = 1.1.1.1, 1.0.0.1', 'MTU = 1280')
        $lines += $config.awg.PSObject.Properties | ForEach-Object { "$($_.Name) = $($_.Value)" }
        $lines += @('[Peer]', "PublicKey = $($config.peerPublicKey)", "PresharedKey = $($config.presharedKey)",
            "AllowedIPs = $($config.peerIp)/32", "Endpoint = ${localIp}:$($config.port)", 'PersistentKeepalive = 25')
        $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
        $start.WorkingDirectory = $cocoDir
        @('--import', ($lines -join "`n"), '--connect', '0') | ForEach-Object { $start.ArgumentList.Add($_) }
        $app = [System.Diagnostics.Process]::Start($start)
        Note "  app connected: $((Get-TunnelPage $config.peerIp 60) -eq $config.token)"
        $internetIp = Get-InternetIp
        foreach ($crash in $false, $true) {
            Start-Sleep -Seconds 3
            $old = Get-ServiceProcessId
            $watch = [Diagnostics.Stopwatch]::StartNew()
            Stop-Unexpectedly $old $crash
            while ($watch.Elapsed.TotalSeconds -lt 50) {
                $t = $watch.Elapsed.TotalSeconds
                $id = Get-ServiceProcessId
                $internet = Test-Internet $internetIp
                Note ("  STATE crash={0} t={1:n1} s={2} n={3} i={4}" -f [int]$crash, $t, $(if ($id -eq 0) { 0 } elseif ($id -eq $old) { 1 } else { 2 }), (Get-TunnelServiceCount), [int]$internet)
                $null = Test-AppText $app 'nothing has this text'
                Start-Sleep -Seconds 3
            }
            $null = Save-Screenshot "service-ended-$([int]$crash).png" -InLog
            $null = Invoke-AppButton $app 'Close'
            $page = (Get-TunnelPage $config.peerIp 3) -eq $config.token
            Note "  page without a press: $page"
            if (-not $page) {
                Note "  pressed Connect: $(Invoke-AppButton $app 'Connect')"
                Note "  page after Connect: $((Get-TunnelPage $config.peerIp 45) -eq $config.token)"
            }
            $null = Save-Screenshot "service-back-$([int]$crash).png" -InLog
        }
    } catch {
        Note "  measurement stopped: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
    } finally {
        if ($app -and -not $app.HasExited) { $app.Kill(); $app.WaitForExit() }
        Restart-Service -Name $serviceName -Force -ErrorAction SilentlyContinue
        $null = Wait-TunnelGone
        Stop-Peer $peer
        Show-ServiceEnds $since
        Start-Service -Name $otherVpn -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }
}
