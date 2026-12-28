# The VPN part of windows-smoke.ps1, which loads this file and provides Note and Check.
# It asks the installed background service for a tunnel, with the same message the app sends
# (client/mozilla/localsocketcontroller.cpp), to a throwaway peer on this machine (tunnel-peer/), and fetches a page
# through it. Rounds: WireGuard, a peer the tunnel must refuse, AmneziaWG, a server that goes away and comes back, the app
# itself, the kill switch when a connection ends or fails, the app with the real OpenVPN program, a wake-up
# (windows-wake.ps1), a service that starts again (windows-service-return.ps1) and Quit in the tray while the internet is
# blocked (windows-quit.ps1). Not covered: the app's other
# buttons, a remote server, the kill switch with all traffic in the tunnel, traffic through the OpenVPN tunnel (its
# test server has no network adapter), split tunnelling and a default route through the tunnel.

. (Join-Path $PSScriptRoot 'windows-wake.ps1')
. (Join-Path $PSScriptRoot 'windows-service-return.ps1')
. (Join-Path $PSScriptRoot 'windows-quit.ps1')

$tunnelPipePrefix = 'ProtectedPrefix\Administrators\AmneziaWG\'
$tunnelServiceFilter = 'Name = ''AmneziaWGTunnel$CoCoVPN'''

. (Join-Path $PSScriptRoot 'tunnel-settings.ps1')

# Sends one request to the tunnel's own control pipe and returns the reply ('' when the pipe cannot be used).
function Invoke-TunnelPipe([string]$tunnelName, [string]$request) {
    $pipe = New-Object System.IO.Pipes.NamedPipeClientStream '.', ($tunnelPipePrefix + $tunnelName), 'InOut'
    try {
        $pipe.Connect(3000)
        $bytes = [Text.Encoding]::ASCII.GetBytes($request)
        $pipe.Write($bytes, 0, $bytes.Length)
        $pipe.Flush()
        $reader = New-Object System.IO.StreamReader $pipe
        $lines = @()
        while ($line = $reader.ReadLine()) { $lines += $line }
        return ($lines -join "`n")
    } catch {
        Note "  control pipe of '$tunnelName': $($_.Exception.Message)"
        return ''
    } finally {
        $pipe.Dispose()
    }
}

# Fetches the peer's page through the tunnel; returns the body, or '' after $seconds.
function Get-TunnelPage([string]$ip, [int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        try { return [string](Invoke-WebRequest -Uri "http://$ip/" -TimeoutSec 5 -NoProxy).Content } catch { $last = $_.Exception.Message; Start-Sleep -Seconds 1 }
    }
    Note "  no page through the tunnel: $last"
    return ''
}

# This version does not offer to choose apps, so the service leaves the split tunnel driver alone. With -AppChosen the app has
# connected with logs on and an app chosen: the service's log then says that it stays in the VPN.
function Test-NoAppDriver([string]$case, [switch]$AppChosen) {
    if (-not ('CoCoTest.Device' -as [type])) {
        Add-Type -Namespace CoCoTest -Name Device -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint mode, uint flags, IntPtr template);
public static int OpenError(string name) {
    using (var handle = CreateFileW(name, 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero)) { return handle.IsInvalid ? Marshal.GetLastWin32Error() : 0; }
}
'@
    }
    $driver = Get-CimInstance Win32_SystemDriver -Filter "Name = 'CoCoVPNSplitTunnel'"
    Check ($null -eq $driver -or $driver.State -eq 'Stopped') "${case}: the split tunnel driver is not running (state '$($driver.State)')"
    $openError = [CoCoTest.Device]::OpenError('\\.\MULLVADSPLITTUNNEL')
    Check ($openError -eq 2) "${case}: the split tunnel driver has no device (error $openError)"
    if (-not $AppChosen) { return }
    Check ("$((Get-ItemProperty -LiteralPath $logSettings).appsSplitTunnelingEnabled)" -eq 'true') "${case}: an app is chosen"
    $log = "$((Read-Logs 'service').Text)"
    Check ($log.Contains('Apps cannot be kept out of the VPN now') -and -not $log.Contains('WindowsSplitTunnel')) "${case}: the service's log says that all apps stay in the VPN, and has no line of the driver"
}

function ConvertTo-Hex([string]$base64) { [Convert]::ToHexString([Convert]::FromBase64String($base64)).ToLowerInvariant() }

function Start-Peer([string]$peerExe, [int]$port, [bool]$awg, [string]$keysPath) {
    $configPath = Join-Path $env:TEMP "tunnel-peer-$port.json"
    Remove-Item -LiteralPath $configPath -ErrorAction SilentlyContinue
    $peerArguments = @('-port', $port, '-out', "`"$configPath`"")
    if ($awg) { $peerArguments += '-awg' }
    if ($keysPath) { $peerArguments += @('-keys', "`"$keysPath`"") }
    $process = Start-Process -FilePath $peerExe -ArgumentList $peerArguments -PassThru -NoNewWindow `
        -RedirectStandardOutput (Join-Path $OutputDirectory "peer-$port.out.log") -RedirectStandardError (Join-Path $OutputDirectory "peer-$port.err.log")
    try {
        for ($i = 0; $i -lt 20 -and -not (Test-Path -LiteralPath $configPath); $i++) { Start-Sleep -Milliseconds 500 }
        $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    } catch {
        # Its last lines say why it did not start, for example a port that Windows keeps. They hold no key.
        Get-Content -LiteralPath (Join-Path $OutputDirectory "peer-$port.err.log") -Tail 3 -ErrorAction SilentlyContinue | ForEach-Object { Note "  peer: $_" }
        if (-not $process.HasExited) { $process.Kill() }
        throw
    } finally {
        Remove-Item -LiteralPath $configPath -ErrorAction SilentlyContinue
    }
    # windows-logs.ps1 looks for these in the logs.
    Add-LogSecret 'private key' $config.clientPrivateKey
    Add-LogSecret 'preshared key' $config.presharedKey
    return [pscustomobject]@{ Process = $process; Config = $config; Log = (Join-Path $OutputDirectory "peer-$port.err.log") }
}

# Ends the peer and shows the receive errors it met.
function Stop-Peer($peer) {
    if (-not $peer) { return }
    if (-not $peer.Process.HasExited) { $peer.Process.Kill() }
    $null = $peer.Process.WaitForExit(5000)
    Get-Content -LiteralPath $peer.Log -ErrorAction SilentlyContinue | Where-Object { $_ -match 'receive error' } |
        Select-Object -First 10 | ForEach-Object { Note "  peer: $_" }
}

# The app's 'activate' message (LocalSocketController::activate).
function New-Activation($config, [string]$localIp, [bool]$refused, [bool]$killSwitch, [bool]$blockOnFailure) {
    $request = [ordered]@{
        type                   = 'activate'
        privateKey             = $config.clientPrivateKey
        deviceIpv4Address      = $config.clientIp
        deviceIpv6Address      = 'fd58:baa6:dead::1'
        serverPublicKey        = $config.peerPublicKey
        # The tunnel accepts only a 32-byte key, so this one makes it refuse the peer.
        serverPskKey           = if ($refused) { [Convert]::ToBase64String([byte[]](1..16)) } else { $config.presharedKey }
        serverIpv4AddrIn       = $localIp
        deviceMTU              = '1280'
        serverPort             = $config.port
        serverIpv4Gateway      = $localIp
        persistentKeepalive    = '25'
        primaryDnsServer       = '1.1.1.1'
        secondaryDnsServer     = '1.0.0.1'
        allowedIPAddressRanges = @(@{ address = $config.peerIp; range = 32; isIpv6 = $false })
        excludedAddresses      = @($localIp)
        vpnDisabledApps        = @()
        allowedDnsServers      = @()
        killSwitchOption       = if ($killSwitch) { 'true' } else { 'false' }
        blockOnFailure         = $blockOnFailure
    }
    foreach ($parameter in $config.awg.PSObject.Properties) { $request[$parameter.Name] = $parameter.Value }
    return $request
}

function Connect-Service {
    $pipe = New-Object System.IO.Pipes.NamedPipeClientStream '.', 'cocovpn', 'InOut', 'Asynchronous'
    $pipe.Connect(10000)
    return [pscustomobject]@{ Pipe = $pipe; Reader = (New-Object System.IO.StreamReader $pipe); Pending = $null }
}

function Send-Service($service, $message) {
    $bytes = [Text.Encoding]::UTF8.GetBytes(($message | ConvertTo-Json -Compress -Depth 5) + "`n")
    $service.Pipe.Write($bytes, 0, $bytes.Length)
    $service.Pipe.Flush()
}

# Waits for one of the $wanted messages and returns it; an object with type 'nothing' after $seconds.
function Wait-Service($service, [string[]]$wanted, [int]$seconds = 45) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        if ($null -eq $service.Pending) { $service.Pending = $service.Reader.ReadLineAsync() }
        if (-not $service.Pending.Wait(1000)) { continue }
        $line = $service.Pending.Result
        $service.Pending = $null
        if ($null -eq $line) { break }
        $message = $line | ConvertFrom-Json
        Note "  the service answered: $($message.type)$(if ($message.type -eq 'activationFailed') { ", trafficBlocked $($message.trafficBlocked)" })"
        if ($message.type -in $wanted) { return $message }
    }
    Note "  no answer of type $($wanted -join ' / ') in $seconds s"
    return [pscustomobject]@{ type = 'nothing' }
}

function Get-TunnelServiceCount { @(Get-CimInstance Win32_Service -Filter $tunnelServiceFilter).Count }

function Wait-TunnelGone {
    for ($i = 0; $i -lt 20 -and (Get-TunnelServiceCount) -gt 0; $i++) { Start-Sleep -Milliseconds 500 }
    return (Get-TunnelServiceCount) -eq 0
}

