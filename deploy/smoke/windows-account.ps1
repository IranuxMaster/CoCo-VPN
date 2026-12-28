# Who owns the installed files, and who may change them, when an administrator of the PC installs CoCo VPN: before and after
# the first start of the service, after a second installation over the first one, and what the uninstaller leaves.
# -Account 'this' is the account of the test machine. -Account 'another' is a second administrator, made for this test, who
# starts the installer without administrator rights and lets it ask Windows for them, as on a PC. The machine answers that
# question by itself, so the window for it is not covered.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory,
    [Parameter(Mandatory)] [ValidateSet('this', 'another')] [string]$Account)
$ErrorActionPreference = 'Stop'

# The folder of the installer's own choice: only there it finds an earlier installation.
$InstallRoot = Join-Path $env:ProgramFiles 'CoCo VPN'
$serviceName = 'CoCoVPN-service'
$appName = 'CoCoVPN'
$appExe = Join-Path $InstallRoot 'CoCoVPN.exe'
$user = 'coco-owner'
$directory = 'C:\coco-owner'

New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$InstallerPath = (Resolve-Path -LiteralPath $InstallerPath).Path
$report = Join-Path $OutputDirectory 'account.txt'
$failures = New-Object System.Collections.Generic.List[string]
function Note([string]$line) { Write-Host $line; Add-Content -LiteralPath $report -Value $line -Encoding utf8 }
function Check([bool]$passed, [string]$what) { if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) } }
function Save-Screenshot([string]$name, [switch]$InLog) {
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $bitmap = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
        [System.Drawing.Graphics]::FromImage($bitmap).CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
        $bitmap.Save((Join-Path $OutputDirectory $name), [System.Drawing.Imaging.ImageFormat]::Png)
        if ($InLog) {
            $stream = New-Object System.IO.MemoryStream
            $bitmap.Save($stream, [System.Drawing.Imaging.ImageFormat]::Jpeg)
            Write-Host "PICTURE-BEGIN $name"
            [Convert]::ToBase64String($stream.ToArray()) -split '(.{4000})' | Where-Object { $_ } | ForEach-Object { Write-Host $_ }
            Write-Host "PICTURE-END $name"
        }
        return $true
    } catch { Note "  screenshot $name failed: $($_.Exception.Message)"; return $false }
}
. (Join-Path $PSScriptRoot 'windows-rounds.ps1')
. (Join-Path $PSScriptRoot 'windows-logs.ps1')
. (Join-Path $PSScriptRoot 'windows-service-ends.ps1')
. (Join-Path $PSScriptRoot 'windows-tunnel.ps1')
. (Join-Path $PSScriptRoot 'windows-service-access.ps1')
. (Join-Path $PSScriptRoot 'windows-account-leftovers.ps1')

$thisSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$userSid = ''
function Get-Who([string]$sid) {
    switch ($sid) {
        'S-1-5-18' { return 'system' }
        'S-1-5-32-544' { return 'administrators' }
        'S-1-5-32-545' { return 'users' }
        $userSid { return 'the second administrator' }
        $thisSid { return 'the account of the machine' }
        default { return 'another account' }
    }
}

function Write-SignIn([string]$what, $facts) {
    $kind = @('unknown', 'no difference made', 'elevated', 'limited')[[int]$facts.elevation]
    Note "  ${what}: $kind, administrator $($facts.isAdministrator), session $($facts.session), new files belong to: $(Get-Who $facts.owner)$(if ($facts.fileOwner) { ", a file made there belongs to: $(Get-Who $facts.fileOwner)" })$(if ($facts.error) { ", error: $($facts.error)" })"
}

