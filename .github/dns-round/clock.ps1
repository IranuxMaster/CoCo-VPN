# How long this machine is offline, by a clock of its own, and what it looks like when it does not come back. It runs beside
# the round and outlives it. Its records are encrypted, because the branch is public.
param([string]$Name, [string]$Directory, [int]$From = 60, [switch]$AfterRestart)
$watch = [Diagnostics.Stopwatch]::StartNew()
$record = "$env:ProgramData\clock-record.txt"
$count = if ($AfterRestart) { 90 } else { 0 }
function Note([string]$text) { Add-Content -LiteralPath $record -Value "$([DateTime]::UtcNow.ToString('HH:mm:ss')) $text" }
# While connected the test's server answers every address, so what counts is the page itself.
function Test-Internet { "$(& curl.exe -s -m 3 --connect-timeout 3 http://www.msftconnecttest.com/connecttest.txt 2>$null)" -match 'Microsoft Connect Test' }
function Test-Url([string]$url) { & curl.exe -s -o NUL -m 3 --connect-timeout 3 $url 2>$null; $LASTEXITCODE -eq 0 }
function Save {
    $from = "$env:TEMP\progress.txt"; $zip = "$env:TEMP\progress.zip"; $to = "$env:TEMP\progress.pem"; $script:count++
    Set-Content $from (@(Get-Content $record) + @(foreach ($file in 'times.txt', 'watchdog.txt') { "## $file"; Get-Content "$Directory\$file" -ErrorAction SilentlyContinue }) +
        @(Get-ChildItem $env:ProgramData -Recurse -Filter 'CoCoVPN-service*.log' -ErrorAction SilentlyContinue | ForEach-Object { '## service'; Get-Content -LiteralPath $_.FullName -Tail 400 }))
    Compress-Archive $from $zip -Force
    & 'C:\Program Files\Git\usr\bin\openssl.exe' cms -encrypt -binary -aes256 -outform PEM -in $zip -out $to "$PSScriptRoot\report.pem"
    $body = @{ message = 'Temporary: times'; branch = 'claude/measure-records'; content = [Convert]::ToBase64String([IO.File]::ReadAllBytes($to)) } | ConvertTo-Json
    for ($i = 0; $i -lt 8; $i++) {
        try { $null = Invoke-RestMethod "https://api.github.com/repos/$env:GITHUB_REPOSITORY/contents/$Name-$count.pem" -Method Put -Headers @{ Authorization = "Bearer $env:REPORT_TOKEN" } -Body $body -ContentType 'application/json' -TimeoutSec 8; return } catch { Start-Sleep -Milliseconds (200 + (Get-Random -Maximum 800)) }
    }
}
function Save-Look([string]$title) {
    Note "== $title"
    Get-NetAdapter -IncludeHidden | Where-Object { $_.Status -ne 'Not Present' -and $_.Name -notlike '*-*-0000' } | ForEach-Object { Note "adapter $($_.ifIndex) $($_.Name) $($_.Status)" }
    Get-NetRoute -AddressFamily IPv4 | Where-Object DestinationPrefix -notmatch '^(127|224|255)' | ForEach-Object { Note "route $($_.DestinationPrefix) $($_.InterfaceAlias) $($_.NextHop) $($_.RouteMetric)" }
    Get-NetIPAddress -AddressFamily IPv4 | ForEach-Object { Note "address $($_.InterfaceAlias) $($_.IPAddress) $($_.AddressState)" }
    Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object ServerAddresses | ForEach-Object { Note "dns $($_.InterfaceAlias) $($_.ServerAddresses -join ',')" }
    & netsh.exe interface ipv4 show interfaces | ForEach-Object { Note "netsh $_" }
    Get-Process | Where-Object { $_.Name -match 'CoCo|tun2|openvpn|dnstt|asker|xray|Runner' } | ForEach-Object { Note "process $($_.Name) $($_.Id) $($_.Responding)" }
    $file = "$env:TEMP\filters.xml"; $null = & netsh.exe wfp show filters file=$file 2>&1
    $titles = @(Get-ChildItem $env:ProgramData -Recurse -Filter 'CoCoVPN-service*.log' -ErrorAction SilentlyContinue | Select-String -Pattern 'Filter added:\s+(.+?) : ' | ForEach-Object { $_.Matches[0].Groups[1].Value } | Sort-Object -Unique)
    $found = @(Select-String -LiteralPath $file -Pattern '<name>([^<]*)</name>' -AllMatches | ForEach-Object { $_.Matches } | ForEach-Object { [Net.WebUtility]::HtmlDecode($_.Groups[1].Value) } | Where-Object { $_ -in $titles })
    Note "CoCo's filters: $($found.Count)"; $found | Group-Object | ForEach-Object { Note "filter $($_.Count) x $($_.Name)" }
    foreach ($url in 'http://1.1.1.1/', 'http://www.msftconnecttest.com/connecttest.txt', 'https://api.github.com/') { Note "$url answered: $(Test-Url $url)" }
}
if ($AfterRestart) {
    Start-Sleep -Seconds 5; Save-Look 'after a restart'
    while ($watch.Elapsed.TotalSeconds -lt 300) { if (Test-Internet) { Save; break }; Start-Sleep -Seconds 2 }
    return
}
Set-Content $record "started $([DateTime]::UtcNow.ToString('HH:mm:ss')), planned: less than 90 s offline at a time"
# One step after another, until one of them brings the internet back.
$routes = @(Get-NetRoute -AddressFamily IPv4 -PolicyStore ActiveStore | Where-Object DestinationPrefix -NotMatch '^(127|224|255)')
$card = (Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1).InterfaceIndex
$steps = @(
    @{ After = $From; What = 'the app and its programs are ended'; Do = { foreach ($name in 'CoCoVPN', 'tun2socks', 'dnstt-client', 'openvpn') { & taskkill.exe /F /IM "$name.exe" 2>&1 | Out-Null } } }
    @{ After = $From + 14; What = 'the service is stopped'; Do = { & sc.exe config CoCoVPN-service start= disabled | Out-Null; & taskkill.exe /F /IM CoCoVPN-service.exe 2>&1 | Out-Null; Set-NetFirewallProfile -All -DefaultOutboundAction Allow } }
    @{ After = $From + 28; What = 'the machine of the test server is stopped'; Do = { & wsl.exe --shutdown 2>&1 | Out-Null } }
    @{ After = $From + 42; What = 'the routes are as before'; Do = {
        $now = @(Get-NetRoute -AddressFamily IPv4 -PolicyStore ActiveStore | Where-Object DestinationPrefix -NotMatch '^(127|224|255)')
        $key = { "$($args[0].DestinationPrefix) $($args[0].ifIndex) $($args[0].NextHop)" }; $before = @($routes | ForEach-Object { & $key $_ }); $after = @($now | ForEach-Object { & $key $_ })
        $now | Where-Object { (& $key $_) -notin $before } | ForEach-Object { Note "route away: $(& $key $_)"; Remove-NetRoute -InputObject $_ -Confirm:$false }
        $routes | Where-Object { (& $key $_) -notin $after } | ForEach-Object { Note "route back: $(& $key $_)"; New-NetRoute -DestinationPrefix $_.DestinationPrefix -InterfaceIndex $_.ifIndex -NextHop $_.NextHop -RouteMetric $_.RouteMetric -PolicyStore ActiveStore | Out-Null } } }
    @{ After = $From + 56; What = "the card has its own DNS servers again"; Do = { Set-DnsClientServerAddress -InterfaceIndex $card -ResetServerAddresses; Clear-DnsClientCache } }
    @{ After = $From + 70; What = 'the card goes off and on'; Do = { Get-NetAdapter -InterfaceIndex $card | Restart-NetAdapter -Confirm:$false } }
    @{ After = $From + 100; What = 'Windows is started again'; Do = {
        $script = "$env:ProgramData\after.ps1"
        Set-Content $script "`$env:GITHUB_REPOSITORY = '$env:GITHUB_REPOSITORY'; `$env:REPORT_TOKEN = '$env:REPORT_TOKEN'; & '$PSCommandPath' -Name '$Name' -Directory '$Directory' -AfterRestart"
        Register-ScheduledTask -TaskName 'clock after restart' -User 'SYSTEM' -RunLevel Highest -Trigger (New-ScheduledTaskTrigger -AtStartup) -Action (New-ScheduledTaskAction -Execute (Get-Process -Id $PID).Path -Argument "-NoProfile -File $script") | Out-Null
        Restart-Computer -Force } }
)
$next = 0; $saved = 0.0; $looked = 0.0
$last = 0.0; $lastTime = [DateTime]::UtcNow; $isOffline = $false
Save
while ($watch.Elapsed.TotalSeconds -lt 1000) {
    $online = Test-Internet
    $now = $watch.Elapsed.TotalSeconds
    if ($online) {
        if ($isOffline) {
            Note "offline from $($lastTime.ToString('HH:mm:ss')) to $([DateTime]::UtcNow.ToString('HH:mm:ss')): $([int]($now - $last)) s"
            Save; $isOffline = $false; $next = 0; $saved = $watch.Elapsed.TotalSeconds; $now = $saved; $lastTime = [DateTime]::UtcNow   # saving takes time too
        } elseif ($now - $saved -gt 40) { Save; $saved = $watch.Elapsed.TotalSeconds; $now = $saved }
        $last = $now; $lastTime = [DateTime]::UtcNow
    } else {
        if ($now - $last -gt 6) { $isOffline = $true }
        if ($now - $last -gt 35 -and $now - $looked -gt 60 -and $next -eq 0) { Save-Look "offline for $([int]($now - $last)) s"; $looked = $watch.Elapsed.TotalSeconds }
        if ($next -lt $steps.Count -and $now - $last -gt $steps[$next].After) {
            Save-Look "offline for $([int]($now - $last)) s, before this step: $($steps[$next].What)"
            try { & $steps[$next].Do } catch { Note "the step failed: $($_.Exception.Message)" }
            Note "done: $($steps[$next].What)"; $next++
        }
    }
    Start-Sleep -Milliseconds 700
}
