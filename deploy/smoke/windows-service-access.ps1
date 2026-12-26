# The part of windows-smoke.ps1 about who may use the background service. It loads this file and provides Note and Check.
# A new account without administrator rights runs service-access-probe.ps1 twice: on the desktop of this session, where the
# service must answer it, and as a task in the background, where it must not. The same account must not be able to
# change the installed files or the service's own. Then it takes the service's place on its pipe, and the app must not
# speak to it. The rounds of windows-tunnel.ps1 show that the app speaks to the real service.

function Wait-ProbeResult([string]$path, [int]$seconds) {
    for ($i = 0; $i -lt $seconds * 2 -and -not (Test-Path -LiteralPath $path); $i++) { Start-Sleep -Milliseconds 500 }
    if (-not (Test-Path -LiteralPath $path)) { throw 'the probe gave no result' }
    return Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
}

# Starts the probe as a task of the account, in the background. Returns the name of the task.
function Start-BackgroundProbe([pscredential]$credential, [string]$arguments) {
    $task = "coco-access-$([guid]::NewGuid().ToString('N'))"
    $action = New-ScheduledTaskAction -Execute (Get-Process -Id $PID).Path -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass $arguments"
    $null = Register-ScheduledTask -TaskName $task -Action $action -User $credential.UserName -Password $credential.GetNetworkCredential().Password -RunLevel Limited
    Start-ScheduledTask -TaskName $task
    return $task
}

# An ordinary account with a password of this run only, never shown.
function New-OrdinaryAccount([string]$user) {
    $text = 'aA1!' + (-join (1..10 | ForEach-Object { [char][Security.Cryptography.RandomNumberGenerator]::GetInt32(97, 123) }))
    # net.exe, because the cmdlets for accounts do not load in every PowerShell 7. New accounts are ordinary users.
    $null = & net.exe user $user $text /add
    if ($LASTEXITCODE -ne 0) { throw 'the account was not made' }
    return [pscredential]::new("$env:COMPUTERNAME\$user", (ConvertTo-SecureString $text -AsPlainText -Force))
}

# The service runs from the installation folder as the system, so only the system and administrators may change what is in it.
# Reads the owner and the entries of every file and folder, as Windows lists them. An attempt to write would show nothing:
# the account of this test is an administrator. TrustedInstaller is Windows itself.
function Test-FolderRights([string]$folder, [string]$when) {
    $trusted = 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    $readOnly = 0x1200A9 -bor 0x20000000 -bor -2147483648 # read and execute, also as generic rights
    $sid = [Security.Principal.SecurityIdentifier]
    $all = @(Get-Item -LiteralPath $folder) + @(Get-ChildItem -LiteralPath $folder -Recurse -Force)
    $changeable = @(foreach ($item in $all) {
        $acl = Get-Acl -LiteralPath $item.FullName
        $isOwned = $acl.GetOwner($sid).Value -notin $trusted
        $entries = @($acl.GetAccessRules($true, $true, $sid) | Where-Object {
            $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -notin $trusted -and ([int]$_.FileSystemRights -band -bnot $readOnly)
        })
        if ($isOwned -or $entries.Count -gt 0) { "$($item.Name) (owner: $(if ($isOwned) { 'another account' } else { 'fine' }), entries: $($entries.Count))" }
    })
    $changeable | Select-Object -First 10 | ForEach-Object { Note "  others can change: $_" }
    Check ($all.Count -gt 20 -and $changeable.Count -eq 0) "${when}: only the system and administrators can change the installed files ($($changeable.Count) of $($all.Count) can be changed by others)"
}

