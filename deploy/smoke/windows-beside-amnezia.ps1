# The part of windows-smoke.ps1 that checks CoCo VPN beside an installed AmneziaVPN. It loads this file after
# windows-tunnel.ps1. A stand-in takes AmneziaVPN's places on this machine: folder, uninstaller, services, process, pipes,
# settings, credentials and files. The installer is clicked through like a user does, CoCo connects, its service restarts
# and it is uninstalled. Then it is installed over an older CoCo build with the uninstall script of that time.
# The stand-in must be exactly as before after every step, and a server saved in CoCo must still be there at the end.
# Not covered: the real AmneziaVPN with a real connection, and the notice on the app split tunnelling page.

$amneziaDir = Join-Path $env:ProgramFiles 'AmneziaVPN'
$cocoDir = Join-Path $env:ProgramFiles 'CoCo VPN'
$marksDir = Join-Path $env:ProgramData 'coco-smoke'
$amneziaServices = [ordered]@{
    'AmneziaVPN-service'         = @('AmneziaVPN-service.exe', 'service amneziavpn local:AmneziaVpnIpcInterface')
    'AmneziaWGTunnel$AmneziaVPN' = @('AmneziaVPN-tunnel.exe', 'service')
    'AmneziaVPNSplitTunnel'      = @('AmneziaVPN-driver.exe', 'service')
}
$amneziaFiles = @(
    (Join-Path $env:ProgramData 'AmneziaVPN\log\AmneziaVPN-service.log'),
    (Join-Path $env:APPDATA 'AmneziaVPN.ORG\AmneziaVPN\log\AmneziaVPN.log'))