function Test-Tunnel([string]$name, [string]$peerExe, [string]$localIp, [int]$port, [bool]$awg, [bool]$refused, [bool]$isLogging = $true) {
    Start-Round $name
    $peer = $null
    $service = $null
    $watch = $null
    $since = (Get-Date).AddSeconds(-1)
    try {
        $peer = Start-Peer $peerExe $port $awg
        $config = $peer.Config
        $keys = @($config.clientPrivateKey, $config.presharedKey)
        $service = Connect-Service
        $watch = Start-MemoryWatch
        $startsBefore = Get-LoggedStartCount
        $logs = @($tunnelLog) + @(if ($isLogging) { Get-ServiceLog })
        Send-Service $service (New-Activation $config $localIp $refused $false $false)
        # 'connected' comes after a handshake.
        $answer = Wait-Service $service @('connected', 'disconnected', 'backendFailure', 'activationFailed')

        Stop-MemoryWatch $watch $name
        $watch = $null
        if ($isLogging) { Check ((Get-LoggedStartCount) -gt $startsBefore) "${name}: the service's log covers this start" }
        Test-NoKeyForms $name 'after the start' $keys $since 0 $logs

        if ($refused) {
            Check ($answer.type -eq 'activationFailed') "${name}: the service reports that the connection failed"
            Check ($answer.trafficBlocked -eq $false) "${name}: a first connection that fails does not block traffic"
            Check ((Get-TunnelServiceCount) -eq 0) "${name}: no tunnel service is left behind"
            return
        }

        # The control pipe is named after the tunnel, and so is the network adapter: the peer must have arrived there.
        $adapter = Get-NetAdapter -IncludeHidden | Where-Object { $_.InterfaceDescription -match 'WireGuard|Wintun|Amnezia|Userspace' -and $_.Status -eq 'Up' } | Select-Object -First 1
        $tunnelName = if ($adapter) { $adapter.Name } else { '' }
        Note "  tunnel adapter: '$tunnelName' ($($adapter.InterfaceDescription))"
        if (-not $adapter) { Get-NetAdapter -IncludeHidden | Where-Object Status -eq 'Up' | ForEach-Object { Note "  adapter up: '$($_.Name)' ($($_.InterfaceDescription))" } }
        [IO.Directory]::GetFiles('\\.\pipe\') | Where-Object { $_ -match 'AmneziaWG' } | ForEach-Object { Note "  pipe: $_" }
        $hasPeer = $false
        if ($tunnelName) {
            $hasPeer = (Invoke-TunnelPipe $tunnelName "get=1`n`n") -match "public_key=$(ConvertTo-Hex $config.peerPublicKey)"
        }
        Check $hasPeer "${name}: the app's service gave the server to the tunnel '$tunnelName'"
        Check ($answer.type -eq 'connected') "${name}: the service reports a connection"
        $page = if ($answer.type -eq 'connected') { Get-TunnelPage $config.peerIp 20 } else { '' }
        Check ($page -eq $config.token) "${name}: a page was fetched through the tunnel"

        if (-not $hasPeer -and $tunnelName) {
            # Tells a fault in the app from a fault in this test: does the tunnel work when given the server directly?
            $reply = Invoke-TunnelPipe $tunnelName ("set=1`npublic_key=$(ConvertTo-Hex $config.peerPublicKey)`npreshared_key=$(ConvertTo-Hex $config.presharedKey)`n" +
                "endpoint=${localIp}:$($config.port)`nreplace_allowed_ips=true`nallowed_ip=$($config.peerIp)/32`n`n")
            Note "  DIAGNOSIS server given to the tunnel by this script: reply '$reply', page fetched: $((Get-TunnelPage $config.peerIp 20) -eq $config.token)"
        }

        Send-Service $service @{ type = 'deactivate' }
        Check (Wait-TunnelGone) "${name}: disconnecting removes the tunnel"
        Test-NoKeyForms $name 'after the disconnect' $keys $since 0 $logs
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($watch) { $watch.State.Stop = $true }
        if ($service) { $service.Pipe.Dispose() }
        Stop-Peer $peer
    }
}

# The server goes away for 15 s while the tunnel is in use, and comes back on the same port with the same keys.
function Test-Restart([string]$name, [string]$peerExe, [string]$localIp, [int]$port, [bool]$awg, [bool]$killSwitch, [bool]$holdPort) {
    Start-Round $name
    $holder = $null
    $keysPath = Join-Path $env:TEMP "tunnel-peer-$port.keys"
    $peer = $null
    $service = $null
    try {
        Remove-Item -LiteralPath $keysPath -ErrorAction SilentlyContinue
        $peer = Start-Peer $peerExe $port $awg $keysPath
        $config = $peer.Config
        $service = Connect-Service
        Send-Service $service (New-Activation $config $localIp $false $killSwitch $false)
        Check ((Wait-Service $service @('connected', 'activationFailed')).type -eq 'connected') "${name}: connected"
        Check ((Get-TunnelPage $config.peerIp 20) -eq $config.token) "${name}: a page was fetched before the restart"

        Stop-Peer $peer
        # With $holdPort something still takes the packets, as when a server hangs, but nothing answers: a comparison
        # that needs no patch in the tunnel library.
        if ($holdPort) { $holder = [System.Net.Sockets.UdpClient]::new($port) }
        # These requests are the traffic that finds no server.
        Check ((Get-TunnelPage $config.peerIp 15) -eq '') "${name}: no page while the server is away"
        if ($holder) { $holder.Dispose(); $holder = $null }
        $peer = Start-Peer $peerExe $port $awg $keysPath
        Check ($peer.Config.token -eq $config.token) "${name}: the same server is back"
        $since = Get-Date
        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: a page comes through again without a new connection"
        Note "  $([int]((Get-Date) - $since).TotalSeconds) s after the server came back"

        Send-Service $service @{ type = 'deactivate' }
        Check (Wait-TunnelGone) "${name}: disconnecting removes the tunnel"
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        # The tunnel outlives the pipe, and would disturb the next rounds.
        if ($service) { try { Send-Service $service @{ type = 'deactivate' }; $null = Wait-TunnelGone } catch { }; $service.Pipe.Dispose() }
        if ($holder) { $holder.Dispose() }
        Stop-Peer $peer
        Remove-Item -LiteralPath $keysPath -ErrorAction SilentlyContinue
    }
}

# The server is not there yet when the user connects: nothing listens on its port for the first 8 s.
function Test-LateServer([string]$name, [string]$peerExe, [string]$localIp, [int]$port) {
    Start-Round $name
    $keysPath = Join-Path $env:TEMP "tunnel-peer-$port.keys"
    $peer = $null
    $service = $null
    try {
        Remove-Item -LiteralPath $keysPath -ErrorAction SilentlyContinue
        $peer = Start-Peer $peerExe $port $true $keysPath
        $config = $peer.Config
        Stop-Peer $peer
        $peer = $null
        $service = Connect-Service
        Send-Service $service (New-Activation $config $localIp $false $false $false)
        Check ((Wait-Service $service @('connected', 'activationFailed') 8).type -eq 'nothing') "${name}: no answer while the server is away"
        $peer = Start-Peer $peerExe $port $true $keysPath
        # The app gives up 30 s after the start, the service itself does not.
        Check ((Wait-Service $service @('connected', 'activationFailed') 20).type -eq 'connected') "${name}: connected once the server is there"
        Check ((Get-TunnelPage $config.peerIp 20) -eq $config.token) "${name}: a page was fetched through the tunnel"

        Send-Service $service @{ type = 'deactivate' }
        Check (Wait-TunnelGone) "${name}: disconnecting removes the tunnel"
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        # The tunnel outlives the pipe, and would disturb the next rounds.
        if ($service) { try { Send-Service $service @{ type = 'deactivate' }; $null = Wait-TunnelGone } catch { }; $service.Pipe.Dispose() }
        Stop-Peer $peer
        Remove-Item -LiteralPath $keysPath -ErrorAction SilentlyContinue
    }
}

# Whether this process can open a connection to the internet, outside the tunnel.
function Test-Internet([string]$ip) {
    $client = New-Object System.Net.Sockets.TcpClient
    try { return ($client.ConnectAsync($ip, 443).Wait(5000) -and $client.Connected) }
    catch { Note "  outside the tunnel: $($_.Exception.GetBaseException().Message)"; return $false }
    finally { $client.Dispose() }
}

# Tries an address again and again in the background until Stop-Probe, which returns the number of tries and of successes.
# With an own address, it starts from there, so Windows sends it by that network card.
function Start-Probe([string]$ip, [string]$from = '0.0.0.0') {
    $state = [hashtable]::Synchronized(@{ Stop = $false; Tries = 0; Successes = 0 })
    $job = Start-ThreadJob -ArgumentList $ip, $state, $from -ScriptBlock {
        param($ip, $state, $from)
        while (-not $state.Stop) {
            $client = [System.Net.Sockets.TcpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Parse($from), 0))
            try { if ($client.ConnectAsync($ip, 443).Wait(500) -and $client.Connected) { $state.Successes++ } } catch { } finally { $client.Dispose() }
            $state.Tries++
            Start-Sleep -Milliseconds 100
        }
    }
    return [pscustomobject]@{ Job = $job; State = $state }
}

function Stop-Probe($probe) {
    $probe.State.Stop = $true
    $probe.Job | Wait-Job -Timeout 10 | Out-Null
    $probe.Job | Remove-Job -Force
    Note "  outside address: $($probe.State.Successes) of $($probe.State.Tries) tries got through"
    return $probe.State
}

