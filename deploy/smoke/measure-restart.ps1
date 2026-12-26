# Temporary measurement, not a check: waits for a server that never answers, with logging on, and prints how the service
# ends if it does. To be removed before the merge.
function Measure-LongWait([string]$peerExe, [string]$localIp, [int]$port) {
    Note 'Measurement: a long wait for a server that does not answer, with logging on'
    $peer = $null
    $since = Get-Date
    try {
        $peer = Start-Peer $peerExe $port $true
        for ($round = 1; $round -le 4; $round++) {
            if ((Get-Service -Name $serviceName).Status -ne 'Running') { Start-Service -Name $serviceName; Start-Sleep -Seconds 3 }
            # The app switches the service's log on when it starts.
            $app = Start-Process -FilePath $appExe -WorkingDirectory $InstallRoot -PassThru
            Start-Sleep -Seconds 8
            $app.Kill()
            $app.WaitForExit()
            $id = [int](Get-CimInstance Win32_Service -Filter "Name = '$serviceName'").ProcessId
            $process = [Diagnostics.Process]::GetProcessById($id)
            $null = $process.Handle # keeps the exit code readable
            $size = (Get-Item -LiteralPath (Get-ServiceLog)).Length
            $service = Connect-Service
            $silent = New-Activation $peer.Config $localIp $false $false $false
            $silent.serverPort = $port + 1
            Send-Service $service $silent
            $watch = [Diagnostics.Stopwatch]::StartNew()
            while ($watch.Elapsed.TotalSeconds -lt 90 -and -not $process.HasExited) { Start-Sleep -Milliseconds 250 }
            $grown = (Get-Item -LiteralPath (Get-ServiceLog)).Length - $size
            if ($process.HasExited) {
                Note ('  LONG WAIT {0}: the service ended after {1:n1} s, exit code 0x{2:x8}, log grew by {3} bytes' -f $round, $watch.Elapsed.TotalSeconds, $process.ExitCode, $grown)
            } else {
                Note ('  LONG WAIT {0}: the service still runs after {1:n1} s, log grew by {2} bytes' -f $round, $watch.Elapsed.TotalSeconds, $grown)
                Send-Service $service @{ type = 'deactivate' }
            }
            $service.Pipe.Dispose()
            Start-Sleep -Seconds 2
        }
    } catch {
        Note "  measurement stopped: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
    } finally {
        if ((Get-Service -Name $serviceName).Status -ne 'Running') { Start-Service -Name $serviceName }
        $null = Wait-TunnelGone
        Stop-Peer $peer
    }
}