$amneziaRegistry = @(
    @('HKCU:\Software\AmneziaVPN.ORG\AmneziaVPN', 'smoke'),
    @('HKLM:\Software\AmneziaVPN.ORG\AmneziaVPN', 'smoke'),
    @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Run', 'AmneziaVPN')) # points at the stand-in, not at CoCo
$settingsTags = @('settingsKeyTag', 'settingsIvTag')

Add-Type -Namespace Smoke -Name Credentials -MemberDefinition @'
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential, CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
public struct Credential {
    public uint Flags; public uint Type; public string TargetName; public string Comment; public long LastWritten;
    public uint BlobSize; public System.IntPtr Blob; public uint Persist; public uint AttributeCount; public System.IntPtr Attributes;
    public string TargetAlias; public string UserName;
}
[System.Runtime.InteropServices.DllImport("advapi32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
static extern bool CredReadW(string target, uint type, uint flags, out System.IntPtr credential);
[System.Runtime.InteropServices.DllImport("advapi32.dll")]
static extern void CredFree(System.IntPtr credential);
// When the credential was written, with a hash of its content; empty when there is none.
public static string Describe(string target) {
    System.IntPtr pointer;
    if (!CredReadW(target, 1, 0, out pointer)) return "";
    try {
        var credential = System.Runtime.InteropServices.Marshal.PtrToStructure<Credential>(pointer);
        var blob = new byte[credential.BlobSize];
        System.Runtime.InteropServices.Marshal.Copy(credential.Blob, blob, 0, blob.Length);
        using (var sha = System.Security.Cryptography.SHA256.Create())
            return credential.LastWritten + " " + System.Convert.ToBase64String(sha.ComputeHash(blob));
    } finally { CredFree(pointer); }
}
'@

function Install-AmneziaStandIn {
    $source = Join-Path $PSScriptRoot 'stand-in'
    $exe = Join-Path $env:TEMP 'stand-in.exe'
    $compiler = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    & $compiler /nologo /target:winexe "/out:$exe" /reference:System.ServiceProcess.dll (Join-Path $source 'stand-in.cs') | ForEach-Object { Note "  csc: $_" }
    if ($LASTEXITCODE -ne 0) { throw 'the stand-in was not built' }

    New-Item -ItemType Directory -Force -Path $amneziaDir | Out-Null
    foreach ($name in @('maintenancetool.exe', 'AmneziaVPN.exe') + @($amneziaServices.Values | ForEach-Object { $_[0] })) {
        Copy-Item -LiteralPath $exe -Destination (Join-Path $amneziaDir $name)
    }
    foreach ($name in $amneziaServices.Keys) {
        $file, $arguments = $amneziaServices[$name]
        New-Service -Name $name -BinaryPathName "`"$(Join-Path $amneziaDir $file)`" $arguments" -StartupType Automatic | Out-Null
        Start-Service -Name $name
    }
    Start-Process -FilePath (Join-Path $amneziaDir 'AmneziaVPN.exe') -ArgumentList 'AmneziaVPNInstance' | Out-Null
    foreach ($file in $amneziaFiles) {
        New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
        Set-Content -LiteralPath $file -Value 'stand-in'
    }
    foreach ($entry in $amneziaRegistry) {
        if (-not (Test-Path -LiteralPath $entry[0])) { New-Item -Path $entry[0] -Force | Out-Null }
        Set-ItemProperty -LiteralPath $entry[0] -Name $entry[1] -Value "`"$(Join-Path $amneziaDir 'AmneziaVPN.exe')`" --autostart"
    }
    foreach ($tag in $settingsTags) { cmdkey "/generic:$tag" /user:stand-in /pass:stand-in | Out-Null }
    Start-Sleep -Seconds 2
}

# An older CoCo build, with the uninstall script it came with.
function Install-OlderCoCo {
    New-Item -ItemType Directory -Force -Path $cocoDir | Out-Null
    Copy-Item -LiteralPath (Join-Path $env:TEMP 'stand-in.exe') -Destination (Join-Path $cocoDir 'maintenancetool.exe')
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'stand-in\old-post-uninstall.cmd') -Destination (Join-Path $cocoDir 'post_uninstall.cmd')
}

function Uninstall-CoCo {
    $exit = Run 'uninstall-beside' (Join-Path $cocoDir 'maintenancetool.exe') @('purge', '--default-answer', '--confirm-command') 600
    Check ($exit -eq 0) 'beside AmneziaVPN: uninstaller finished with exit code 0'
    Start-Sleep -Seconds 5
    Check ($null -eq (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)) 'beside AmneziaVPN: the CoCo service is removed'
}

# Everything of the stand-in that CoCo could change, one line each.
function Get-AmneziaState {
    foreach ($name in $amneziaServices.Keys) {
        $service = Get-CimInstance Win32_Service -Filter "Name = '$name'"
        "service $name $($service.State) $($service.StartMode) process $($service.ProcessId) $($service.PathName)"
    }
    "process $((Get-Process -Name 'AmneziaVPN' -ErrorAction SilentlyContinue).Id -join ',')"
    foreach ($file in @(Get-ChildItem -LiteralPath $amneziaDir -File -ErrorAction SilentlyContinue | ForEach-Object FullName) + $amneziaFiles) {
        "file $file $((Get-FileHash -LiteralPath $file -ErrorAction SilentlyContinue).Hash)"
    }
    foreach ($entry in $amneziaRegistry) { "registry $($entry -join ' ') $((Get-ItemProperty -LiteralPath $entry[0] -ErrorAction SilentlyContinue).($entry[1]))" }
    foreach ($tag in $settingsTags) { "credential $tag $([Smoke.Credentials]::Describe($tag))" }
    "uninstaller ran $(Test-Path -LiteralPath (Join-Path $marksDir 'uninstalled AmneziaVPN.txt'))"
}

function Test-AmneziaUnchanged([string[]]$before, [string]$when) {
    $changes = @(Compare-Object $before @(Get-AmneziaState))
    $changes | ForEach-Object { Note "  $($_.SideIndicator) $($_.InputObject)" }
    Check ($changes.Count -eq 0) "beside AmneziaVPN: nothing of AmneziaVPN changed after $when"
}

function Remove-AmneziaStandIn {
    Get-Process -Name 'AmneziaVPN' -ErrorAction SilentlyContinue | Stop-Process -Force
    foreach ($name in $amneziaServices.Keys) {
        Stop-Service -Name $name -Force -ErrorAction SilentlyContinue
        Remove-Service -Name $name -ErrorAction SilentlyContinue
    }
    foreach ($tag in $settingsTags) { cmdkey "/delete:$tag" | Out-Null }
    Remove-ItemProperty -LiteralPath $amneziaRegistry[2][0] -Name $amneziaRegistry[2][1] -ErrorAction SilentlyContinue
    $folders = @($amneziaDir, $marksDir, (Join-Path $env:ProgramData 'AmneziaVPN'), (Join-Path $env:APPDATA 'AmneziaVPN.ORG'),
        'HKCU:\Software\AmneziaVPN.ORG', 'HKLM:\Software\AmneziaVPN.ORG')
    foreach ($folder in $folders) { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
}

# Clicks through the installer's own pages until it closes, as a user would.
function Install-ByHand([int]$seconds) {
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    $automation = [System.Windows.Automation.AutomationElement]
    $everything = [System.Windows.Automation.Condition]::TrueCondition
    $installer = Start-Process -FilePath $InstallerPath -PassThru
    $ofInstaller = New-Object System.Windows.Automation.PropertyCondition ($automation::ProcessIdProperty), $installer.Id
    $deadline = (Get-Date).AddSeconds($seconds)
    $names = @()
    while ((Get-Date) -lt $deadline -and -not $installer.HasExited) {
        Start-Sleep -Seconds 1
        try {
            # A message box can be a window of its own or a child of the installer's window.
            $elements = @($automation::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $ofInstaller) |
                ForEach-Object { $_.FindAll([System.Windows.Automation.TreeScope]::Descendants, $everything) })
            $names = @($elements | Where-Object { $_.Current.Name } | ForEach-Object { $_.Current.Name })
            $button = $null
            foreach ($wanted in @('^OK$', '^Yes$', '^Finish$', '^Install$', '^Next')) {
                $button = $elements | Where-Object {
                    $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button -and ($_.Current.Name -replace '&') -match $wanted -and
                    $_.Current.IsEnabled -and -not $_.Current.IsOffscreen } | Select-Object -First 1
                if ($button) { break }
            }
            if ($button) {
                Note "  installer: pressing '$($button.Current.Name)'"
                $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
            }
        } catch { Write-Host "  installer window: $($_.Exception.Message)" } # pages change while they are read
    }
    if (-not $installer.HasExited) {
        Note "  the installer is still open and shows: $($names -join ' | ')"
        $null = Save-Screenshot 'installer-stuck.png'
        $installer.Kill()
        return $false
    }
    Note "  installer exit code $($installer.ExitCode)"
    return $true
}

# A server the user has when CoCo is removed or replaced. It holds no usable connection.
$keptServer = 'Kept server'

# Whether the home page of the running app shows that server.
function Test-KeptServer([System.Diagnostics.Process]$app) {
    for ($i = 0; $i -lt 15 -and $app -and -not $app.HasExited; $i++) {
        Start-Sleep -Seconds 2
        if (Test-AppText $app $keptServer) { return $true }
    }
    return $false
}

function Add-KeptServer {
    $server = @{ description = $keptServer; hostName = '192.0.2.1'; defaultContainer = 'amnezia-xray'
        containers = @(@{ container = 'amnezia-xray'; xray = @{ last_config = '{}' } }) } | ConvertTo-Json -Depth 5 -Compress
    $key = 'vpn://' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($server)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
    $start.WorkingDirectory = $cocoDir
    @('--import', $key) | ForEach-Object { $start.ArgumentList.Add($_) }
    $app = [System.Diagnostics.Process]::Start($start)
    Check (Test-KeptServer $app) "beside AmneziaVPN: the app has the server '$keptServer'"
    Start-Sleep -Seconds 2 # until Windows has the settings
    if (-not $app.HasExited) { $app.Kill(); $app.WaitForExit() }
}

# Two things only CoCo and AmneziaVPN side by side can show: AmneziaVPN keeps the part of Windows that lets apps stay out
# of the VPN, and only one of the two may be connected. The stand-in's tunnel service runs, so AmneziaVPN counts as connected.
function Test-AppsBesideAmnezia([string]$peerExe, [string]$localIp, [int]$port, [string[]]$before) {
    $name = 'beside AmneziaVPN, the app'
    $settings = 'HKCU:\Software\CoCoVPN\CoCoVPN'
    $peer = $null
    $app = $null
    $service = $null
    $watchdog = $null
    $otherVpn = 'AmneziaWGTunnel$AmneziaVPN'
    $since = (Get-Date).AddSeconds(-1)
    try {
        $internetIp = Get-InternetIp
        $peer = Start-Peer $peerExe $port $true
        $config = $peer.Config
        $service = Connect-Service
        $request = New-Activation $config $localIp $false $false $false
        $request.vpnDisabledApps = @("$env:SystemRoot\System32\curl.exe")
        Send-Service $service $request
        $answer = Wait-Service $service @('connected', 'activationFailed')
        Check ($answer.type -eq 'connected') "${name}: the service connects although apps were chosen"
        Check ((Get-TunnelPage $config.peerIp 20) -eq $config.token) "${name}: a page was fetched through that tunnel"
        Send-Service $service @{ type = 'deactivate' }
        Check (Wait-TunnelGone) "${name}: disconnecting removes that tunnel"
        Test-NoKeyForms $name 'after the disconnect' @($config.clientPrivateKey, $config.presharedKey) $since
        $service.Pipe.Dispose()

        # AmneziaVPN is connected: CoCo must not start a tunnel and must say why.
        Remove-Item -LiteralPath "$settings\Servers" -Recurse -Force -ErrorAction SilentlyContinue
        # An earlier round leaves the app in Persian; the texts below are English.
        if (-not (Test-Path -LiteralPath "$settings\Conf")) { New-Item -Path "$settings\Conf" -Force | Out-Null }
        New-ItemProperty -LiteralPath "$settings\Conf" -Name 'appLanguage' -PropertyType String -Value 'en_US' -Force | Out-Null
        $lines = @('[Interface]', "PrivateKey = $($config.clientPrivateKey)", "Address = $($config.clientIp)/32", 'DNS = 1.1.1.1, 1.0.0.1', 'MTU = 1280')
        $lines += $config.awg.PSObject.Properties | ForEach-Object { "$($_.Name) = $($_.Value)" }
        $lines += @('[Peer]', "PublicKey = $($config.peerPublicKey)", "PresharedKey = $($config.presharedKey)",
            "AllowedIPs = $($config.peerIp)/32", "Endpoint = ${localIp}:$($config.port)", 'PersistentKeepalive = 25')
        $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
        $start.WorkingDirectory = $cocoDir
        @('--import', ($lines -join "`n"), '--connect', '0') | ForEach-Object { $start.ArgumentList.Add($_) }
        $app = [System.Diagnostics.Process]::Start($start)
        Check ((Get-TunnelPage $config.peerIp 30) -ne $config.token) "${name}: it does not connect while AmneziaVPN is connected"
        $null = Save-Screenshot 'beside-refused.png' -InLog
        Check (Test-AppText $app 'AmneziaVPN is connected') "${name}: it says that AmneziaVPN is connected"
        Check ((Get-TunnelServiceCount) -eq 0) "${name}: it started no tunnel"
        $app.Kill()
        Wait-Exit $app
        Test-AmneziaUnchanged $before 'the refused connection'

        # AmneziaVPN connects while CoCo is connected, with the kill switch on: CoCo stays connected and says so.
        Stop-Service -Name $otherVpn
        $start.ArgumentList.Clear()
        @('--connect', '0') | ForEach-Object { $start.ArgumentList.Add($_) }
        $watchdog = Start-Watchdog 240
        $app = [System.Diagnostics.Process]::Start($start)
        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: it connects when AmneziaVPN is not connected"
        Start-Service -Name $otherVpn
        Start-Sleep -Seconds 12
        $null = Save-Screenshot 'beside-kept.png' -InLog
        Check ((Get-TunnelPage $config.peerIp 10) -eq $config.token) "${name}: kill switch on: it stays connected when AmneziaVPN connects"
        Check (Test-AppText $app 'AmneziaVPN has connected too') "${name}: kill switch on: it says that both are connected"
        Check (Invoke-AppButton $app 'Close') "${name}: kill switch on: that message can be closed"

        # Then CoCo's tunnel ends.
        @(Get-CimInstance Win32_Service -Filter "$tunnelServiceFilter AND State = 'Running'") | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
        $null = Wait-TunnelGone
        Start-Sleep -Seconds 7
        Check (-not (Test-Internet $internetIp)) "${name}: the internet is blocked after CoCo's tunnel ended beside AmneziaVPN"
        Check (Invoke-AppButton $app 'Close') "${name}: the error message can be closed"
        Start-Sleep -Seconds 2
        $null = Save-Screenshot 'beside-blocked.png' -InLog
        Check (Test-AppText $app 'Likely cause: AmneziaVPN') "${name}: the notice names AmneziaVPN as the likely cause"
        Check (Invoke-AppButton $app 'Disconnect and unblock the internet') "${name}: the notice has its button"
        Check (Wait-Internet $internetIp 15) "${name}: the button ends the block"
        Check (-not $watchdog.HasExited) "${name}: the service, not the watchdog, ended the block"
        $app.Kill()
        Wait-Exit $app

        # The same with the kill switch off: CoCo gives way.
        Stop-Service -Name $otherVpn
        New-ItemProperty -LiteralPath "$settings\Conf" -Name 'killSwitchEnabled' -PropertyType String -Value 'false' -Force | Out-Null
        $app = [System.Diagnostics.Process]::Start($start)
        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: kill switch off: it connects"
        Start-Service -Name $otherVpn
        Start-Sleep -Seconds 15
        $null = Save-Screenshot 'beside-gave-way.png' -InLog
        Check ((Get-TunnelServiceCount) -eq 0) "${name}: kill switch off: it disconnects when AmneziaVPN connects"
        Check (Test-AppText $app 'so CoCo VPN disconnected') "${name}: kill switch off: it says why"
        $app.Kill()
        Wait-Exit $app

        # AmneziaVPN disconnects. The user of CoCo has chosen an app that should stay out of the VPN.
        Stop-Service -Name $otherVpn
        $json = '[{"appName":"curl.exe","appPath":"C:/Windows/System32/curl.exe","packageName":""}]'
        # The list as QSettings writes it: a QVariant with a QJsonArray (Qt 4 stream format), as UTF-16 text in a binary value.
        $stored = "@Variant($([char]0)$([char]0)$([char]0)$([char]0x90)$([char]0)$([char]0)$([char]0)$([char]$json.Length)$json)"
        New-ItemProperty -LiteralPath "$settings\Conf" -Name 'ExceptApps' -PropertyType Binary -Value ([Text.Encoding]::Unicode.GetBytes($stored)) -Force | Out-Null
        New-ItemProperty -LiteralPath "$settings\Conf" -Name 'appsRouteMode' -PropertyType DWord -Value 2 -Force | Out-Null
        New-ItemProperty -LiteralPath "$settings\Conf" -Name 'appsSplitTunnelingEnabled' -PropertyType String -Value 'true' -Force | Out-Null
        $app = [System.Diagnostics.Process]::Start($start)
        Check ((Get-TunnelPage $config.peerIp 60) -eq $config.token) "${name}: it connects although apps were chosen"
        Start-Sleep -Seconds 3
        $null = Save-Screenshot 'beside-apps.png' -InLog
        Check (Test-AppText $app 'Choosing apps is not available in this version') "${name}: it says that choosing apps is not available"
        # Only the test's own peer knows this text, so the request of the chosen app has arrived there.
        $page = [string](& "$env:SystemRoot\System32\curl.exe" --silent --noproxy '*' --max-time 10 "http://$($config.peerIp)/")
        Check ($page -eq $config.token) "${name}: the chosen app goes through the VPN"
        Test-NoAppDriver $name
        $app.Kill()
        Wait-Exit $app
    } catch {
        Check $false "${name}: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
    } finally {
        if ($app -and -not $app.HasExited) { $app.Kill() }
        if ($service) { $service.Pipe.Dispose() }
        # The tunnel outlives the app.
        try {
            $service = Connect-Service
            Send-Service $service @{ type = 'deactivate' }
            $null = Wait-TunnelGone
            $service.Pipe.Dispose()
        } catch { Note "  cleaning up: $($_.Exception.Message)" }
        Stop-Peer $peer
        if (-not (Wait-Internet $internetIp 15)) {
            Note '  the internet did not come back: ending the service'
            Stop-ServiceProcesses
        }
        if ($watchdog -and -not $watchdog.HasExited) { $watchdog.Kill() }
        Start-Service -Name $otherVpn -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }
}

# The three parts of the round, which windows-smoke.ps1 can run in processes of their own. What they share is in $beside: the
# state of the stand-in and the address of the peer. After an error the rest is left out and the stand-in is removed.
$beside = $null

function Remove-Beside {
    $script:beside = $null
    Get-NetFirewallRule -DisplayName 'CoCo VPN smoke test peer beside' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
    Remove-AmneziaStandIn
}

function Test-BesideAmnezia {
    Start-Round 'CoCo VPN beside an installed AmneziaVPN' 960
    try {
        Install-AmneziaStandIn
        $before = @(Get-AmneziaState)
        $before | ForEach-Object { Note "  $_" }
        Check (@($before -match '^service .* Running ').Count -eq $amneziaServices.Count) 'beside AmneziaVPN: the stand-in is running'

        # Without an older CoCo: the uninstaller in AmneziaVPN's folder must not be taken for one.
        Check (-not (Test-Path -LiteralPath $cocoDir)) 'beside AmneziaVPN: no CoCo is installed before the first round'
        Check (Install-ByHand 600) 'beside AmneziaVPN: the installer, clicked through, finished'
        Test-AmneziaUnchanged $before 'installing CoCo'

        # The installer's Finish button starts the service and the app.
        $script:InstallRoot = $cocoDir
        $script:appExe = Join-Path $cocoDir "$appName.exe"
        $service = $null
        for ($i = 0; $i -lt 30 -and $service.State -ne 'Running'; $i++) { Start-Sleep -Seconds 1; $service = Get-CimInstance Win32_Service -Filter "Name = '$serviceName'" }
        Check ($service.State -eq 'Running') 'beside AmneziaVPN: the installer started the service'
        Check ($service.PathName -eq "`"$(Join-Path $cocoDir "$serviceName.exe")`"") "beside AmneziaVPN: the service path is quoted ($($service.PathName))"
        Start-Sleep -Seconds 10
        $app = Get-Process -Name $appName -ErrorAction SilentlyContinue | Select-Object -First 1
        Check ($null -ne $app -and $app.Path -eq $appExe -and $app.MainWindowTitle -like '*CoCo VPN*') 'beside AmneziaVPN: the installer started the app and its window is open'
        $null = Save-Screenshot 'beside-amnezia.png'
        Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
        Enable-ServiceDumps
        Restart-Service -Name $serviceName -Force

        # A saved server makes the app create the key that encrypts its settings.
        $peerExe = Join-Path $env:TEMP 'tunnel-peer.exe'
        $peer = Start-Peer $peerExe 31877 $false
        $config = $peer.Config
        $peer.Process.Kill()
        $profileText = @('[Interface]', "PrivateKey = $($config.clientPrivateKey)", "Address = $($config.clientIp)/32", 'DNS = 1.1.1.1',
            '[Peer]', "PublicKey = $($config.peerPublicKey)", "PresharedKey = $($config.presharedKey)", "AllowedIPs = $($config.peerIp)/32", 'Endpoint = 192.0.2.1:31877') -join "`n"
        $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
        $start.WorkingDirectory = $cocoDir
        @('--import', $profileText) | ForEach-Object { $start.ArgumentList.Add($_) }
        $app = [System.Diagnostics.Process]::Start($start)
        for ($i = 0; $i -lt 30 -and -not [Smoke.Credentials]::Describe('CoCoVPN/settingsIvTag'); $i++) { Start-Sleep -Seconds 1 }
        Start-Sleep -Seconds 2
        if (-not $app.HasExited) { $app.Kill() }
        foreach ($tag in $settingsTags) { Check ([bool][Smoke.Credentials]::Describe("CoCoVPN/$tag")) "beside AmneziaVPN: the app has its own $tag" }
        Check (Test-Path -LiteralPath 'HKCU:\Software\CoCoVPN\CoCoVPN') 'beside AmneziaVPN: the app has its own settings'
        Test-AmneziaUnchanged $before 'starting the app and saving a server'

        $route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
        $localIp = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
        $null = New-NetFirewallRule -DisplayName 'CoCo VPN smoke test peer beside' -Direction Inbound -Protocol UDP -LocalPort 31877 -Action Allow
        # The service writes no log here: "Save logs" is off again after the earlier rounds.
        Test-Tunnel 'beside AmneziaVPN' $peerExe $localIp 31877 $true $false $false
        Test-AmneziaUnchanged $before 'connecting and disconnecting'
        $script:beside = @{ Before = $before; LocalIp = $localIp }
    } catch {
        Check $false "beside AmneziaVPN: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
        Remove-Beside
    }
}

function Test-BesideApp {
    if (-not $beside) { Check $false 'beside AmneziaVPN, the app: left out, because the round before it had an error'; return }
    $isDone = $false
    try {
        Start-Round 'beside AmneziaVPN, the app' 600
        $before = $beside.Before
        Test-AppsBesideAmnezia (Join-Path $env:TEMP 'tunnel-peer.exe') $beside.LocalIp 31877 $before
        # Its tunnel service was stopped and started by this script, so that one line differs.
        $after = @(Get-AmneziaState)
        $changes = @(Compare-Object $before $after | Where-Object { $_.InputObject -notlike 'service AmneziaWGTunnel$AmneziaVPN *' })
        $changes | ForEach-Object { Note "  $($_.SideIndicator) $($_.InputObject)" }
        Check ($changes.Count -eq 0) "beside AmneziaVPN: nothing of AmneziaVPN changed after the app's connections"
        $beside.Before = $after
        $isDone = $true
    } catch {
        Check $false "beside AmneziaVPN: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
    } finally {
        if (-not $isDone) { Remove-Beside }
    }
}

function Test-BesideUpgrade {
    if (-not $beside) { Check $false 'beside AmneziaVPN, the upgrade: left out, because the round before it had an error'; return }
    try {
        Start-Round 'beside AmneziaVPN, the upgrade' 1900
        $before = $beside.Before
        # The service cleans up a tunnel left from before when it starts.
        Restart-Service -Name $serviceName -Force
        Start-Sleep -Seconds 3
        Check ((Get-Service -Name $serviceName).Status -eq 'Running') 'beside AmneziaVPN: the service restarts'
        Check ($null -eq (Get-Service -Name 'CoCoVPNSplitTunnel' -ErrorAction SilentlyContinue)) 'beside AmneziaVPN: the split tunnel driver is left to AmneziaVPN'
        Test-AmneziaUnchanged $before 'restarting the service'

        Add-KeptServer
        $keys = @($settingsTags | ForEach-Object { [Smoke.Credentials]::Describe("CoCoVPN/$_") })
        Uninstall-CoCo
        Test-AmneziaUnchanged $before 'uninstalling CoCo'

        # The upgrade of an older build, whose uninstall script went beyond CoCo.
        Install-OlderCoCo
        Check (Install-ByHand 600) 'beside AmneziaVPN: the installer, clicked through over an older CoCo, finished'
        Check (Test-Path -LiteralPath (Join-Path $marksDir 'uninstalled CoCo VPN.txt')) 'beside AmneziaVPN: the installer removed the older CoCo build'
        $ran = "$(Get-Content -LiteralPath (Join-Path $marksDir 'script that ran.txt') -Raw -ErrorAction SilentlyContinue)"
        Check ($ran.StartsWith('rem CoCo VPN only:')) "beside AmneziaVPN: the older build was removed with today's uninstall script"
        Test-AmneziaUnchanged $before 'upgrading an older CoCo'
        # The installer's Finish button starts the app. The settings are those from before the older build was removed.
        for ($i = 0; $i -lt 30 -and -not ($app = Get-Process -Name $appName -ErrorAction SilentlyContinue | Select-Object -First 1); $i++) { Start-Sleep -Seconds 1 }
        Check (Test-KeptServer $app) 'beside AmneziaVPN: after installing over an older CoCo, the app still has the server'
        $null = Save-Screenshot 'beside-upgraded.png' -InLog
        Check (-not (Compare-Object $keys @($settingsTags | ForEach-Object { [Smoke.Credentials]::Describe("CoCoVPN/$_") }))) 'beside AmneziaVPN: the key of the settings is the same'
        Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
        Uninstall-CoCo
        Test-AmneziaUnchanged $before 'uninstalling the upgraded CoCo'

        # This test's own check: does the comparison notice an uninstall script that goes too far?
        & cmd.exe /c (Join-Path $PSScriptRoot 'stand-in\old-post-uninstall.cmd') 2>&1 | Out-Null
        Start-Sleep -Seconds 2
        Check (@(Compare-Object $before @(Get-AmneziaState)).Count -gt 0) 'beside AmneziaVPN: the comparison notices a changed stand-in'
    } catch {
        Check $false "beside AmneziaVPN: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
    } finally {
        Remove-Beside
    }
}