function Wait-Internet([string]$ip, [int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    do { if (Test-Internet $ip) { return $true }; Start-Sleep -Seconds 1 } while ((Get-Date) -lt $deadline)
    return $false
}

# An address outside the tunnel. Looked up once, before the first block.
function Get-InternetIp {
    if (-not $script:internetIp) {
        $script:internetIp = ([System.Net.Dns]::GetHostAddresses('github.com') | Where-Object AddressFamily -eq 'InterNetwork' | Select-Object -First 1).IPAddressToString
    }
    return $script:internetIp
}

# Whether names can be looked up, which every browser needs. Windows takes a moment to change its DNS servers.
function Wait-Lookup([int]$seconds) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            $null = [System.Net.Dns]::GetHostAddresses('github.com')
            Note "  names can be looked up after $([Math]::Round($watch.Elapsed.TotalSeconds, 1)) s"
            return $true
        } catch { Start-Sleep -Milliseconds 250 }
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    return $false
}

# Presses a button of the app by its text, through Windows UI Automation, as a screen reader does.
function Invoke-AppButton([System.Diagnostics.Process]$app, [string]$text) {
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    $ofApp = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ProcessIdProperty), $app.Id
    for ($i = 0; $i -lt 10; $i++) {
        foreach ($window in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofApp)) {
            $buttons = @($window.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object {
                $_.Current.Name -eq $text -and -not $_.Current.IsOffscreen -and $_.GetSupportedPatterns() -contains [System.Windows.Automation.InvokePattern]::Pattern })
            if ($buttons.Count -gt 0) {
                $buttons[0].GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                return $true
            }
        }
        Start-Sleep -Seconds 1
    }
    foreach ($window in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofApp)) {
        $names = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.Name } | ForEach-Object { "$($_.Current.ControlType.ProgrammaticName -replace '^ControlType\.', '') '$($_.Current.Name)'" }
        Note "  no button '$text'; the app shows: $($names -join ', ')"
    }
    return $false
}

# Whether the app shows a text that contains $text, looked up in the same way.
function Test-AppText([System.Diagnostics.Process]$app, [string]$text) {
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    $ofApp = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ProcessIdProperty), $app.Id
    $names = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofApp) | ForEach-Object {
        $_.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) } |
        Where-Object { -not $_.Current.IsOffscreen } | ForEach-Object { $_.Current.Name } | Where-Object { $_ })
    if ($names | Where-Object { $_.Contains($text) }) { return $true }
    Note "  no text '$text'; the app shows: $($names -join ' | ')"
    return $false
}

function Add-MouseType {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    if (-not ('Smoke.Mouse' -as [type])) {
        Add-Type -Namespace Smoke -Name Mouse -MemberDefinition @'
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
public struct Point { public int X; public int Y; }
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool ClientToScreen(System.IntPtr window, ref Point point);
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool SetWindowPos(System.IntPtr window, System.IntPtr after, int x, int y, int width, int height, uint flags);
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern void mouse_event(uint flags, int x, int y, uint data, System.UIntPtr extra);
'@
    }
}

# Clicks in the app's window, whose content is 600 x 800 on Windows until Set-AppSmallest. For what has no name that Invoke-AppButton
# could use. The window is taller than the runner's screen, so it is moved until its lower end is above the taskbar.
function Invoke-AppClick([System.Diagnostics.Process]$app, [int]$x, [int]$y, [int]$height = 800) {
    Add-MouseType
    $app.Refresh()
    $window = $app.MainWindowHandle
    $title = New-Object Smoke.Mouse+Point
    $null = [Smoke.Mouse]::SetWindowPos($window, [IntPtr](-1), 0, 0, 0, 0, 1) # in front of everything, same size
    $null = [Smoke.Mouse]::ClientToScreen($window, [ref]$title)
    $top = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea.Bottom - $height - $title.Y
    $null = [Smoke.Mouse]::SetWindowPos($window, [IntPtr](-1), 0, [Math]::Min(0, $top), 0, 0, 1)
    Start-Sleep -Milliseconds 500
    $target = New-Object Smoke.Mouse+Point
    $target.X = $x; $target.Y = $y
    $null = [Smoke.Mouse]::ClientToScreen($window, [ref]$target)
    $null = [Smoke.Mouse]::SetCursorPos($target.X, $target.Y)
    Start-Sleep -Milliseconds 200
    [Smoke.Mouse]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)
    [Smoke.Mouse]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 1300
}

# Makes the app's window as small as it can be. The app keeps it at its smallest size, 360 x 640.
function Set-AppSmallest([System.Diagnostics.Process]$app) {
    Add-MouseType
    $app.Refresh()
    $null = [Smoke.Mouse]::SetWindowPos($app.MainWindowHandle, [IntPtr](-1), 0, 0, 100, 100, 0)
    Start-Sleep -Seconds 1
}

# A server's name is shown as text, whatever it holds: the app must not contact the address of an image in it. Then the
# server with the link is removed, and the message about it must show the name the same way.
function Test-NameIsText {
    $name = 'name as text'
    Start-Round $name
    $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 0
    $app = $null
    try {
        $listener.Start()
        $port = $listener.LocalEndpoint.Port
        (New-Object System.Net.Sockets.TcpClient '127.0.0.1', $port).Dispose()
        Start-Sleep -Milliseconds 500
        Check $listener.Pending() "${name}: the listener notices a connection"
        $listener.AcceptTcpClient().Dispose()
        # In English and without the servers of the rounds before, so that the pages look the same in every run
        $settings = 'HKCU:\Software\CoCoVPN\CoCoVPN'
        Set-ItemProperty -Path "$settings\Conf" -Name 'appLanguage' -Value 'en_US'
        Remove-Item -LiteralPath "$settings\Servers" -Recurse
        foreach ($text in "<img src=`"http://127.0.0.1:$port/name`" width=`"40`" height=`"40`">", '<a href="x">link</a>') {
            $server = @{ description = $text; hostName = $text; defaultContainer = 'amnezia-xray'
                containers = @(@{ container = 'amnezia-xray'; xray = @{ last_config = '{}' } }) } | ConvertTo-Json -Depth 5 -Compress
            $key = 'vpn://' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($server)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
            $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
            $start.WorkingDirectory = $InstallRoot
            @('--import', $key) | ForEach-Object { $start.ArgumentList.Add($_) }
            $app = [System.Diagnostics.Process]::Start($start)
            $isShown = $false
            for ($i = 0; $i -lt 10 -and -not $isShown; $i++) {
                Start-Sleep -Seconds 2
                $isShown = Test-AppText $app $text
            }
            $null = Save-Screenshot "app-name-$(if ($text -like '<img*') { 'image' } else { 'link' }).png" -InLog
            Check $isShown "${name}: the home page has the name '$text'"
            Start-Sleep -Seconds 3
            Check (-not $app.HasExited -and -not $listener.Pending()) "${name}: the app did not contact the address in it"
            if ($text -like '<a *') {
                # Settings, Servers, the second server, Management, Remove server from application
                foreach ($place in @(351, 768), @(108, 115), @(41, 250), @(451, 188), @(137, 243)) { Invoke-AppClick $app $place[0] $place[1] }
                $null = Save-Screenshot 'app-name-remove.png' -InLog
                Invoke-AppClick $app 300 676 # Continue
                Check (Test-AppText $app "Server '$text' was removed") "${name}: the message after removing has the name '$text'"
                $null = Save-Screenshot 'app-name-removed.png' -InLog
                Check (-not $app.HasExited -and -not $listener.Pending()) "${name}: the app did not contact the address while a server was removed"
            }
            $app.Kill()
            Wait-Exit $app
        }
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($app -and -not $app.HasExited) { $app.Kill() }
        $listener.Stop()
    }
}