# Runs a program as the chosen account until it ends. $whileOpen gets the process, for a program with windows.
function Invoke-AsAccount([string]$name, [string]$file, [string[]]$arguments, [int]$seconds, [scriptblock]$whileOpen) {
    foreach ($old in 'result.json', 'started.txt', 'elevated.json') { Remove-Item -LiteralPath (Join-Path $directory $old) -Force -ErrorAction SilentlyContinue }
    @{ file = $file; arguments = $arguments } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $directory 'program.json')
    $as = if ($credential) { @{ Credential = $credential; LoadUserProfile = $true } } else { @{} }
    $null = Start-Process -FilePath (Get-Process -Id $PID).Path -WorkingDirectory $directory -WindowStyle Hidden -PassThru @as `
        -ArgumentList "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$(Join-Path $directory 'run.ps1')`" -Directory `"$directory`""
    $answer = Join-Path $directory 'result.json'
    $started = Join-Path $directory 'started.txt'
    if ($whileOpen) {
        for ($i = 0; $i -lt 120 -and -not (Test-Path -LiteralPath $started) -and -not (Test-Path -LiteralPath $answer); $i++) { Start-Sleep -Milliseconds 500 }
        if (Test-Path -LiteralPath $started) {
            Start-Sleep -Milliseconds 500
            $process = Get-Process -Id ([int](Get-Content -LiteralPath $started -Raw)) -ErrorAction SilentlyContinue
            if ($process) { & $whileOpen $process }
        }
    }
    for ($i = 0; $i -lt $seconds -and -not (Test-Path -LiteralPath $answer); $i++) { Start-Sleep -Seconds 1 }
    if (-not (Test-Path -LiteralPath $answer)) {
        $null = Save-Screenshot "$name-stuck.png" -InLog
        if (Test-Path -LiteralPath $started) { Stop-Process -Id ([int](Get-Content -LiteralPath $started -Raw)) -Force -ErrorAction SilentlyContinue }
        throw "$name did not end in $seconds s"
    }
    Start-Sleep -Milliseconds 500
    $result = Get-Content -LiteralPath $answer -Raw | ConvertFrom-Json
    Write-SignIn "$name was started" $result
    foreach ($log in 'out.log', 'err.log') { Copy-Item -LiteralPath (Join-Path $directory $log) -Destination (Join-Path $OutputDirectory "$name.$log") -ErrorAction SilentlyContinue }
    if ($result.exitCode) {
        foreach ($log in 'out.log', 'err.log') { Get-Content -LiteralPath (Join-Path $directory $log) -Tail 5 -ErrorAction SilentlyContinue | ForEach-Object { Note "  ${name}: $_" } }
    }
    return $result
}

# Every file and folder with its owner, its entries and the number Windows gave it, which a copy does not keep.
function Get-Installed {
    $sid = [Security.Principal.SecurityIdentifier]
    $list = [ordered]@{}
    foreach ($item in @(Get-Item -LiteralPath $InstallRoot) + @(Get-ChildItem -LiteralPath $InstallRoot -Recurse -Force)) {
        $acl = Get-Acl -LiteralPath $item.FullName
        $entries = @($acl.GetAccessRules($true, $true, $sid) | ForEach-Object {
            "$($_.AccessControlType) $(Get-Who $_.IdentityReference.Value) 0x$(([int]$_.FileSystemRights).ToString('x'))$(if ($_.IsInherited) { ' (from above)' })" }) -join ', '
        $list[$item.FullName.Substring($InstallRoot.Length) + '\'] = [pscustomobject]@{
            Rights = "owner $(Get-Who $acl.GetOwner($sid).Value); $entries"
            Number = "$(& fsutil.exe file queryFileID $item.FullName)" -replace '^.*(0x[0-9a-fA-F]+).*$', '$1'
        }
    }
    return $list
}

function Write-Installed($list, [string]$when) {
    Note "  $($list.Count) files and folders $when, by owner and rights:"
    $list.GetEnumerator() | Group-Object { $_.Value.Rights } | Sort-Object Count -Descending | ForEach-Object {
        Note "    $($_.Count): $($_.Name)"
        if ($_.Count -le 12) { Note "      $(($_.Group | ForEach-Object { $_.Key }) -join ' ')" }
    }
    $list.GetEnumerator() | ForEach-Object { "$($_.Key) | $($_.Value.Rights) | $($_.Value.Number)" } | Set-Content -LiteralPath (Join-Path $OutputDirectory "installed $when.txt") -Encoding utf8
    $copies = @($list.Keys | Where-Object { $_ -match '\.(new|old)-[0-9a-f]{32}\\$' })
    $copies | Select-Object -First 10 | ForEach-Object { Note "  left behind: $_" }
    Check ($copies.Count -eq 0) "${when}: no copy is left behind ($($copies.Count))"
}

function Write-InstallerLines {
    Get-Content -LiteralPath (Join-Path $InstallRoot 'InstallationLog.txt') -ErrorAction SilentlyContinue |
        Where-Object { $_ -match 'rights of the|rights set:|not replaced|rights not|left alone' } | Select-Object -First 40 | ForEach-Object { Note "  installer: $_" }
}

$credential = $null
$rule = $null
$pages = $null
try {
    Start-Round 'the accounts' 300
    $policy = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
    Note "  Windows: $((Get-CimInstance Win32_OperatingSystem).Caption); EnableLUA $($policy.EnableLUA), ConsentPromptBehaviorAdmin $($policy.ConsentPromptBehaviorAdmin), FilterAdministratorToken $($policy.FilterAdministratorToken)"
    Note "  default owner for administrators (nodefaultadminowner): $((Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa').nodefaultadminowner)"
    $null = New-Item -ItemType Directory -Force -Path $directory
    if ($Account -eq 'another') {
        $credential = New-OrdinaryAccount $user
        $userSid = [Security.Principal.NTAccount]::new($env:COMPUTERNAME, $user).Translate([Security.Principal.SecurityIdentifier]).Value
        $group = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544').Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]
        $null = & net.exe localgroup $group $user /add
        if ($LASTEXITCODE -ne 0) { throw 'the account did not become an administrator' }
        $null = & icacls.exe $directory /grant "${user}:(OI)(CI)M"
    }
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'windows-account-run.ps1') -Destination (Join-Path $directory 'run.ps1')
    $setup = Join-Path $directory 'setup.exe'
    Copy-Item -LiteralPath $InstallerPath -Destination $setup

    $plain = Invoke-AsAccount 'a program' '' @() 120
    $elevatedFile = Join-Path $directory 'elevated.json'
    $elevated = if (Test-Path -LiteralPath $elevatedFile) { Get-Content -LiteralPath $elevatedFile -Raw | ConvertFrom-Json }
    if ($elevated) { Write-SignIn 'a program started as administrator' $elevated }
    if ($Account -eq 'another') {
        # Without both, the rest would not show what a PC does.
        Check ($plain.elevation -eq 3 -and -not $plain.isAdministrator) 'the second administrator starts programs without administrator rights'
        Check ($elevated.elevation -eq 2 -and $elevated.isAdministrator) 'the second administrator gets them from Windows on request'
        if ($failures.Count) { throw 'the accounts are not as on a PC' }
    }

    # Only for the account that runs this script: the settings of the other one are not loaded here.
    $leftBefore = if ($Account -eq 'this') { Get-Leftovers }
    Start-Round 'installation' 900
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    if ($Account -eq 'this') {
        $result = Invoke-AsAccount 'install' $setup @('install', '--accept-licenses', '--default-answer', '--confirm-command') 780
    } else {
        # On the command line the installer never asks Windows for the rights, so this account clicks through the pages. The
        # last one starts the service. It is kept from that here, so that the installer's work can be seen alone.
        $hold = Start-ThreadJob -ArgumentList $serviceName -ScriptBlock {
            param($name)
            while ($true) {
                $null = & sc.exe config $name start= disabled
                if ($LASTEXITCODE -eq 0) { return }
                Start-Sleep -Milliseconds 100
            }
        }
        $result = Invoke-AsAccount 'install' $setup @() 60 { param($process) $script:pages = Invoke-SetupPages $process 600 { } }
        Check ($script:pages.Finished) 'the installer, clicked through, finished'
        Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
        Check ($null -ne ($hold | Wait-Job -Timeout 5)) 'the service was kept from starting'
        $hold | Remove-Job -Force
    }
    Check ($result.exitCode -eq 0) "the installer finished with exit code 0 ($($result.exitCode))"
    Write-InstallerLines
    Check ((Get-Service -Name $serviceName).Status -eq 'Stopped') 'the service has not started yet'
    $before = Get-Installed
    Write-Installed $before 'after the installation'
    Test-FolderRights $InstallRoot 'after the installation'

    Start-Round 'the first start of the service' 300
    Set-Service -Name $serviceName -StartupType Automatic
    Start-Service -Name $serviceName
    (Get-Service -Name $serviceName).WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
    Start-Sleep -Seconds 5
    $after = Get-Installed
    Write-Installed $after 'after the start of the service'
    $changed = @($before.Keys | Where-Object { -not $after.Contains($_) -or $after[$_].Rights -ne $before[$_].Rights -or $after[$_].Number -ne $before[$_].Number })
    $changed | Select-Object -First 20 | ForEach-Object { Note "  changed by the service: $_ from '$($before[$_].Rights)' to '$($after[$_].Rights)'" }
    $after.Keys | Where-Object { -not $before.Contains($_) } | ForEach-Object { Note "  new since the service runs: $_" }
    Check ($changed.Count -eq 0) "the service changed nothing that was installed ($($changed.Count))"
    Check ((Get-Service -Name $serviceName).Status -eq 'Running') 'the service runs'

    Start-Round 'a connection' 600
    $peerExe = Join-Path $env:TEMP 'tunnel-peer.exe'
    Push-Location (Join-Path $PSScriptRoot 'tunnel-peer')
    try { & go build -mod=readonly -o $peerExe . 2>&1 | ForEach-Object { Write-Host $_ } } finally { Pop-Location }
    $route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    $localIp = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
    $rule = New-NetFirewallRule -DisplayName 'CoCo VPN smoke test peer' -Direction Inbound -Protocol UDP -LocalPort 31877 -Action Allow
    Test-Tunnel 'WireGuard' $peerExe $localIp 31877 $false $false $false

    Start-Round 'installing again' 900
    $script:pages = $null
    $result = Invoke-AsAccount 'install-again' $setup @() 60 { param($process) $script:pages = Invoke-SetupPages $process 600 { } }
    Check ($script:pages.Finished) 'installing again, clicked through, finished'
    for ($i = 0; $i -lt 30 -and (Get-Service -Name $serviceName -ErrorAction SilentlyContinue).Status -ne 'Running'; $i++) { Start-Sleep -Seconds 1 }
    Check ((Get-Service -Name $serviceName -ErrorAction SilentlyContinue).Status -eq 'Running') 'installing again: the installer started the service'
    Check (Test-Path -LiteralPath $appExe) 'installing again: the app is installed'
    Start-Sleep -Seconds 5
    Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
    Write-InstallerLines
    Write-Installed (Get-Installed) 'after installing again'
    Test-FolderRights $InstallRoot 'after installing again'
    Test-Tunnel 'WireGuard again' $peerExe $localIp 31877 $false $false $false

    if ($Account -eq 'this') {
        Start-Round 'the app in use, before it is removed' 300
        Use-AppOnce
        $leftUsed = Get-Leftovers
    }

    Start-Round 'uninstallation' 660
    $tool = Join-Path $InstallRoot 'maintenancetool.exe'
    if ($Account -eq 'this') {
        $result = Invoke-AsAccount 'uninstall' $tool @('purge', '--default-answer', '--confirm-command') 600
    } else {
        $result = Invoke-AsAccount 'uninstall' $tool @() 60 { param($process) $script:pages = Invoke-SetupPages $process 600 { } }
    }
    Check ($result.exitCode -eq 0) "the uninstaller finished with exit code 0 ($($result.exitCode))"
    for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath $InstallRoot); $i++) { Start-Sleep -Seconds 1 }
    Check ($null -eq (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)) 'the service is removed'
    $left = @(Get-ChildItem -LiteralPath $InstallRoot -Recurse -Force -ErrorAction SilentlyContinue)
    Note "  the installation folder is $(if (Test-Path -LiteralPath $InstallRoot) { 'still there' } else { 'gone' }), files and folders in it: $($left.Count)"
    $left | Select-Object -First 20 | ForEach-Object { Note "  left by the uninstaller: $($_.FullName.Substring($InstallRoot.Length))" }
    Check (-not (Test-Path -LiteralPath $appExe)) 'the app is removed'
    if ($Account -eq 'this') { Write-Leftovers $leftBefore $leftUsed (Get-Leftovers) }
} catch {
    Check $false "stopped: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
    if ($rule) { $rule | Remove-NetFirewallRule }
    if ($credential) { $null = & net.exe user $user /delete 2>$null }
}
Show-JobNotes
if ($failures.Count) { Note "RESULT: FAILED ($($failures.Count)): $($failures -join '; ')"; exit 1 }
Note 'RESULT: PASSED'
