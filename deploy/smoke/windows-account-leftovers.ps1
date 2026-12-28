# Part of windows-account.ps1: what the uninstaller leaves in the user's profile, in ProgramData and in the registry after the
# app was used with a saved server. It only lists and decides nothing. Names and sizes are shown, never a value.

# "jacoco" is part of Gradle, which the test machine has.
$leftPattern = '(?<!ja)coco|amnezia|openvpn|wireguard|wintun|tap0901|tap-windows'

function Get-Leftovers {
    $found = New-Object System.Collections.Generic.SortedSet[string]
    # Files and folders. Below a folder that is named after the app everything counts.
    foreach ($place in $env:APPDATA, $env:LOCALAPPDATA, "$env:USERPROFILE\AppData\LocalLow", $env:ProgramData, "$env:USERPROFILE\Desktop",
        "$env:USERPROFILE\Documents", "$env:PUBLIC\Desktop", "$env:SystemRoot\System32\drivers", "$env:SystemRoot\System32\config\systemprofile\AppData") {
        Get-ChildItem -LiteralPath $place -Recurse -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName.Substring($place.Length) -match $leftPattern } |
            ForEach-Object { $null = $found.Add("file $($_.FullName)$(if ($_.PSIsContainer) { '\' } else { " ($($_.Length) bytes)" })") }
    }
    # The registry: the keys named after the app with all that is in them, and the usual lists
    foreach ($root in 'HKCU:\Software', 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node', 'Registry::HKEY_USERS\.DEFAULT\Software', 'HKLM:\SYSTEM\CurrentControlSet\Services',
        'HKCU:\Software\Classes', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall') {
        foreach ($key in Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match $leftPattern }) {
            foreach ($inner in @($key) + @(Get-ChildItem -LiteralPath $key.PSPath -Recurse -ErrorAction SilentlyContinue)) {
                $null = $found.Add("key $($inner.Name)")
                foreach ($name in $inner.GetValueNames()) {
                    $value = $inner.GetValue($name)
                    $size = if ($value -is [Array] -or $value -is [string]) { $value.Length } else { 4 }
                    $first = if ($value -is [byte[]]) { [Text.Encoding]::ASCII.GetString($value, 0, [Math]::Min(300, $value.Length)) } else { "$value" }
                    $null = $found.Add("value $($inner.Name)\$name (length $size$(if ($first.Replace([string][char]0, '').Contains('EncData')) { ', encrypted' }))")
                }
            }
        }
    }
    foreach ($list in 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run') {
        $key = Get-Item -LiteralPath $list -ErrorAction SilentlyContinue
        if ($key) { $key.GetValueNames() | Where-Object { $_ -match $leftPattern } | ForEach-Object { $null = $found.Add("start with Windows $($key.Name)\$_") } }
    }
    # Windows' store of passwords, where the key of the encrypted settings lies. cmdkey shows names only.
    & cmdkey.exe /list | Where-Object { $_ -match $leftPattern } | ForEach-Object { $null = $found.Add("credential $($_.Trim())") }
    Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object { "$($_.Name) $($_.InterfaceDescription)" -match $leftPattern } |
        ForEach-Object { $null = $found.Add("network adapter $($_.Name) ($($_.InterfaceDescription))") }
    Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match $leftPattern -and $_.DisplayName -notmatch 'smoke test' } |
        ForEach-Object { $null = $found.Add("firewall rule $($_.DisplayName)") }
    return , $found
}

# Uses the app as a person does before removing it: a saved server, logs on, start with Windows.
function Use-AppOnce {
    $settings = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
    if (-not (Test-Path -LiteralPath $settings)) { $null = New-Item -Path $settings -Force }
    Set-ItemProperty -LiteralPath $settings -Name 'saveLogs' -Value 'true'
    Set-ItemProperty -LiteralPath $settings -Name 'logEnableDate' -Value (Get-Date -Format s)
    # The same entry that the app writes when "start with Windows" is turned on
    Set-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name $appName -Value "$appExe --autostart"
    $server = @{ description = 'saved server'; hostName = '192.0.2.1'; defaultContainer = 'amnezia-xray'
        containers = @(@{ container = 'amnezia-xray'; xray = @{ last_config = '{}' } }) } | ConvertTo-Json -Depth 5 -Compress
    $key = 'vpn://' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($server)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
    $start.WorkingDirectory = $InstallRoot
    '--import', $key | ForEach-Object { $start.ArgumentList.Add($_) }
    $app = [System.Diagnostics.Process]::Start($start)
    try {
        Check (Wait-AppText $app 'saved server' 40) 'the app shows the saved server'
        Start-Sleep -Seconds 3
    } finally {
        if (-not $app.HasExited) { $app.Kill() }
        Wait-Exit $app
    }
}

function Write-Leftovers($before, $used, $left) {
    Note "  before the installation: $($before.Count), after using the app: $($used.Count), after uninstalling: $($left.Count)"
    foreach ($entry in $left) { Note "  $(if ($before.Contains($entry)) { 'there before' } else { 'LEFT' }): $entry" }
    $used | Set-Content -LiteralPath (Join-Path $OutputDirectory 'while-installed.txt') -Encoding utf8
    # A listing that cannot find the saved server would also show nothing afterwards.
    Check (@($used | Where-Object { $_ -match 'serversList' }).Count -ge 1) 'the listing finds the saved server while the app is installed'
}