# The KillSwitch page in both languages, also for someone to look at. In the smallest window the switch is turned off: the app
# asks first, and the page says what being off means. The app has only the server that Test-NameIsText left.
function Test-KillSwitchPage {
    $name = 'the KillSwitch page'
    Start-Round $name
    $settings = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
    $restored = 'HKCU:\Software\CoCoVPN\CoCoVPN\Restored'
    $app = $null
    try {
        foreach ($language in 'en_US', 'fa_IR') {
            $isPersian = $language -eq 'fa_IR'
            $sentence = if ($isPersian) { 'شرکت اینترنت شما می‌تواند نام سایت‌هایی را که باز می‌کنید ببیند' } else { 'your internet provider can see the names of the sites you open' }
            Set-ItemProperty -Path $settings -Name 'appLanguage' -Value $language
            Remove-ItemProperty -LiteralPath $settings -Name 'killSwitchEnabled' -ErrorAction SilentlyContinue
            $app = Start-Process -FilePath $appExe -WorkingDirectory $InstallRoot -PassThru
            Start-Sleep -Seconds 8
            # Settings (on the other side in Persian), Connection, KillSwitch. The heights fit both languages.
            foreach ($place in @($(if ($isPersian) { 249 } else { 351 }), 768), @(300, 190), @(300, 500)) { Invoke-AppClick $app $place[0] $place[1] }
            $null = Save-Screenshot "killswitch-$language.png" -InLog
            Check (-not (Test-AppText $app $sentence)) "${name}, ${language}: it does not warn while the switch is on"
            Check (Test-AppText $app $(if ($isPersian) { 'در حال اجراست می‌توانید به آن تکیه کنید' } else { 'only while CoCo VPN is running' })) "${name}, ${language}: it says that the app has to run"
            Set-AppSmallest $app
            if ($isPersian) { Invoke-AppClick $app 43 101 640 } else { Invoke-AppClick $app 327 82 640 }
            $null = Save-Screenshot "killswitch-question-$language.png" -InLog
            Check (Test-AppText $app $(if ($isPersian) { 'روشن بماند' } else { 'Keep it on' })) "${name}, ${language}: the app asks before it turns the switch off"
            Check ((Get-ItemProperty -LiteralPath $settings).killSwitchEnabled -ne 'false') "${name}, ${language}: the switch is still on while the app asks"
            Check (Invoke-AppButton $app $(if ($isPersian) { 'خاموش شود' } else { 'Turn off' })) "${name}, ${language}: the question can be answered"
            Start-Sleep -Seconds 2
            $null = Save-Screenshot "killswitch-off-$language.png" -InLog
            Check ((Get-ItemProperty -LiteralPath $settings).killSwitchEnabled -eq 'false') "${name}, ${language}: the switch is off after the answer"
            Check (Test-AppText $app $sentence) "${name}, ${language}: the page says what being off means"
            $app.Kill()
            Wait-Exit $app

            # The page of the allowed DNS servers, as it is after a backup that had some
            Remove-ItemProperty -LiteralPath $settings -Name 'killSwitchEnabled' -ErrorAction SilentlyContinue
            New-ItemProperty -LiteralPath $settings -Name 'allowedDnsServers' -PropertyType MultiString -Value '192.0.2.53', '198.51.100.53' -Force | Out-Null
            $null = New-Item -Path $restored -Force
            New-ItemProperty -LiteralPath $restored -Name 'allowedDnsServers' -PropertyType String -Value 'true' -Force | Out-Null
            $app = Start-Process -FilePath $appExe -WorkingDirectory $InstallRoot -PassThru
            Start-Sleep -Seconds 8
            foreach ($place in @($(if ($isPersian) { 249 } else { 351 }), 768), @(300, 190), @(300, 500)) { Invoke-AppClick $app $place[0] $place[1] }
            # Its line is the last one on the page, and nothing below it can be clicked.
            $isShown = $false
            for ($y = 700; $y -ge 420 -and -not $isShown; $y -= 40) {
                Invoke-AppClick $app 300 $y
                $isShown = Test-AppText $app $(if ($isPersian) { 'این فهرست از فایل پشتیبانی' } else { 'This list came from the backup' })
            }
            $null = Save-Screenshot "allowed-dns-$language.png" -InLog
            Check $isShown "${name}, ${language}: the list of allowed DNS servers says that it came from a backup"
            $app.Kill()
            Wait-Exit $app
            Remove-ItemProperty -LiteralPath $settings -Name 'allowedDnsServers' -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $restored -Recurse -ErrorAction SilentlyContinue
        }
    } catch {
        Check $false "${name}: no error in the round ($($_.Exception.Message))"
    } finally {
        if ($app -and -not $app.HasExited) { $app.Kill() }
        Remove-ItemProperty -LiteralPath $settings -Name 'killSwitchEnabled', 'allowedDnsServers' -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $restored -Recurse -ErrorAction SilentlyContinue
    }
}

# The app itself: it imports a profile and connects (its own command-line options), with the kill switch on as by default.
# Then the tunnel is ended, and the screenshots show what a user sees.
function Test-App([string]$name, [string]$peerExe, [string]$localIp, [int]$port) {
    Start-Round $name
    $peer = $null
    $app = $null
    $watchdog = $null
    $internetIp = Get-InternetIp
    $since = (Get-Date).AddSeconds(-1)
    try {
        $watchdog = Start-Watchdog 420
        $peer = Start-Peer $peerExe $port $true
        $config = $peer.Config
        $lines = @('[Interface]', "PrivateKey = $($config.clientPrivateKey)", "Address = $($config.clientIp)/32", 'DNS = 1.1.1.1, 1.0.0.1', 'MTU = 1280')
        $lines += $config.awg.PSObject.Properties | ForEach-Object { "$($_.Name) = $($_.Value)" }
        $lines += @('[Peer]', "PublicKey = $($config.peerPublicKey)", "PresharedKey = $($config.presharedKey)",
            "AllowedIPs = $($config.peerIp)/32", "Endpoint = ${localIp}:$($config.port)", 'PersistentKeepalive = 25')
        $mark = New-StartMark
        $startsBefore = Get-LoggedStartCount
        $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
        $start.WorkingDirectory = $InstallRoot
        @($mark, '--import', ($lines -join "`n"), '--connect', '0') | ForEach-Object { $start.ArgumentList.Add($_) }
        $app = [System.Diagnostics.Process]::Start($start)

        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: the app connected and a page was fetched through the tunnel"
        Start-Sleep -Seconds 3
        $null = Save-Screenshot 'app-connected.png' -InLog
        Check ((Get-LoggedStartCount) -gt $startsBefore) "${name}: the service's log covers this start"
        # The app itself got the profile from this script.
        Test-NoKeyForms $name 'while the app is connected' @($config.clientPrivateKey, $config.presharedKey) $since $app.Id @($tunnelLog, (Get-ServiceLog)) $mark

        $running = @(Get-CimInstance Win32_Service -Filter "$tunnelServiceFilter AND State = 'Running'")
        Check ($running.Count -eq 1) "${name}: the app's tunnel is running"
        $running | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
        $gone = Wait-TunnelGone
        Start-Sleep -Seconds 2
        $null = Save-Screenshot 'app-blocked-1.png' -InLog
        Check ($gone -and -not (Test-Internet $internetIp)) "${name}: the internet is blocked after the tunnel ended"
        Start-Sleep -Seconds 10
        $null = Save-Screenshot 'app-blocked-2.png' -InLog
        Check (-not (Test-Internet $internetIp)) "${name}: it stays blocked while the app is open"
        Check (-not $app.HasExited) "${name}: the app is still running"

        # Closes the error message, then uses the notice's own button.
        Check (Invoke-AppButton $app 'Close') "${name}: the error message can be closed"
        Start-Sleep -Seconds 2
        $null = Save-Screenshot 'app-notice.png' -InLog
        Check (Invoke-AppButton $app 'Disconnect and unblock the internet') "${name}: the notice has its button"
        Check (Wait-Internet $internetIp 15) "${name}: the button ends the block"
        Check (Wait-Lookup 10) "${name}: names can be looked up again after that"

        $app.Kill()
        Wait-Exit $app

        # The same again in Persian, the language most users see.
        $settings = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
        Check (Test-Path $settings) "${name}: the app's settings are where this script expects them"
        Set-ItemProperty -Path $settings -Name 'appLanguage' -Value 'fa_IR'
        $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
        $start.WorkingDirectory = $InstallRoot
        @('--connect', '0') | ForEach-Object { $start.ArgumentList.Add($_) }
        $app = [System.Diagnostics.Process]::Start($start)
        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: the app connected again, in Persian"
        Start-Sleep -Seconds 3
        @(Get-CimInstance Win32_Service -Filter "$tunnelServiceFilter AND State = 'Running'") | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
        $null = Wait-TunnelGone
        Check (Invoke-AppButton $app 'بستن') "${name}: the error message can be closed in Persian"
        Start-Sleep -Seconds 2
        $null = Save-Screenshot 'app-notice-fa.png' -InLog
        Check (Invoke-AppButton $app 'قطع اتصال و باز کردن اینترنت') "${name}: the notice has its button in Persian"
        Check (Wait-Internet $internetIp 15) "${name}: the button ends the block again"
        $app.Kill()
        Wait-Exit $app

        # The same server, but it no longer answers.
        $peer.Process.Kill()
        $app = [System.Diagnostics.Process]::Start($start)
        for ($i = 0; $i -lt 60 -and (Get-TunnelServiceCount) -eq 0; $i++) { Start-Sleep -Milliseconds 500 }
        Check ((Get-TunnelServiceCount) -eq 1) "${name}: the app started a tunnel to a server that does not answer"
        Start-Sleep -Seconds 20
        Check ((Get-TunnelServiceCount) -eq 1) "${name}: it still waits for the server after 20 s"
        for ($i = 0; $i -lt 80 -and (Get-TunnelServiceCount) -gt 0; $i++) { Start-Sleep -Milliseconds 500 }
        Check ((Get-TunnelServiceCount) -eq 0) "${name}: it gave up on the server"
        Start-Sleep -Seconds 2
        $null = Save-Screenshot 'app-no-answer.png' -InLog
        Check (Test-AppText $app 'سرور پاسخ نداد') "${name}: it says in Persian that the server did not answer"
        Check (Test-Internet $internetIp) "${name}: a first connection that gets no answer does not block traffic"
        $app.Kill()
        Wait-Exit $app

        # A second server, whose XRay settings cannot be used (the REALITY key is not a key): the page says so.
        $link = 'vless://00000000-0000-4000-8000-000000000001@203.0.113.10:443?type=tcp&security=reality&sni=example.com&fp=chrome&pbk=not-a-key&sid=01#damaged'
        $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
        $start.WorkingDirectory = $InstallRoot
        @('--import', $link, '--connect', '1') | ForEach-Object { $start.ArgumentList.Add($_) }
        $app = [System.Diagnostics.Process]::Start($start)
        $isReasonShown = $false
        for ($i = 0; $i -lt 10 -and -not $isReasonShown; $i++) {
            Start-Sleep -Seconds 2
            $isReasonShown = Test-AppText $app 'راه‌اندازی نشد'
        }
        $null = Save-Screenshot 'app-start-error.png' -InLog
        Check $isReasonShown "${name}: it says in Persian why a connection could not start"
        Check (Test-Internet $internetIp) "${name}: a connection that could not start does not block traffic"
        $app.Kill()
        Check (-not $watchdog.HasExited) "${name}: the service, not the watchdog, ended the block"
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($app -and -not $app.HasExited) { $app.Kill() }
        Stop-Peer $peer
        if (-not (Wait-Internet $internetIp 15)) {
            Note '  the internet did not come back: ending the service'
            Stop-ServiceProcesses
        }
        if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
    }
}