# Spoils a folder: a file that ordinary users may write, one that belongs to them, a file that a program keeps open for
# writing, a link to a folder outside, and a folder that ordinary users may not even read. The rights of the last two must stay
# as they are.
function New-SpoiledFolder([string]$folder, [string[]]$names, [string]$outside) {
    $null = New-Item -ItemType Directory -Path $outside -Force
    Set-Content -LiteralPath (Join-Path $outside 'outside.txt') -Value 'outside'
    $null = & icacls.exe $outside /grant '*S-1-5-32-545:(OI)(CI)M'
    $null = New-Item -ItemType Junction -Path (Join-Path $folder 'link') -Target $outside
    $null = & icacls.exe (Join-Path $folder $names[0]) /grant '*S-1-5-32-545:M'
    $null = & icacls.exe (Join-Path $folder $names[1]) /setowner '*S-1-5-32-545'
    $strict = Join-Path $folder 'strict'
    $null = New-Item -ItemType Directory -Path $strict
    $null = & icacls.exe $strict /setowner '*S-1-5-32-544'
    $null = & icacls.exe $strict /inheritance:r /grant '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F'
    Set-Content -LiteralPath (Join-Path $strict 'inside.txt') -Value 'inside'
    $kept = @($outside, (Join-Path $outside 'outside.txt'), $strict, (Join-Path $strict 'inside.txt'))
    $first = Join-Path $folder $names[0]
    $sid = [Security.Principal.SecurityIdentifier]
    Check (@((Get-Acl -LiteralPath $first).GetAccessRules($true, $false, $sid)).Count -gt 0 -and
        (Get-Acl -LiteralPath (Join-Path $folder $names[1])).GetOwner($sid).Value -eq 'S-1-5-32-545') 'the rights of two files were changed for the test'
    return @{
        First = $first
        Hash = (Get-FileHash -LiteralPath $first).Hash
        Open = New-Object System.IO.FileStream $first, 'Open', 'ReadWrite', 'ReadWrite, Delete'
        Outside = $outside
        Strict = $strict
        Kept = $kept
        Rights = @($kept | ForEach-Object { (Get-Acl -LiteralPath $_).Sddl })
        Link = Join-Path $folder 'link'
    }
}

function Test-SpoiledFolder($spoiled, [string]$folder, [string]$when) {
    $spoiled.Open.WriteByte(65)
    $spoiled.Open.Dispose()
    Check ((Get-FileHash -LiteralPath $spoiled.First).Hash -eq $spoiled.Hash) "${when}: a program that had a file open cannot change it any more"
    $rights = @($spoiled.Kept | ForEach-Object { (Get-Acl -LiteralPath $_).Sddl })
    Check (($rights[0, 1] -join '|') -eq ($spoiled.Rights[0, 1] -join '|')) "${when}: the folder behind a link has the rights it had"
    Check ($rights[2] -notmatch ';BU\)' -and ($rights[2, 3] -join '|') -eq ($spoiled.Rights[2, 3] -join '|')) "${when}: a stricter folder has the rights it had"
    Remove-Item -LiteralPath $spoiled.Strict -Recurse -Force
    Check (Test-Path -LiteralPath $spoiled.Link) "${when}: the link is still there"
    [System.IO.Directory]::Delete($spoiled.Link) # the link, not what it leads to
    Remove-Item -LiteralPath $spoiled.Outside -Recurse -Force
    Check (@(Get-ChildItem -LiteralPath $folder -Recurse -Force | Where-Object { $_.Name -match '\.(new|old)-[0-9a-f]{32}$' }).Count -eq 0) "${when}: no copy is left behind"
    Test-FolderRights $folder $when
}

