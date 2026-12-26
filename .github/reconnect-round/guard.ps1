# Runs round.ps1 in a process of its own. When it takes too long, this writes down what is there, ends the round, brings
# the network back and prints the report (encrypted).
param([string]$InstallerPath, [string]$OutputDirectory, [string]$Method, [string]$KillSwitch, [string]$Part, [switch]$AllowServer, [int]$Seconds = 660)
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$dns = Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object { $_.ServerAddresses }
$child = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -NoNewWindow -ArgumentList (@('-NoProfile', '-File', "`"$PSScriptRoot\round.ps1`"",
    '-InstallerPath', "`"$InstallerPath`"", '-OutputDirectory', "`"$OutputDirectory`"", '-Method', $Method, '-KillSwitch', $KillSwitch, '-Part', $Part) + @(if ($AllowServer) { '-AllowServer' }))
$null = $child.Handle
# GitHub gives up a machine that is offline for about two and a half minutes, so the guard steps in before that.
$watch = [System.Diagnostics.Stopwatch]::StartNew(); $online = 0; $why = ''
while (-not $child.WaitForExit(2000)) {
    try { if ((Invoke-WebRequest 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 3 -NoProxy).Content -match 'Microsoft Connect Test') { $online = $watch.Elapsed.TotalSeconds } } catch { }
    if ($watch.Elapsed.TotalSeconds - $online -gt 125) { $why = 'offline for 125 s'; break }
    if ($watch.Elapsed.TotalSeconds -gt $Seconds) { $why = "not finished in $Seconds s"; break }
}
if (-not $why) { exit $child.ExitCode }
$state = "$OutputDirectory\state.txt"
function Save([string]$title) {
    Add-Content $state "== $title $([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"
    Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'CoCo|tun2|dnstt|asker' } | ForEach-Object { Add-Content $state "process $($_.Name) $($_.Id) since $($_.StartTime.ToUniversalTime().ToString('HH:mm:ss')) responding $($_.Responding)" }
    Get-NetRoute -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceAlias -match '^tun2' -or $_.DestinationPrefix -in '0.0.0.0/0', '1.0.0.0/8', '128.0.0.0/1', '2000::/4' } | ForEach-Object { Add-Content $state "route $($_.DestinationPrefix) $($_.InterfaceAlias) $($_.NextHop)" }
    Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object { $_.ServerAddresses } | ForEach-Object { Add-Content $state "dns $($_.InterfaceAlias) $($_.ServerAddresses -join ',')" }
    $online = try { (Invoke-WebRequest 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 4 -NoProxy).StatusCode } catch { $_.Exception.Message }
    Add-Content $state "online: $online"
}
Add-Content $state "guard: $why, after $([int]$watch.Elapsed.TotalSeconds) s"
Save 'as it is'
Stop-Process -Id $child.Id -Force -ErrorAction SilentlyContinue
# Does the app still give the user a way out? Its window, the notice with its button, what the button does, the service.
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing, System.Windows.Forms
function Save-Picture([string]$name) {
    $all = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $full = New-Object System.Drawing.Bitmap $all.Width, $all.Height
    [System.Drawing.Graphics]::FromImage($full).CopyFromScreen($all.Location, [System.Drawing.Point]::Empty, $all.Size)
    $stream = New-Object System.IO.MemoryStream; $full.Save($stream, [System.Drawing.Imaging.ImageFormat]::Jpeg)
    [System.IO.File]::WriteAllBytes("$OutputDirectory\$name.jpg", $stream.ToArray())
    Add-Content "$OutputDirectory\zpictures.txt" "PIC $name $([Convert]::ToBase64String($stream.ToArray()))"
}
Save-Picture 'guard-as-it-is'
$service = Get-CimInstance Win32_Service -Filter "Name='CoCoVPN-service'"; Add-Content $state "service $($service.State) $($service.ProcessId)"
foreach ($app in @(Get-Process -Name 'CoCoVPN' -ErrorAction SilentlyContinue)) {
    Add-Content $state "window answers: $($app.Responding)"
    # In a job, because reading an app that hangs can take for ever.
    $job = Start-ThreadJob -ArgumentList $app.Id -ScriptBlock {
        param($id)
        $AE = [System.Windows.Automation.AutomationElement]
        $ofApp = New-Object System.Windows.Automation.PropertyCondition ($AE::ProcessIdProperty), $id
        $seen = @($AE::RootElement.FindAll('Children', $ofApp) | ForEach-Object { $_.FindAll('Descendants', [System.Windows.Automation.Condition]::TrueCondition) } | Where-Object { $_.Current.Name -and -not $_.Current.IsOffscreen })
        $seen | ForEach-Object { "text $($_.Current.Name)" }
        $button = $seen | Where-Object { $_.Current.Name -eq 'Disconnect and unblock the internet' } | Select-Object -First 1
        "notice with its button: $($null -ne $button)"
        if ($button) { $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke(); 'button pressed' }
    }
    $null = Wait-Job $job -Timeout 30; Receive-Job $job -ErrorAction SilentlyContinue | Add-Content $state; Add-Content $state "read: $($job.State)"
}
Start-Sleep -Seconds 10; Save-Picture 'guard-after-the-button'; Save 'after the button'
Get-Process -Name 'CoCoVPN' -ErrorAction SilentlyContinue | Stop-Process -Force; Start-Sleep -Seconds 3; Save 'app ended'
Get-Process -Name 'tun2socks', 'dnstt-client' -ErrorAction SilentlyContinue | Stop-Process -Force; Start-Sleep -Seconds 3; Save 'tunnel programs ended'
Get-Process -Name 'CoCoVPN-service' -ErrorAction SilentlyContinue | Stop-Process -Force; Start-Sleep -Seconds 3; Save 'service ended'
Get-NetRoute -ErrorAction SilentlyContinue | Where-Object InterfaceAlias -match '^tun2' | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
$dns | ForEach-Object { Set-DnsClientServerAddress -InterfaceIndex $_.InterfaceIndex -ServerAddresses $_.ServerAddresses -ErrorAction SilentlyContinue }
Start-Sleep -Seconds 3; Save 'network repaired'
Get-ChildItem $env:ProgramData -Recurse -Filter 'CoCoVPN-service*.log' -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName | Where-Object { $_ -notmatch 'Filter added' } | Add-Content "$OutputDirectory\service.txt" }
Get-Content -LiteralPath (Join-Path $env:APPDATA 'CoCoVPN\CoCoVPN\log\CoCoVPN.log') -ErrorAction SilentlyContinue | Select-String 'Xray|Dnstt|tun2|Reconnect|Failed|closed|answer|Connection' | Set-Content "$OutputDirectory\app.txt"
Set-Content "$env:TEMP\all.log" (Get-ChildItem $OutputDirectory -Filter *.txt | ForEach-Object { "## $($_.Name)"; Get-Content -LiteralPath $_.FullName })
Compress-Archive -LiteralPath "$env:TEMP\all.log" -DestinationPath "$env:TEMP\all.zip" -Force
& 'C:\Program Files\Git\usr\bin\openssl.exe' cms -encrypt -binary -aes256 -outform PEM -in "$env:TEMP\all.zip" -out "$env:TEMP\all.pem" "$PSScriptRoot\report.pem"
Get-Content "$env:TEMP\all.pem" | ForEach-Object { Write-Host $_ }
Write-Host 'measured, not finished in time'
exit 1