# With the kill switch on, a reconnect that fails must keep traffic blocked until the user disconnects or a connection
# succeeds. The runner itself is offline while traffic is blocked, so a watchdog ends the service, and the block with it.
function Test-KillSwitch([string]$name, [string]$peerExe, [string]$localIp, [int]$port) {
    Start-Round $name
    $peer = $null
    $service = $null
    $watchdog = $null
    # Looked up now, because name lookups are blocked later.
    $internetIp = Get-InternetIp
    $since = (Get-Date).AddSeconds(-1)
    $startsBefore = Get-LoggedStartCount
    try {
        Check (Test-Internet $internetIp) "${name}: the internet is reachable before the test"
        $watchdog = Start-Watchdog 400
        $peer = Start-Peer $peerExe $port $true
        $good = New-Activation $peer.Config $localIp $false $true $false
        $service = Connect-Service

        Send-Service $service $good
        Check ((Wait-Service $service @('connected', 'activationFailed') 30).type -eq 'connected') "${name}: connected with the kill switch on"
        Check (Test-Internet $internetIp) "${name}: an address outside the tunnel's range is reachable while connected"

        # A tunnel that also claims the outside address: with the kill switch on, nothing may reach it around the tunnel.
        Send-Service $service @{ type = 'deactivate' }
        Check (Wait-TunnelGone) "${name}: disconnecting removes the tunnel"
        Check (Wait-Internet $internetIp 10) "${name}: the internet is reachable after disconnecting"
        $claiming = New-Activation $peer.Config $localIp $false $true $true
        $claiming.allowedIPAddressRanges += @{ address = $internetIp; range = 32; isIpv6 = $false }
        Send-Service $service $claiming
        Check ((Wait-Service $service @('connected', 'activationFailed') 30).type -eq 'connected') "${name}: connected with the outside address in the tunnel"
        $probe = Start-Probe $internetIp
        try {
            Start-Sleep -Seconds 1
            # What the app sends to reconnect: stop, then start. The pause makes the time in between long enough to test.
            Send-Service $service @{ type = 'deactivate'; reconnecting = $true }
            Start-Sleep -Seconds 4
            Send-Service $service $claiming
            Check ((Wait-Service $service @('connected', 'activationFailed') 30).type -eq 'connected') "${name}: reconnected"
        } finally {
            $probed = Stop-Probe $probe
        }
        Check ($probed.Tries -ge 5 -and $probed.Successes -eq 0) "${name}: the outside address stayed unreachable during the reconnect"

        @(Get-CimInstance Win32_Service -Filter "$tunnelServiceFilter AND State = 'Running'") | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
        $answer = Wait-Service $service @('activationFailed') 40
        Check ($answer.trafficBlocked -eq $true) "${name}: the end of a connected tunnel is reported, with traffic blocked"
        Check (-not (Test-Internet $internetIp)) "${name}: the internet is blocked after a connected tunnel ended"
        Send-Service $service $good
        Check ((Wait-Service $service @('connected', 'activationFailed') 30).type -eq 'connected') "${name}: connected again after that"
        Check (Test-Internet $internetIp) "${name}: the new connection ended the block"

        # The user disconnects, or picks a server with another protocol, while the app is reconnecting.
        Send-Service $service @{ type = 'deactivate'; reconnecting = $true }
        Send-Service $service @{ type = 'deactivate' }
        Check (Wait-TunnelGone) "${name}: a disconnect during a reconnect removes the tunnel"
        Check (Wait-Internet $internetIp 10) "${name}: a disconnect during a reconnect ends the block"
        Send-Service $service $good
        Check ((Wait-Service $service @('connected', 'activationFailed') 30).type -eq 'connected') "${name}: connected again after the disconnect"

        Send-Service $service @{ type = 'deactivate'; reconnecting = $true }
        Send-Service $service (New-Activation $peer.Config $localIp $true $true $true)
        $answer = Wait-Service $service @('activationFailed') 30
        Check ($answer.trafficBlocked -eq $true) "${name}: a failed reconnect is reported, with traffic blocked"
        Check ((Get-TunnelServiceCount) -eq 0) "${name}: no tunnel service is left behind"
        Check (-not (Test-Internet $internetIp)) "${name}: the internet is blocked after a failed reconnect"

        # The app opens a new pipe when the user presses Connect again.
        $service.Pipe.Dispose()
        $service = Connect-Service
        Send-Service $service (New-Activation $peer.Config $localIp $true $true $false)
        $answer = Wait-Service $service @('activationFailed') 30
        Check ($answer.trafficBlocked -eq $true) "${name}: a failed retry is reported, with traffic blocked"
        Check (-not (Test-Internet $internetIp)) "${name}: the internet is still blocked after a failed retry"

        Send-Service $service $good
        Check ((Wait-Service $service @('connected', 'activationFailed') 30).type -eq 'connected') "${name}: a retry connects from the blocked state"
        Check ((Get-TunnelPage $peer.Config.peerIp 10) -eq $peer.Config.token) "${name}: a page was fetched through the tunnel after the retry"
        Check (Test-Internet $internetIp) "${name}: the successful retry ended the block"

        Send-Service $service @{ type = 'deactivate'; reconnecting = $true }
        Send-Service $service (New-Activation $peer.Config $localIp $true $true $true)
        $null = Wait-Service $service @('activationFailed') 30
        Check (-not (Test-Internet $internetIp)) "${name}: blocked again after a failed reconnect"
        Send-Service $service @{ type = 'deactivate' }
        Check (Wait-Internet $internetIp 10) "${name}: disconnecting ends the block"
        Check (Wait-Lookup 10) "${name}: names can be looked up again after disconnecting"

        # The app's own time limit: it tells the service that the server has not answered.
        $silent = New-Activation $peer.Config $localIp $false $true $true
        $silent.serverPort = $port + 1
        Send-Service $service $silent
        Check ((Wait-Service $service @('activated', 'activationFailed') 40).type -eq 'activated') "${name}: the service reports that the tunnel is up, before the server has answered"
        Send-Service $service @{ type = 'failActivation' }
        $answer = Wait-Service $service @('connected', 'activationFailed') 40
        Check ($answer.noAnswer -eq $true) "${name}: the reason is that the server did not answer"
        Check ($answer.trafficBlocked -eq $true) "${name}: a server that does not answer is reported, with traffic blocked"
        Check ((Get-TunnelServiceCount) -eq 0) "${name}: its tunnel is removed"
        Send-Service $service @{ type = 'deactivate' }
        Check (Wait-Internet $internetIp 10) "${name}: disconnecting ends that block"

        # The same request when the service never got the activation: the app must still get an answer.
        Send-Service $service @{ type = 'failActivation' }
        $answer = Wait-Service $service @('activationFailed') 10
        Check ($answer.type -eq 'activationFailed' -and $answer.noAnswer -eq $false -and $answer.trafficBlocked -eq $false) "${name}: a request without a connection is answered"

        # The peer's last packet to the client that went away finds a closed port (10 s after the page above).
        # It must not keep the peer from answering the next client.
        Start-Sleep -Seconds 5

        # Without a keepalive in the profile and without traffic the tunnel must still ask the server.
        $idle = New-Activation $peer.Config $localIp $false $true $false
        $idle.Remove('persistentKeepalive')
        Send-Service $service $idle
        Check ((Wait-Service $service @('connected', 'activationFailed') 20).type -eq 'connected') "${name}: an idle profile without a keepalive connects"
        $peerState = Invoke-TunnelPipe 'CoCoVPN' "get=1`n`n"
        Check ($peerState -match 'public_key=' -and $peerState -notmatch 'persistent_keepalive_interval=[1-9]') "${name}: and has no keepalive afterwards"
        Send-Service $service @{ type = 'deactivate' }
        Check (Wait-TunnelGone) "${name}: disconnecting removes that tunnel"

        # The tunnel starts, but ends before the server has answered: nothing listens on this port.
        $silent = New-Activation $peer.Config $localIp $false $true $true
        $silent.serverPort = $port + 1
        Send-Service $service $silent
        for ($i = 0; $i -lt 40 -and -not (Get-CimInstance Win32_Service -Filter "$tunnelServiceFilter AND State = 'Running'"); $i++) { Start-Sleep -Milliseconds 250 }
        Start-Sleep -Seconds 2
        $running = @(Get-CimInstance Win32_Service -Filter "$tunnelServiceFilter AND State = 'Running'")
        Check ($running.Count -eq 1) "${name}: a tunnel to a silent server is running"
        $running | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
        $answer = Wait-Service $service @('connected', 'activationFailed') 40
        Check ($answer.trafficBlocked -eq $true) "${name}: a tunnel that ends before it connects is reported, with traffic blocked"
        Check (-not (Test-Internet $internetIp)) "${name}: blocked before the app goes away"
        $service.Pipe.Dispose()
        Check (Wait-Internet $internetIp 15) "${name}: the block ends when the app has gone away"
        Check ((Get-LoggedStartCount) -gt $startsBefore) "${name}: the service's log covers this round"
        Test-NoKeyForms $name 'after a tunnel that was ended' @($peer.Config.clientPrivateKey, $peer.Config.presharedKey) $since 0 @($tunnelLog, (Get-ServiceLog))

        # The app goes away first, and the tunnel ends later.
        $service = Connect-Service
        Send-Service $service $good
        Check ((Wait-Service $service @('connected', 'activationFailed') 30).type -eq 'connected') "${name}: connected before the app goes away"
        $service.Pipe.Dispose()
        Start-Sleep -Seconds 7
        $running = @(Get-CimInstance Win32_Service -Filter "$tunnelServiceFilter AND State = 'Running'")
        Check ($running.Count -eq 1) "${name}: the tunnel outlives the app"
        $running | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
        Check ((Wait-TunnelGone) -and (Wait-Internet $internetIp 20)) "${name}: no block is left when the tunnel ends without an app"

        $service = Connect-Service
        Send-Service $service (New-Activation $peer.Config $localIp $true $true $true)
        $null = Wait-Service $service @('activationFailed') 30
        Check (-not (Test-Internet $internetIp)) "${name}: blocked before the service stops"
        Stop-Service -Name $serviceName -Force
        Check (Wait-Internet $internetIp 10) "${name}: the block ends when the service stops"
        Start-Service -Name $serviceName
        Check (-not $watchdog.HasExited) "${name}: the service, not the watchdog, ended the block"
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($service) {
            if ($service.Pipe.IsConnected) { try { Send-Service $service @{ type = 'deactivate' } } catch { Note "  $($_.Exception.Message)" } }
            $service.Pipe.Dispose()
        }
        Stop-Peer $peer
        if (-not (Wait-Internet $internetIp 15)) {
            Note '  the internet did not come back: ending the service'
            Stop-ServiceProcesses
        }
        if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
    }
}

