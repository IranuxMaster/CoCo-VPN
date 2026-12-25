# The part of windows-smoke.ps1 that checks CoCo VPN beside an installed AmneziaVPN. It loads this file after
# windows-tunnel.ps1. A stand-in takes AmneziaVPN's places on this machine: folder, uninstaller, services, process, pipes,
# settings, credentials and files. The installer is clicked through like a user does, CoCo connects, its service restarts
# and it is uninstalled. Then it is installed over an older CoCo build with the uninstall script of that time.
# The stand-in must be exactly as before after every step.
# Not covered: the real AmneziaVPN, both connected at the same time, the split tunnel driver shared with AmneziaVPN.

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

function Test-BesideAmnezia {
    Note 'CoCo VPN beside an installed AmneziaVPN'
    $rule = $null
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

        # A saved server makes the app create the key that encrypts its settings.
        $peerExe = Join-Path $env:TEMP 'tunnel-peer.exe'
        $peer = Start-Peer $peerExe 51877 $false
        $config = $peer.Config
        $peer.Process.Kill()
        $profileText = @('[Interface]', "PrivateKey = $($config.clientPrivateKey)", "Address = $($config.clientIp)/32", 'DNS = 1.1.1.1',
            '[Peer]', "PublicKey = $($config.peerPublicKey)", "PresharedKey = $($config.presharedKey)", "AllowedIPs = $($config.peerIp)/32", 'Endpoint = 192.0.2.1:51877') -join "`n"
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
        $rule = New-NetFirewallRule -DisplayName 'CoCo VPN smoke test peer' -Direction Inbound -Protocol UDP -LocalPort 51877 -Action Allow
        Test-Tunnel 'beside AmneziaVPN' $peerExe $localIp 51877 $true $false
        Test-AmneziaUnchanged $before 'connecting and disconnecting'

        # The service cleans up a tunnel left from before when it starts.
        Restart-Service -Name $serviceName -Force
        Start-Sleep -Seconds 3
        Check ((Get-Service -Name $serviceName).Status -eq 'Running') 'beside AmneziaVPN: the service restarts'
        Check ($null -eq (Get-Service -Name 'CoCoVPNSplitTunnel' -ErrorAction SilentlyContinue)) 'beside AmneziaVPN: the split tunnel driver is left to AmneziaVPN'
        Test-AmneziaUnchanged $before 'restarting the service'

        Uninstall-CoCo
        Test-AmneziaUnchanged $before 'uninstalling CoCo'

        # The upgrade of an older build, whose uninstall script went beyond CoCo.
        Install-OlderCoCo
        Check (Install-ByHand 600) 'beside AmneziaVPN: the installer, clicked through over an older CoCo, finished'
        Check (Test-Path -LiteralPath (Join-Path $marksDir 'uninstalled CoCo VPN.txt')) 'beside AmneziaVPN: the installer removed the older CoCo build'
        $ran = "$(Get-Content -LiteralPath (Join-Path $marksDir 'script that ran.txt') -Raw -ErrorAction SilentlyContinue)"
        Check ($ran.StartsWith('rem CoCo VPN only:')) "beside AmneziaVPN: the older build was removed with today's uninstall script"
        Test-AmneziaUnchanged $before 'upgrading an older CoCo'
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
        if ($rule) { $rule | Remove-NetFirewallRule }
        Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
        Remove-AmneziaStandIn
    }
}