# The last step of the installer by itself, with Windows' own PowerShell, on a folder made for it.
function Test-LastStep {
    $folder = 'C:\CoCo VPN last step'
    try {
        $null = New-Item -ItemType Directory -Path (Join-Path $folder 'below') -Force
        foreach ($i in 1..12) { Set-Content -LiteralPath (Join-Path $folder "file $i.txt") -Value $i; Set-Content -LiteralPath (Join-Path $folder "below\file $i.txt") -Value $i }
        $spoiled = New-SpoiledFolder $folder @('file 1.txt', 'below\file 2.txt') 'C:\CoCo VPN outside'
        $script = Join-Path $PSScriptRoot '..\installer\qif\protect-folders.ps1'
        & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script -Target $folder -Last | ForEach-Object { Note "  $_" }
        Check ($LASTEXITCODE -eq 0) "the last step of the installer ends well ($LASTEXITCODE)"
        Test-SpoiledFolder $spoiled $folder 'after the last step of the installer'
    } catch {
        Check $false "the last step of the installer: $($_.Exception.Message)"
    } finally {
        if ($spoiled) { $spoiled.Open.Dispose() }
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# The service looks at the installation folder when it starts, in case the installer or a later tool has left something.
function Test-FolderRepair {
    try {
        Stop-Service -Name $serviceName -Force
        $spoiled = New-SpoiledFolder $InstallRoot @('installer.dat', 'tunnel.dll') 'C:\CoCo VPN outside'
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        Start-Service -Name $serviceName
        (Get-Service -Name $serviceName).WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
        Note "  MEASURE milliseconds until the service runs, with files to replace: $($watch.ElapsedMilliseconds)"
        Test-SpoiledFolder $spoiled $InstallRoot 'after the service has started again'
    } catch {
        Check $false "the service and the installation folder: $($_.Exception.Message)"
    } finally {
        if ($spoiled) { $spoiled.Open.Dispose() }
        if ((Get-Service -Name $serviceName).Status -ne 'Running') { Start-Service -Name $serviceName }
    }
}

# Before the first installation: a folder that existed before, with a file of an ordinary account in it. The installer
# must refuse it, because what is in it would stay beside the service, and must leave it as it was.
function Test-TakenFolder {
    Note 'Round: an installation folder that somebody else has filled'
    $user = 'coco-before'
    $folder = 'C:\CoCo VPN taken'
    $file = Join-Path $folder 'version.dll'
    try {
        $null = New-OrdinaryAccount $user
        $null = New-Item -ItemType Directory -Path $folder
        Set-Content -LiteralPath $file -Value 'not from CoCo'
        $null = & icacls.exe $folder /grant "${user}:(OI)(CI)F"
        $null = & icacls.exe $file /setowner $user
        $exit = Run 'install-taken' $InstallerPath @('install', '--root', "`"$folder`"", '--accept-licenses', '--auto-answer', 'OverwriteTargetDirectory=Yes', '--default-answer', '--confirm-command') 600
        $isOurs = [bool](Select-String -Path (Join-Path $OutputDirectory 'install-taken.*.log') -Pattern 'is not empty and other users' -Quiet)
        Check ($exit -ne 0 -and $isOurs) 'taken folder: the installer refuses it and says why'
        Get-ChildItem -LiteralPath $folder -Force | ForEach-Object { Note "  in the folder afterwards: $($_.Name)" }
        Check (@(Get-ChildItem -LiteralPath $folder -Force).Count -eq 1 -and (Get-Content -LiteralPath $file -Raw).Trim() -eq 'not from CoCo') 'taken folder: nothing was put there, and the file is still there'
        Check (@(Get-Service -Name '*CoCo*' -ErrorAction SilentlyContinue).Count -eq 0) 'taken folder: no service was installed'
    } catch {
        Check $false "taken folder: $($_.Exception.Message)"
    } finally {
        $null = & net.exe user $user /delete 2>$null
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Folders that the service has moved aside belong to somebody else: the uninstaller must leave them when something is in them.
function New-MovedAside {
    foreach ($folder in "$env:ProgramData\CoCoVPN.old-test", "$env:ProgramData\CoCoVPN\log.old-test") {
        $null = New-Item -ItemType Directory -Force -Path $folder
        $file = Join-Path $folder 'kept.txt'
        Set-Content -LiteralPath $file -Value 'kept'
        $file
    }
}

function Test-ServiceAccess {
    Note 'Round: who may use the service'
    $user = 'coco-access'
    $directory = 'C:\coco-access'
    $app = $null
    $tasks = @()
    try {
        Check (Test-Path -LiteralPath (Join-Path $InstallRoot 'run')) 'access: the service made its own folder'
        # The desktop of the runner must be in use, or the service is right to refuse.
        Note "  this program is in session $([System.Diagnostics.Process]::GetCurrentProcess().SessionId); sessions: $((& query.exe session 2>&1 | Out-String).Trim() -replace '\s*\r?\n\s*', ' | ')"
        $credential = New-OrdinaryAccount $user
        # Members of "Performance Log Users" may run tasks in the background; it gives no other rights that matter here.
        $group = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-559').Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]
        $null = & net.exe localgroup $group $user /add
        if ($LASTEXITCODE -ne 0) { throw 'the account may not run tasks' }
        $null = New-Item -ItemType Directory -Path $directory
        $null = & icacls.exe $directory /grant "${user}:(OI)(CI)M"
        $probe = Join-Path $directory 'probe.ps1'
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'service-access-probe.ps1') -Destination $probe
        $connect = "-File `"$probe`" -Mode connect -InstallRoot `"$InstallRoot`""

        $here = Join-Path $directory 'desktop.json'
        Start-Process -FilePath (Get-Process -Id $PID).Path -Credential $credential -LoadUserProfile -WorkingDirectory $directory -WindowStyle Hidden `
            -ArgumentList "-NoProfile -NonInteractive -ExecutionPolicy Bypass $connect -Output `"$here`""
        $desktop = Wait-ProbeResult $here 90
        $session = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
        Check (-not $desktop.isAdministrator -and $desktop.session -eq $session) 'access: the first program runs on this desktop without administrator rights'
        $greeting = [Text.Encoding]::BigEndianUnicode.GetString([Convert]::FromBase64String($desktop.main)) + [Text.Encoding]::Latin1.GetString([Convert]::FromBase64String($desktop.main))
        Check (($greeting -replace "`0", '') -match 'IpcInterface') 'access: the service said what it offers'
        Check ($desktop.opened -eq 2 -and $desktop.main -and $desktop.tunnels) 'access: the service answers a program on this desktop'

        $there = Join-Path $directory 'background.json'
        $tasks += Start-BackgroundProbe $credential "$connect -Output `"$there`""
        $background = Wait-ProbeResult $there 90
        Check (-not $background.isAdministrator -and $background.session -ne $session) 'access: the second program runs in the background without administrator rights'
        Check ($background.opened -eq 2 -and -not $background.main -and -not $background.tunnels) 'access: the service does not answer a program in the background'

        foreach ($result in $desktop, $background) {
            Check ($null -eq $result.error -and $null -ne $result.writable -and $null -ne $result.readsPrivateFolder -and $null -ne $result.served) 'access: the program tried all files'
            Check ($result.writable.Count -eq 0) "access: the files of the app and the service cannot be changed ($($result.writable.Count) of 7 could)"
            Check (-not $result.readsPrivateFolder) "access: the service's own folder cannot be read"
        }
        Check ($desktop.served.Count + $background.served.Count -eq 0) "access: no other program can answer under the service's names while it runs"
        Check (@(Get-Process -Name $serviceName).Count -eq 1) 'access: the service still runs'

        if (-not $desktop.main) { throw 'without the words of the service the last part cannot run' }
        # The service is stopped, and the account's program answers under its name.
        Stop-Service -Name $serviceName -Force
        $place = Join-Path $directory 'place.json'
        $tasks += Start-BackgroundProbe $credential "-File `"$probe`" -Mode serve -Greeting $($desktop.main) -Seconds 45 -Output `"$place`""
        for ($i = 0; $i -lt 60 -and -not (Test-Path -LiteralPath "$place.ready"); $i++) { Start-Sleep -Milliseconds 500 }
        $app = Start-Process -FilePath $appExe -WorkingDirectory $InstallRoot -PassThru
        $answer = Wait-ProbeResult $place 90
        Check ($answer.connections -gt 0) 'access: the app found the program in the place of the service'
        Check ($answer.received -eq 0) 'access: the app sent it nothing'
        $app.Refresh()
        Check (-not $app.HasExited -and $app.Responding) 'access: the app keeps running'
    } catch {
        Check $false "access: $($_.Exception.Message)"
    } finally {
        if ($app -and -not $app.HasExited) { $app.Kill(); Wait-Exit $app }
        foreach ($task in $tasks) { Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue; Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue }
        Start-Service -Name $serviceName -ErrorAction SilentlyContinue
        $null = & net.exe user $user /delete 2>$null
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
    }
    Check ((Get-Service -Name $serviceName).Status -eq 'Running') 'access: the service runs again'
}