# A certificate that signs itself, as text for an OpenVPN config, and its fingerprint.
function New-OpenVpnIdentity([string]$name) {
    $key = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new("CN=$name", $key, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    $certificate = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(1))
    $hash = $certificate.GetCertHashString([System.Security.Cryptography.HashAlgorithmName]::SHA256)
    return [pscustomobject]@{
        Text = "<cert>`n$($certificate.ExportCertificatePem())`n</cert>`n<key>`n$($key.ExportPkcs8PrivateKeyPem())`n</key>"
        Fingerprint = ($hash -split '(..)' | Where-Object { $_ }) -join ':'
    }
}

# Not the one that the service starts for a moment to read the version. Windows cannot read the command line of a program
# that is just starting or ending, so it looks again for up to 2 s; one that stays unreadable counts.
function Get-OpenVpnCount {
    $unreadable = @{}
    for ($i = 0; $i -lt 20; $i++) {
        $programs = @(Get-CimInstance Win32_Process -Filter "Name = 'openvpn.exe'")
        $unread = @($programs | Where-Object { -not $_.CommandLine })
        $unread | ForEach-Object { $unreadable[$_.ProcessId] = $true }
        if ($unread.Count -eq 0) { break }
        Start-Sleep -Milliseconds 100
    }
    foreach ($id in $unreadable.Keys) {
        $program = $programs | Where-Object ProcessId -eq $id
        $end = if (-not $program) { 'it has ended' } elseif (-not $program.CommandLine) { 'still not, it counts' }
            elseif ($program.CommandLine -like '*--version*') { 'it reads the version' } else { 'it is a connection' }
        Note "  the command line of an openvpn.exe could not be read at first; after looking again $i times: $end"
    }
    return @($programs | Where-Object { $_.CommandLine -notlike '*--version*' }).Count
}

# The service's own copies of the configuration: one while OpenVPN runs, none afterwards.
function Get-OpenVpnCopyCount { @(Get-ChildItem -LiteralPath (Join-Path $InstallRoot 'run') -File -Force -ErrorAction SilentlyContinue).Count }

function Wait-OpenVpnGone {
    for ($i = 0; $i -lt 30 -and (Get-OpenVpnCount) -gt 0; $i++) { Start-Sleep -Milliseconds 500 }
    return (Get-OpenVpnCount) -eq 0
}

function Wait-AppText([System.Diagnostics.Process]$app, [string]$text, [int]$seconds) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $seconds) {
        if (Test-AppText $app $text) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Start-OpenVpnServer([string]$directory, [string]$config) {
    $path = Join-Path $directory 'server.conf'
    Set-Content -LiteralPath $path -Value $config -Encoding ascii
    return Start-Process -FilePath (Join-Path $directory 'openvpn-server.exe') -ArgumentList '--config', "`"$path`"" -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $directory 'server.log')
}

# A connection that worked has ended with an error: the internet is blocked, and the page says so and offers the way out.
function Test-OpenVpnBlock([System.Diagnostics.Process]$app, [string]$internetIp, [string]$case, [string]$picture) {
    Check (Wait-AppText $app 'قطع شد یا برقرار نشد' 120) "${case}: the app says that the connection was lost"
    $null = Save-Screenshot $picture -InLog
    Check (Wait-OpenVpnGone) "${case}: OpenVPN has ended"
    Check (-not (Test-Internet $internetIp)) "${case}: the kill switch blocks the internet"
    # OpenVPN needs this for its next connection.
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $listener.Start()
        Check ($client.ConnectAsync('127.0.0.1', $listener.LocalEndpoint.Port).Wait(5000)) "${case}: programs on this computer still reach each other"
    } catch {
        Check $false "${case}: programs on this computer still reach each other: $($_.Exception.GetBaseException().Message)"
    } finally { $client.Dispose(); $listener.Stop() }
    Check (Invoke-AppButton $app 'بستن') "${case}: the message can be closed"
    Start-Sleep -Seconds 2
    Check (Invoke-AppButton $app 'قطع اتصال و باز کردن اینترنت') "${case}: the notice has its button"
    Check (Wait-Internet $internetIp 15) "${case}: the button ends the block"
}

# Gives the server an address of its own on this machine, made anew before every connection, so that a route that a
# connection has set to its server or removed does not touch this machine's own address or the next round.
function Reset-OpenVpnAddress([string]$address) {
    Get-NetRoute -DestinationPrefix "$address/32" -ErrorAction SilentlyContinue | ForEach-Object {
        Note "  route to the server: next hop $($_.NextHop), interface $($_.InterfaceIndex), metric $($_.RouteMetric)"
        $_ | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
    }
    Remove-NetIPAddress -IPAddress $address -Confirm:$false -ErrorAction SilentlyContinue
    $null = New-NetIPAddress -IPAddress $address -PrefixLength 32 -InterfaceAlias 'Loopback Pseudo-Interface 1' -PolicyStore ActiveStore
    for ($i = 0; $i -lt 20 -and (Get-NetIPAddress -IPAddress $address).AddressState -ne 'Preferred'; $i++) { Start-Sleep -Milliseconds 500 }
}

# When the app does not notice the end of OpenVPN: which steps it and the service logged since then. Only lines with one
# of these texts, because the build log is public; none of them holds a key or an address.
function Show-OpenVpnSteps([DateTime]$since) {
    $texts = 'PrivilegedProcess (errorOccurred|stateChanged)', 'the connection ends with an error', 'mgmt port selected',
        'VpnProtocol::setConnectionState', 'IpcServerProcess (started|errorOccurred)', 'IpcServer new connection',
        'Reconnect (triggered|skipped)', 'QRemoteObjectHost::'
    foreach ($who in $logFolders.Keys) {
        foreach ($line in @(Read-Logs $who | ForEach-Object { $_.Text -split "`r?`n" })) {
            if ($line -match '\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3})Z\]' -and $Matches[1] -ge $since.ToString('yyyy-MM-dd HH:mm:ss.fff') -and
                $line -match ($texts -join '|')) {
                Note "  log of the ${who}: $($line.Substring(0, [Math]::Min($line.Length, 200)))"
            }
        }
    }
}

# The app with the real OpenVPN program: a server that does not answer, a program that ends meanwhile, a server that
# answers, one that sends a route which cannot be set (first after a restart of the server, then at once), and a program
# that cannot start.
# The app is in Persian since Test-App, and its first two servers are the ones imported there.
function Test-OpenVpn([string]$name, [int]$port) {
    Start-Round $name
    $internetIp = Get-InternetIp
    $directory = Join-Path $env:TEMP 'openvpn-server'
    $address = '10.66.0.1'
    $program = @(Get-ChildItem -LiteralPath $InstallRoot -Recurse -Filter 'openvpn.exe')[0]
    $silent = $null; $server = $null; $app = $null; $watchdog = $null; $moved = $null
    try {
        $watchdog = Start-Watchdog 1730
        $serverIdentity = New-OpenVpnIdentity 'server'
        $clientIdentity = New-OpenVpnIdentity 'client'
        $profileText = @('client', 'dev tun', 'proto udp', "remote $address $port", 'nobind', 'persist-key', 'persist-tun', 'dhcp-option DNS 10.77.0.1',
            # The server is on this machine, so it needs no route around the tunnel.
            'redirect-private local',
            "peer-fingerprint $($serverIdentity.Fingerprint)", $clientIdentity.Text, '') -join "`n"

        Reset-OpenVpnAddress $address
        # Holds the port and says nothing.
        $silent = [System.Net.Sockets.UdpClient]::new($port)
        $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
        $start.WorkingDirectory = $InstallRoot
        @('--import', $profileText, '--connect', '2') | ForEach-Object { $start.ArgumentList.Add($_) }
        $app = [System.Diagnostics.Process]::Start($start)
        for ($i = 0; $i -lt 120 -and (Get-OpenVpnCount) -eq 0; $i++) { Start-Sleep -Milliseconds 500 }
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        Check ((Get-OpenVpnCount) -eq 1) "${name}: the app started OpenVPN"
        Start-Sleep -Seconds 45
        Check ((Get-OpenVpnCount) -eq 1) "${name}: it still waits for the server after 45 s"
        while ($watch.Elapsed.TotalSeconds -lt 90 -and (Get-OpenVpnCount) -gt 0) { Start-Sleep -Milliseconds 500 }
        Note "  OpenVPN ended after $([Math]::Round($watch.Elapsed.TotalSeconds)) s"
        Check ((Get-OpenVpnCount) -eq 0) "${name}: it gave up on the server"
        Start-Sleep -Seconds 3
        $null = Save-Screenshot 'openvpn-no-answer.png' -InLog
        Check (Test-AppText $app 'سرور پاسخ نداد') "${name}: it says in Persian that the server did not answer"
        Check (Wait-Internet $internetIp 15) "${name}: the internet works after that"
        $app.Kill(); Wait-Exit $app
        Check ($silent.Available -gt 0) "${name}: OpenVPN had asked the server"

        $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
        $start.WorkingDirectory = $InstallRoot
        @('--connect', '2') | ForEach-Object { $start.ArgumentList.Add($_) }
        Reset-OpenVpnAddress $address
        $app = [System.Diagnostics.Process]::Start($start)
        for ($i = 0; $i -lt 60 -and (Get-OpenVpnCount) -eq 0; $i++) { Start-Sleep -Milliseconds 500 }
        Start-Sleep -Seconds 5
        $before = @(Get-Process -Name 'openvpn')
        # Read now: Windows does not give the start time of a process that has ended.
        $seen = @($before | ForEach-Object { "$($_.Id) since $($_.StartTime.ToUniversalTime().ToString('HH:mm:ss.fff'))" }) -join ', '
        $endedAt = [DateTime]::UtcNow
        $before | Stop-Process -Force
        $hasReason = Wait-AppText $app 'راه‌اندازی نشد' 30
        if (-not $hasReason) {
            $now = @(Get-Process -Name 'openvpn' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id }) -join ', '
            Note "  OpenVPN before the end: $seen; running now: $now"
            Show-OpenVpnSteps $endedAt.AddSeconds(-10)
        }
        Check $hasReason "${name}: it gives a reason when OpenVPN ends before it is connected"
        Check (Wait-Internet $internetIp 15) "${name}: the internet works after that as well"
        $app.Kill(); Wait-Exit $app
        $silent.Dispose(); $silent = $null

        # The same program under another name, because this round ends every openvpn.exe. It has no network adapter.
        Copy-Item -LiteralPath $program.DirectoryName -Destination $directory -Recurse -Force
        Move-Item -LiteralPath (Join-Path $directory 'openvpn.exe') -Destination (Join-Path $directory 'openvpn-server.exe') -Force
        $serverConfig = @('dev null', 'proto udp', "lport $port", 'mode server', 'tls-server', 'dh none', 'topology net30', 'push "topology net30"',
            'ifconfig 10.77.0.1 10.77.0.2', 'ifconfig-pool 10.77.0.4 10.77.0.251', 'keepalive 2 8',
            "peer-fingerprint $($clientIdentity.Fingerprint)", $serverIdentity.Text, '') -join "`n"
        $badRoute = 'push "route 10.99.0.0 255.255.255.0 10.98.0.2"' + "`n"
        $server = Start-OpenVpnServer $directory $serverConfig

        Reset-OpenVpnAddress $address
        $app = [System.Diagnostics.Process]::Start($start)
        Check (Wait-AppText $app 'متصل' 60) "${name}: the app connected to a server that answers"
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $tunnelAddress = @(Get-NetIPAddress -IPAddress '10.77.0.*' -ErrorAction SilentlyContinue)
        Check ($tunnelAddress.Count -eq 1) "${name}: the tunnel has its address"
        Check ($tunnelAddress.Count -eq 1 -and $tunnelAddress[0].PrefixOrigin -eq 'Manual') "${name}: OpenVPN set the address itself, without DHCP"
        $tunnelDns = @($tunnelAddress | ForEach-Object { (Get-DnsClientServerAddress -InterfaceIndex $_.InterfaceIndex -AddressFamily IPv4).ServerAddresses })
        Check ($tunnelDns -contains '10.77.0.1') "${name}: the tunnel has the profile's DNS server"
        $null = Save-Screenshot 'openvpn-connected.png' -InLog
        Check ((Get-OpenVpnCopyCount) -eq 1) "${name}: the service wrote one configuration"
        $run = Join-Path $InstallRoot 'run'
        $readers = @((Get-Acl -LiteralPath $run).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
            Where-Object { $_.IdentityReference.Value -notin 'S-1-5-18', 'S-1-5-32-544' })
        Check ($readers.Count -eq 0) "${name}: only the system and administrators can open it"
        $line = "$((Get-CimInstance Win32_Process -Filter "Name = 'openvpn.exe'").CommandLine)"
        Check ($line.Contains($run) -and $line.Contains('--script-security 1')) "${name}: OpenVPN was started from it by the service"
        Test-OpenSslProcess 'openvpn'
        # The app gives a server 60 s, so this looks 62 s after "Connected". The machine is offline here: no longer than that.
        while ($watch.Elapsed.TotalSeconds -lt 62) { Start-Sleep -Milliseconds 200 }
        Check ((Get-OpenVpnCount) -eq 1 -and (Test-AppText $app 'متصل')) "${name}: still connected after the time limit"
        Check (Invoke-AppButton $app 'متصل') "${name}: the button disconnects"
        Check (Wait-Internet $internetIp 20) "${name}: the internet works after disconnecting"
        Check ((Wait-OpenVpnGone) -and (Get-OpenVpnCopyCount) -eq 0) "${name}: the configuration is gone after disconnecting"
        $app.Kill(); Wait-Exit $app
        Wait-OnlineBreak

        # The server is gone for a while. The kill switch is on: the page says why there is no internet, also in the smallest
        # window, and disconnecting opens it.
        Reset-OpenVpnAddress $address
        $app = [System.Diagnostics.Process]::Start($start)
        Check (Wait-AppText $app 'متصل' 60) "${name}: connected before the server is gone"
        $server.Kill(); Wait-Exit $server
        Check (Wait-AppText $app 'تا برگشتن' 60) "${name}: a long reconnect says that the internet is blocked until the VPN is back"
        Set-AppSmallest $app
        $null = Save-Screenshot 'openvpn-reconnecting-small.png' -InLog
        Check (Invoke-AppButton $app 'در حال اتصال دوباره…') "${name}: the button disconnects during a reconnect"
        Check (Wait-Internet $internetIp 20) "${name}: the internet works after that"
        Check (Wait-OpenVpnGone) "${name}: OpenVPN has ended after that"
        $app.Kill(); Wait-Exit $app
        $server = Start-OpenVpnServer $directory $serverConfig
        Wait-OnlineBreak

        # The service ends while connected. This is one more server in the app, with all traffic in the tunnel.
        Test-OpenVpnServiceEnd $name ($profileText -replace 'redirect-private local', 'redirect-gateway def1 local') '3' $address $internetIp

        # OpenVPN ends by itself while connected. The kill switch is on.
        Reset-OpenVpnAddress $address
        $app = [System.Diagnostics.Process]::Start($start)
        Check (Wait-AppText $app 'متصل' 60) "${name}: connected before OpenVPN ends"
        Get-Process -Name 'openvpn' | Stop-Process -Force
        Test-OpenVpnBlock $app $internetIp "${name}, OpenVPN ended by itself" 'openvpn-ended.png'
        $app.Kill(); Wait-Exit $app
        Wait-OnlineBreak

        # OpenVPN connects again by itself, and this time a route cannot be set. The kill switch is on.
        Reset-OpenVpnAddress $address
        $app = [System.Diagnostics.Process]::Start($start)
        Check (Wait-AppText $app 'متصل' 60) "${name}: connected again"
        $server.Kill(); Wait-Exit $server
        $server = Start-OpenVpnServer $directory ($badRoute + $serverConfig)
        Test-OpenVpnBlock $app $internetIp "${name}, a route that cannot be set after a reconnect" 'openvpn-route-later.png'
        $app.Kill(); Wait-Exit $app
        Wait-OnlineBreak

        # The same on a first connection, which never protected anything.
        Reset-OpenVpnAddress $address
        $app = [System.Diagnostics.Process]::Start($start)
        Check (Wait-AppText $app 'اعمال نشد' 120) "${name}: a route that cannot be set ends a first connection"
        $null = Save-Screenshot 'openvpn-route-first.png' -InLog
        Check (Wait-OpenVpnGone) "${name}: OpenVPN has ended there too"
        Check (Wait-Internet $internetIp 15) "${name}: a first connection that fails does not block traffic"
        $app.Kill(); Wait-Exit $app

        # A program that is not there.
        $moved = Join-Path $program.DirectoryName 'openvpn.moved'
        for ($i = 0; $i -lt 20 -and (Get-OpenVpnCount) -gt 0; $i++) { Start-Sleep -Milliseconds 500 }
        Move-Item -LiteralPath $program.FullName -Destination $moved
        $app = [System.Diagnostics.Process]::Start($start)
        Check (Wait-AppText $app 'فایل اجرایی' 40) "${name}: a program that cannot start ends the attempt with a reason"
        $null = Save-Screenshot 'openvpn-missing.png' -InLog
        Check (Wait-Internet $internetIp 15) "${name}: the internet works after that too"
        Check ((Get-OpenVpnCopyCount) -eq 0) "${name}: no configuration is left behind"
        Check (-not $watchdog.HasExited) "${name}: the app, not the watchdog, ended each attempt"
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($app -and -not $app.HasExited) { $app.Kill() }
        if ($silent) { $silent.Dispose() }
        if ($server -and -not $server.HasExited) { $server.Kill(); Wait-Exit $server }
        Get-Content -LiteralPath (Join-Path $directory 'server.log') -Tail 15 -ErrorAction SilentlyContinue | ForEach-Object { Note "  server: $_" }
        Get-Process -Name 'openvpn' -ErrorAction SilentlyContinue | Stop-Process -Force
        if ($moved -and (Test-Path -LiteralPath $moved)) { Move-Item -LiteralPath $moved -Destination $program.FullName }
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
        Remove-NetIPAddress -IPAddress $address -Confirm:$false -ErrorAction SilentlyContinue
        if (-not (Wait-Internet $internetIp 15)) {
            Note '  the internet did not come back: ending the service'
            Stop-ServiceProcesses
        }
        if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
    }
}

# Starts the app with one server, in the given language and with the kill switch on or off, and connects.
function Start-AppForService($config, [string]$localIp, [string]$language, [bool]$killSwitch) {
    $settings = 'HKCU:\Software\CoCoVPN\CoCoVPN'
    Remove-Item -LiteralPath "$settings\Servers" -Recurse -Force -ErrorAction SilentlyContinue
    New-ItemProperty -LiteralPath "$settings\Conf" -Name 'appLanguage' -PropertyType String -Value $language -Force | Out-Null
    New-ItemProperty -LiteralPath "$settings\Conf" -Name 'killSwitchEnabled' -PropertyType String -Value "$killSwitch".ToLowerInvariant() -Force | Out-Null
    $lines = @('[Interface]', "PrivateKey = $($config.clientPrivateKey)", "Address = $($config.clientIp)/32", 'DNS = 1.1.1.1, 1.0.0.1', 'MTU = 1280')
    $lines += $config.awg.PSObject.Properties | ForEach-Object { "$($_.Name) = $($_.Value)" }
    $lines += @('[Peer]', "PublicKey = $($config.peerPublicKey)", "PresharedKey = $($config.presharedKey)",
        "AllowedIPs = $($config.peerIp)/32", "Endpoint = ${localIp}:$($config.port)", 'PersistentKeepalive = 25')
    $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
    $start.WorkingDirectory = $InstallRoot
    @('--import', ($lines -join "`n"), '--connect', '0') | ForEach-Object { $start.ArgumentList.Add($_) }
    return [System.Diagnostics.Process]::Start($start)
}

# The service ends and starts again while the app is connected.
function Test-ServiceRestart([string]$name, [string]$peerExe, [string]$localIp, [int]$port) {
    Start-Round $name
    $internetIp = Get-InternetIp
    $peer = $null; $app = $null; $watchdog = $null
    try {
        $watchdog = Start-Watchdog 300
        $peer = Start-Peer $peerExe $port $true
        $config = $peer.Config

        $app = Start-AppForService $config $localIp 'en_US' $false
        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: the app connected"
        Start-Sleep -Seconds 3
        Restart-ServiceProcess
        Check (Wait-AppText $app 'background service stopped unexpectedly' 20) "${name}: the app says so"
        $null = Save-Screenshot 'service-restart.png' -InLog
        Check (Invoke-AppButton $app 'Close') "${name}: the message can be closed"
        Start-Sleep -Seconds 3 # the app needs a moment to find the service again
        Check (Test-Internet $internetIp) "${name}: nothing is blocked with the kill switch off"
        Check (Invoke-AppButton $app 'Connect') "${name}: the app offers to connect"
        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: the app connects again"
        $app.Kill(); Wait-Exit $app

        # The same with the kill switch on, in Persian.
        $name = "$name, kill switch"
        $app = Start-AppForService $config $localIp 'fa_IR' $true
        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: the app connected"
        Start-Sleep -Seconds 3
        Restart-ServiceProcess
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $probe = Start-Probe $internetIp
        # A moment without a success can be chance, so the tries of the last second count.
        do {
            $successes = $probe.State.Successes; $tries = $probe.State.Tries
            Start-Sleep -Seconds 1
            $isBlocked = $probe.State.Successes -eq $successes -and $probe.State.Tries -gt $tries
        } while (-not $isBlocked -and $watch.Elapsed.TotalSeconds -lt 20)
        $seconds = [Math]::Round($watch.Elapsed.TotalSeconds, 1)
        $null = Stop-Probe $probe
        Test-ServiceBlockTime $name (Get-ServiceBlock 5)
        Check ($isBlocked -and $seconds -le 10) "${name}: the internet is blocked within 10 s of the service's return ($seconds s)"
        Check (-not (Test-Internet $internetIp)) "${name}: no page loads"
        Check (Wait-AppText $app 'به‌طور غیرمنتظره متوقف شد' 20) "${name}: the app says that the service stopped"
        $null = Save-Screenshot 'service-restart-message-fa.png' -InLog
        Check (Invoke-AppButton $app 'بستن') "${name}: the message can be closed"
        Start-Sleep -Seconds 2
        $null = Save-Screenshot 'service-restart-notice-fa.png' -InLog
        Check (Test-AppText $app 'قطع اتصال و باز کردن اینترنت') "${name}: the notice is shown"
        Check (Invoke-AppButton $app 'اتصال') "${name}: the app offers to connect"
        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: the app connects from inside the block"

        Restart-ServiceProcess
        Test-ServiceBlockTime "$name, the second time" (Get-ServiceBlock 10)
        Check (Invoke-AppButton $app 'بستن') "${name}: the message can be closed the second time"
        Start-Sleep -Seconds 5
        Check (-not (Test-Internet $internetIp)) "${name}: blocked the second time"
        Check (Invoke-AppButton $app 'قطع اتصال و باز کردن اینترنت') "${name}: the notice has its button"
        Check (Wait-Internet $internetIp 15) "${name}: the button ends the block"
        $app.Kill(); Wait-Exit $app
        Check (-not $watchdog.HasExited) "${name}: the watchdog was not needed"
    } catch {
        Check $false "${name}: $($_.Exception.Message)"
    } finally {
        if ($app -and -not $app.HasExited) { $app.Kill() }
        Stop-Peer $peer
        Remove-ItemProperty -LiteralPath 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf' -Name 'killSwitchEnabled' -ErrorAction SilentlyContinue
        # The last tunnel outlives the app.
        try { $service = Connect-Service; Send-Service $service @{ type = 'deactivate' }; $null = Wait-TunnelGone; $service.Pipe.Dispose() } catch { Note "  $($_.Exception.Message)" }
        if (-not (Wait-Internet $internetIp 15)) {
            Note '  the internet did not come back: ending the service'
            Stop-ServiceProcesses
        }
        if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
    }
}

# Every tunnel has a process of its own from the service's program. It must end with the tunnel, or one more stays each time.
function Test-TunnelProcessesEnded([string]$after) {
    for ($i = 0; $i -lt 20; $i++) {
        $count = @(Get-Process -Name $serviceName -ErrorAction SilentlyContinue).Count
        if ($count -eq 1) { break }
        Start-Sleep -Milliseconds 500
    }
    Check ($count -eq 1) "after ${after}: only the service's own process is left (processes: $count)"
}

function Test-AllTunnels {
    Start-Round 'the peer for the tunnels' 600
    $peerExe = Join-Path $env:TEMP 'tunnel-peer.exe'
    Push-Location (Join-Path $PSScriptRoot 'tunnel-peer')
    try { & go build -mod=readonly -o $peerExe . 2>&1 | ForEach-Object { Write-Host $_ } } finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) { Check $false 'the test peer was built'; return }

    # Not Get-NetIPConfiguration: it reads every adapter, and one it cannot look up makes it throw.
    $route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    $localIp = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
    Note "  peer address: $localIp"
    # Ports below 49152 on purpose: above it is Windows' dynamic range, where it can reserve blocks that no program may open.
    $rule = New-NetFirewallRule -DisplayName 'CoCo VPN smoke test peer' -Direction Inbound -Protocol UDP -LocalPort '31877-31882', '31886', '31887-31892' -Action Allow
    try {
        Test-KeySearch
        Start-LogCheck
        Test-Tunnel 'WireGuard' $peerExe $localIp 31877 $false $false
        Test-Tunnel 'refused server' $peerExe $localIp 31878 $false $true
        # After the refused round on purpose: a tunnel left behind by it would be reused here, with the wrong key.
        Test-Tunnel 'AmneziaWG' $peerExe $localIp 31879 $true $false
        Test-TunnelProcessesEnded 'two connections and a refused server'
        $library = & go version -m (Join-Path $InstallRoot 'tunnel.dll') 2>&1 | Where-Object { $_ -match 'go1|amneziawg|wintun' }
        $library | ForEach-Object { Note "  tunnel library: $_" }
        # A module that was built from the recipe's patched copy is listed without its hash.
        $module = @($library | Where-Object { $_ -match 'dep\s+github\.com/amnezia-vpn/amneziawg-go' })
        Check ($module.Count -eq 1 -and $module[0] -notmatch 'h1:') 'the tunnel library is the one built from our recipe'
        Test-Restart 'the server restarts while connected, WireGuard' $peerExe $localIp 31887 $false $false $false
        Test-Restart 'the server restarts while connected, AmneziaWG' $peerExe $localIp 31888 $true $false $false
        Test-Restart 'the server restarts while connected, kill switch' $peerExe $localIp 31889 $true $true $false
        Test-Restart 'the server hangs for a moment while connected' $peerExe $localIp 31890 $false $false $true
        Test-LateServer 'the server comes up after the start' $peerExe $localIp 31891
        # Last, because they take the runner offline for a moment.
        Test-App 'app' $peerExe $localIp 31882
        Start-Round 'a break with the internet open' 120
        Wait-OnlineBreak
        Test-KillSwitch 'kill switch' $peerExe $localIp 31880
        Start-Round 'a break with the internet open' 120
        Wait-OnlineBreak
        # After the app round, which imports the first server and sets the language.
        Test-OpenVpn 'OpenVPN' 31886
        Start-Round 'a break with the internet open' 120
        Wait-OnlineBreak
        # After both: it removes their servers and sets the language to English.
        Test-WakeUp 'wake-up' $peerExe $localIp 31881
        Test-LostServer 'the server goes silent while connected' $peerExe $localIp 31881
        Start-Round 'a break with the internet open' 120
        Wait-OnlineBreak
        # It removes the imported servers.
        Test-ServiceRestart 'the service starts again while connected' $peerExe $localIp 31892
        Start-Round 'a break with the internet open' 120
        Wait-OnlineBreak
        Test-QuitWhileBlocked 'Quit while the internet is blocked' $peerExe $localIp 31892
        Start-Round 'a break with the internet open' 120
        Wait-OnlineBreak
        # Ten times, because the service must not end by itself in any of them. It removes the servers too.
        Test-SilentServer 'a server that does not answer' $peerExe $localIp 31892 10
        # It removes the servers of the rounds before and sets the language itself.
        Test-NameIsText
        Test-KillSwitchPage
        Test-TunnelProcessesEnded 'all rounds, also those of the app'
        Test-Logs
    } finally {
        Stop-LogCheck
        $rule | Remove-NetFirewallRule
        Test-ServiceEnds 'during the tunnel rounds'
    }
}
