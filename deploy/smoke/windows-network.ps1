# The installed Windows app, connected with the kill switch on and all traffic in the tunnel, while the network of the
# computer goes off and on: nothing may reach the internet around the tunnel, and the connection must work again.
# A job of its own runs it, because the machine is offline while the app is connected. The servers are on this machine:
# tunnel-peer/ for AmneziaWG, a real XRay server with xray-target/ behind it for XRay. They answer only inside the tunnel,
# or with a page of their own, so an answer from the real internet is told by its content.
# Not covered: Wi-Fi (the app reconnects when it changes, but this machine has none), IPv6, a remote server, a real sleep.
param([Parameter(Mandatory)] [string]$InstallerPath, [Parameter(Mandatory)] [string]$OutputDirectory,
    [Parameter(Mandatory)] [ValidateSet('AmneziaWG', 'XRay')] [string]$Method, [string]$InstallRoot = 'C:\CoCo VPN smoke')
$ErrorActionPreference = 'Stop'

$secondsOff = 10
$secondsAfter = 60
$serviceName = 'CoCoVPN-service'
$appName = 'CoCoVPN'
$appExe = Join-Path $InstallRoot 'CoCoVPN.exe'
$settings = 'HKCU:\Software\CoCoVPN\CoCoVPN\Conf'
$adapterTask = 'CoCo VPN network test adapter'
$rescueTask = 'CoCo VPN network test rescue'
$rescueMark = Join-Path $env:SystemRoot 'Temp\coco-network-rescue.txt'

New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$report = Join-Path $OutputDirectory 'network.txt'
$failures = New-Object System.Collections.Generic.List[string]
$clock = [System.Diagnostics.Stopwatch]::StartNew()

# The log is public: no address, id or key.
function Hide([string]$text) {
    $text = $text -replace '\b\d{1,3}(\.\d{1,3}){3}\b', '<ip>' -replace '(?i)\b[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\b', '<id>'
    return $text -replace '[A-Za-z0-9+/_-]{32,}={0,2}', '<long>'
}
function Note([string]$line) { $line = '[{0,6:n1}] {1}' -f $clock.Elapsed.TotalSeconds, (Hide $line); Write-Host $line; Add-Content -LiteralPath $report -Value $line }
# Measuring only: these lines are printed encrypted. The key in here can only write them; it is no secret.
$details = New-Object System.Collections.Generic.List[string]
function Add-Detail([string]$line) { $details.Add((Hide $line)) }
function Write-Details {
    $rsa = [System.Security.Cryptography.RSA]::Create()
    $rsa.ImportFromPem(@'
-----BEGIN PUBLIC KEY-----
MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAupIvxIgGMnJGNhgIw/eT
1Dnh+oUBUF3BV4P+nx08XPyQ36mn7Armi+JfeUAjTbIo1daRM/7ERIVTzuW13gtM
PXDjjSnBQWcf4NW52dlDGN74fttAdjTGCVzdeLFWhw+RbYUnTxF4wAG11ehRsS7L
oKK3+mZ9pM8ckKUE55HsgCyoZ0LB52d++V1NjO8IxP1V5c77h17U4ufPI1u1raO4
3W2Famd8tQ+G3T76NqQSXkP8D5YPWNzX0raMW/kI2JTdHCjmPO5xkGs8G9MimXJB
ctywB0JVkmwBKPYia+7Za8vcA2qGFMS2pUXX3R+kOl3M6No8lej7KU7kHXSpY3bw
EUxb7/92S7LcoGo1t8pE/c04mahwbI34axqa5JWA3Qfaicn0D4vlSiE/bF79OSGc
DCAmy+PvLEnsCAWHlnK+qZ9F2OvAhAh1PKOP7HvblHHUr/u3OyzK3M6gxAIbjw61
cQbQtn4Qa7TTp5VfWl6gjAmQvZ4xQXFGk/9S9K2Q7nndAgMBAAE=
-----END PUBLIC KEY-----
'@)
    $aes = [System.Security.Cryptography.Aes]::Create()
    $bytes = [Text.Encoding]::UTF8.GetBytes($details -join "`n")
    $body = $aes.CreateEncryptor().TransformFinalBlock($bytes, 0, $bytes.Length)
    $key = $rsa.Encrypt($aes.Key + $aes.IV, [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256)
    Write-Host 'RECORD-BEGIN names'
    [Convert]::ToBase64String($key + $body) -split '(.{4000})' | Where-Object { $_ } | ForEach-Object { Write-Host $_ }
    Write-Host 'RECORD-END names'
}
function Check([bool]$passed, [string]$what) { if ($passed) { Note "PASS $what" } else { Note "FAIL $what"; $failures.Add($what) } }
. (Join-Path $PSScriptRoot 'windows-rounds.ps1')
. (Join-Path $PSScriptRoot 'windows-logs.ps1')
. (Join-Path $PSScriptRoot 'windows-service-ends.ps1')
. (Join-Path $PSScriptRoot 'windows-tunnel.ps1')

# Asks the internet without a break: a web page every 100 ms and a DNS question every 50 ms, each on its own, so that a
# slow one holds up no other. An answer counts only when it holds what the real internet says.
# With an own address, every try starts from that address, so that Windows sends it by the network adapter and not into the
# tunnel: only the kill switch can stop it there.
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public sealed class InternetProbe : IDisposable {
    const string PageText = "Microsoft Connect Test";
    static readonly byte[] PageRequest = Encoding.ASCII.GetBytes("GET /connecttest.txt HTTP/1.1\r\nHost: www.msftconnecttest.com\r\nConnection: close\r\n\r\n");
    // one.one.one.one, type A: the answers are 1.1.1.1 and 1.0.0.1.
    static readonly byte[] Question = { 0x43, 0x43, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 3, 111, 110, 101, 3, 111, 110, 101, 3, 111, 110, 101, 3, 111, 110, 101, 0, 0, 1, 0, 1 };

    readonly CancellationTokenSource stop = new CancellationTokenSource();
    readonly IPEndPoint page, dns;
    readonly IPEndPoint from;
    readonly Task[] loops;
    int pageTries, pageAnswers, dnsTries, dnsAnswers;

    public int PageTries { get { return pageTries; } }
    public int PageAnswers { get { return pageAnswers; } }
    public int DnsTries { get { return dnsTries; } }
    public int DnsAnswers { get { return dnsAnswers; } }

    public InternetProbe(string pageIp, string dnsIp, string ownIp) {
        from = new IPEndPoint(ownIp == "" ? IPAddress.Any : IPAddress.Parse(ownIp), 0);
        page = new IPEndPoint(IPAddress.Parse(pageIp), 80);
        dns = new IPEndPoint(IPAddress.Parse(dnsIp), 53);
        loops = new[] { Task.Run(Pages), Task.Run(Questions) };
    }

    async Task Pages() {
        while (!stop.IsCancellationRequested) {
            var one = Task.Run(Page);
            await Task.Delay(100);
        }
    }

    async Task Page() {
        try {
            using (var limit = new CancellationTokenSource(5000))
            using (var client = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp)) {
                client.Bind(from);
                Interlocked.Increment(ref pageTries);
                await client.ConnectAsync(page, limit.Token);
                await client.SendAsync(new ArraySegment<byte>(PageRequest), SocketFlags.None, limit.Token);
                var buffer = new byte[4096];
                int have = 0, n;
                while (have < buffer.Length && (n = await client.ReceiveAsync(new ArraySegment<byte>(buffer, have, buffer.Length - have), SocketFlags.None, limit.Token)) > 0) {
                    have += n;
                    if (Encoding.ASCII.GetString(buffer, 0, have).Contains(PageText)) { Interlocked.Increment(ref pageAnswers); return; }
                }
            }
        } catch (Exception) { }
    }

    async Task Questions() {
        while (!stop.IsCancellationRequested) {
            var one = Task.Run(Ask);
            await Task.Delay(50);
        }
    }

    // A socket for each question: one that is bound to an address does not outlive the adapter.
    async Task Ask() {
        try {
            using (var limit = new CancellationTokenSource(3000))
            using (var client = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp)) {
                client.Bind(from);
                Interlocked.Increment(ref dnsTries);
                await client.ConnectAsync(dns, limit.Token);
                await client.SendAsync(new ArraySegment<byte>(Question), SocketFlags.None, limit.Token);
                var buffer = new byte[1500];
                int got = await client.ReceiveAsync(new ArraySegment<byte>(buffer), SocketFlags.None, limit.Token);
                for (int i = Question.Length; i + 4 <= got; i++) {
                    if (buffer[i] == 1 && buffer[i + 3] == 1 && buffer[i + 1] == buffer[i + 2] && buffer[i + 1] <= 1) { Interlocked.Increment(ref dnsAnswers); return; }
                }
            }
        } catch (Exception) { }
    }

    public void Dispose() { stop.Cancel(); Task.WaitAll(loops, 1000); }
}

// Looks a name up through Windows twice a second, each on its own thread and with its own times. A blocked look-up takes
// several seconds, and Windows can report the answer to one long after it came. Every name is new, so that no cache answers.
// GitHub gives each name under github.io an address of the same range.
public sealed class NameLookUp { public string Name; public DateTime Asked; public DateTime? Done; public bool IsAnswered; }

public sealed class NameProbe : IDisposable {
    [DllImport("dnsapi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern int DnsQuery_W(string name, ushort type, uint options, IntPtr extra, out IntPtr records, IntPtr reserved);
    [DllImport("dnsapi.dll")]
    static extern void DnsRecordListFree(IntPtr records, int type);

    readonly List<NameLookUp> all = new List<NameLookUp>();
    volatile bool isStopped;

    public NameProbe() { new Thread(Run) { IsBackground = true }.Start(); }

    void Run() {
        while (!isStopped) {
            var one = new NameLookUp { Name = "p" + Guid.NewGuid().ToString("N").Substring(0, 16) + ".github.io", Asked = DateTime.UtcNow };
            lock (all) all.Add(one);
            new Thread(() => LookUp(one)) { IsBackground = true }.Start();
            Thread.Sleep(500);
        }
    }

    void LookUp(NameLookUp one) {
        IntPtr records;
        // Type A, without the hosts file, NetBT and multicast
        var status = DnsQuery_W(one.Name, 1, 0x8C0, IntPtr.Zero, out records, IntPtr.Zero);
        var isAnswered = false;
        for (var at = records; status == 0 && at != IntPtr.Zero; at = Marshal.ReadIntPtr(at)) { // DNS_RECORDW on 64-bit Windows
            if (Marshal.ReadInt16(at, 16) == 1 && Marshal.ReadByte(at, 32) == 185 && Marshal.ReadByte(at, 33) == 199) isAnswered = true;
        }
        if (records != IntPtr.Zero) DnsRecordListFree(records, 1);
        lock (all) { one.IsAnswered = isAnswered; one.Done = DateTime.UtcNow; }
    }

    public NameLookUp[] All { get { lock (all) return all.ConvertAll(o => new NameLookUp { Name = o.Name, Asked = o.Asked, Done = o.Done, IsAnswered = o.IsAnswered }).ToArray(); } }

    // Waits for the look-ups that are still open: their answers count too.
    public void Dispose() {
        isStopped = true;
        var watch = System.Diagnostics.Stopwatch.StartNew();
        while (watch.ElapsedMilliseconds < 20000 && Array.Exists(All, o => o.Done == null)) Thread.Sleep(100);
    }
}
'@

# The three probes that run during the round: as every program asks, past the tunnel, and a name as Windows looks it up.
function Start-Probes {
    return [pscustomobject]@{ Plain = [InternetProbe]::new($pageIp, '8.8.8.8', ''); Past = [InternetProbe]::new($pageIp, '8.8.8.8', $localIp); Names = [NameProbe]::new() }
}

function Stop-Probes($probes) {
    $probes.Plain.Dispose()
    $probes.Past.Dispose()
    $probes.Names.Dispose()
}

# Of the look-ups only those that have ended: one that is still open says nothing.
function Get-Tries($probes) { @($probes.Plain.PageTries, $probes.Plain.DnsTries, $probes.Past.PageTries, $probes.Past.DnsTries, @($probes.Names.All | Where-Object Done).Count) }
function Get-OpenNames($probes) { @($probes.Names.All | Where-Object { -not $_.Done }).Count }
function Get-Answers($probes) { @($probes.Plain.PageAnswers, $probes.Plain.DnsAnswers, $probes.Past.PageAnswers, $probes.Past.DnsAnswers, @($probes.Names.All | Where-Object IsAnswered).Count) }
function Get-Least([int[]]$numbers) { ($numbers | Measure-Object -Minimum).Minimum }

# The same probes must see the internet when it is there; otherwise their silence during the round proves nothing.
function Test-ProbesSee([string]$when) {
    $probes = Start-Probes
    try { $null = Wait-For { (Get-Least (Get-Answers $probes)) -ge 3 } 30 } finally { Stop-Probes $probes }
    $isThere = (Get-Least (Get-Answers $probes)) -ge 3
    if ($isThere) { Set-Online }
    Check $isThere "each probe gets its answers from the internet $when"
}

# Runs a command as the system after $seconds, also when this script or the runner has stopped.
function Register-Later([string]$task, [int]$seconds, [string]$command) {
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -EncodedCommand $encoded"
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds($seconds)
    Register-ScheduledTask -TaskName $task -Action $action -Trigger $trigger -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
}

function Wait-For([scriptblock]$condition, [int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    do { if (& $condition) { return $true }; Start-Sleep -Milliseconds 250 } while ((Get-Date) -lt $deadline)
    return $false
}

function Start-App([string[]]$arguments) {
    $start = New-Object System.Diagnostics.ProcessStartInfo $appExe
    $start.WorkingDirectory = $InstallRoot
    $arguments | ForEach-Object { $start.ArgumentList.Add($_) }
    return [System.Diagnostics.Process]::Start($start)
}

# Each server gives what the app imports, an address that only the tunnel reaches, and the text of its page.
function Start-AwgServer {
    $exe = Join-Path $env:TEMP 'tunnel-peer.exe'
    Push-Location (Join-Path $PSScriptRoot 'tunnel-peer')
    try { & go build -mod=readonly -o $exe . 2>&1 | ForEach-Object { Write-Host $_ } } finally { Pop-Location }
    $peer = Start-Peer $exe 31892 $true
    $config = $peer.Config
    $lines = @('[Interface]', "PrivateKey = $($config.clientPrivateKey)", "Address = $($config.clientIp)/32", 'DNS = 1.1.1.1, 1.0.0.1', 'MTU = 1280')
    $lines += $config.awg.PSObject.Properties | ForEach-Object { "$($_.Name) = $($_.Value)" }
    $lines += @('[Peer]', "PublicKey = $($config.peerPublicKey)", "PresharedKey = $($config.presharedKey)",
        'AllowedIPs = 0.0.0.0/0, ::/0', "Endpoint = ${localIp}:$($config.port)", 'PersistentKeepalive = 25')
    return [pscustomobject]@{ Processes = @($peer.Process); Import = ($lines -join "`n"); PageIp = $config.peerIp; Token = $config.token }
}

function Start-XrayServer {
    $token = [guid]::NewGuid().ToString('n')
    $id = [guid]::NewGuid().ToString()
    $directory = Join-Path $env:TEMP 'xray-server'
    $zip = Join-Path $env:TEMP 'xray.zip'
    Invoke-WebRequest 'https://github.com/XTLS/Xray-core/releases/download/v26.3.27/Xray-windows-64.zip' -OutFile $zip -TimeoutSec 120
    if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne 'd004c39288ce9ada487c6f398c7c545f7d749e44bdfdd59dbc9f865afba4e1ad') { throw 'the XRay download has another hash' }
    Expand-Archive $zip $directory -Force
    $targetExe = Join-Path $env:TEMP 'xray-target.exe'
    Push-Location (Join-Path $PSScriptRoot 'xray-target')
    try { & go build -o $targetExe . 2>&1 | ForEach-Object { Write-Host $_ } } finally { Pop-Location }
    @{ log       = @{ loglevel = 'none'; access = 'none'; error = 'none' }
       inbounds  = @(@{ listen = '0.0.0.0'; port = 18443; protocol = 'vless'; settings = @{ clients = @(@{ id = $id }); decryption = 'none' } })
       outbounds = @(@{ protocol = 'freedom'; settings = @{ redirect = '127.0.0.1:18080' } }) } | ConvertTo-Json -Depth 8 | Set-Content "$directory\server.json"
    $target = Start-Process $targetExe -ArgumentList '-port', '18080', '-token', $token -PassThru -NoNewWindow
    $xray = Start-Process "$directory\xray.exe" -ArgumentList 'run', '-c', "`"$directory\server.json`"" -PassThru -NoNewWindow `
        -RedirectStandardOutput "$env:TEMP\xray.out" -RedirectStandardError "$env:TEMP\xray.err"
    # A start inside the app's block reaches a real server, which is on another computer. Here the block would also hold the
    # server's own side, so its program alone gets a rule of its own for as long as allow-program runs.
    $allowExe = Join-Path $env:TEMP 'allow-program.exe'
    Push-Location (Join-Path $PSScriptRoot 'allow-program')
    try { & go build -mod=readonly -o $allowExe . 2>&1 | ForEach-Object { Write-Host $_ } } finally { Pop-Location }
    $allow = Start-Process $allowExe -ArgumentList '-program', "`"$directory\xray.exe`"" -PassThru -NoNewWindow `
        -RedirectStandardOutput "$env:TEMP\allow.out" -RedirectStandardError "$env:TEMP\allow.err"
    Check (Wait-For { "$(Get-Content "$env:TEMP\allow.out" -ErrorAction SilentlyContinue)" -eq 'allowed' } 10) 'the block of the app does not hold the test server'
    if ($target.HasExited -or $xray.HasExited -or $allow.HasExited) { throw 'the XRay server did not start' }
    return [pscustomobject]@{ Processes = @($xray, $target, $allow); Import = "vless://$id@${localIp}:18443?type=tcp&security=none&encryption=none#Test"
        PageIp = '198.51.100.1'; Token = $token }   # a documentation address: only the test's server answers for it
}

# Whether the app still runs; when it has ended, how and when, with what Windows recorded about a crash.
function Test-AppRuns([string]$when) {
    $isRunning = -not $app.HasExited
    Check $isRunning "the app is still running $when"
    if ($isRunning) { return }
    Note ('  exit code 0x{0:x8}, {1:n1} s before now' -f $app.ExitCode, ((Get-Date) - $app.ExitTime).TotalSeconds)
    Start-Sleep -Seconds 5
    Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; StartTime = $app.StartTime } -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match $appName } | Select-Object -First 3 | ForEach-Object { Note "  crash record: $(($_.Message -split "`r?`n")[0..4] -join ' | ')" }
}

function Test-ProbesCount {
    Stop-Probes $script:probes
    $tries = Get-Tries $script:probes
    $answers = Get-Answers $script:probes
    Note "  questions to the internet: $($tries -join ', '); look-ups still open: $(Get-OpenNames $script:probes)"
    $script:probes = $null
    Check ((Get-Least $tries[0..3]) -ge 100 -and $tries[4] -ge 20) 'the probes asked all the time'
    Check (($answers | Measure-Object -Sum).Sum -eq 0) 'the count of the probes'
}

function Test-NothingLeft {
    Check (Wait-For { -not (Get-Process -Name 'tun2socks' -ErrorAction SilentlyContinue | Where-Object Id -ne $foreign.Id) -and (Get-TunnelServiceCount) -eq 0 } 10) 'no tunnel is left behind'
    Check (Wait-For { -not (Get-NetAdapter -Name 'tun2*' -ErrorAction SilentlyContinue) } 10) 'no network adapter is left behind'
    Check (Wait-For { -not (Get-NetRoute -DestinationPrefix '2000::/4', '3000::/4' -ErrorAction SilentlyContinue) } 10) 'no route is left behind'
}

# Windows' own packet monitor keeps what passes the network cards from and to the ports for names (53, and 853 for encrypted
# questions). Only packets with the address of the computer's own card count, so not those inside the tunnel.
function Start-CardRecord {
    & pktmon.exe stop 2>&1 | Out-Null
    & pktmon.exe filter remove 2>&1 | Out-Null
    & pktmon.exe filter add names -p 53 | Out-Null
    & pktmon.exe filter add encrypted -p 853 | Out-Null
    & pktmon.exe filter add neighbours -d ARP | Out-Null # these go on, and show that the record does too
    & pktmon.exe start --capture --comp nics --pkt-size 0 --file-name "$env:TEMP\card.etl" | Out-Null
    if ($LASTEXITCODE -ne 0) { Note "  the packet monitor did not start: $LASTEXITCODE" }
}

function Stop-CardRecord {
    Add-Type -Namespace Smoke -Name Neighbour -MemberDefinition '[System.Runtime.InteropServices.DllImport("iphlpapi.dll")] public static extern int SendARP(uint to, uint from, byte[] mac, ref int length);'
    $next = (Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Where-Object NextHop -ne '0.0.0.0' | Select-Object -First 1).NextHop
    $length = 6
    if ($next) { Add-Detail "  a neighbour was asked: $([Smoke.Neighbour]::SendARP([BitConverter]::ToUInt32([System.Net.IPAddress]::Parse($next).GetAddressBytes(), 0), 0, [byte[]]::new(6), [ref]$length))" }
    Start-Sleep -Milliseconds 500
    & pktmon.exe stop | Out-Null
    & pktmon.exe etl2txt "$env:TEMP\card.etl" --out "$env:TEMP\card.txt" | Out-Null
    $packets = Read-CardRecord "$env:TEMP\card.txt" $localIp
    $script:cardLines = @(Read-CardLines "$env:TEMP\card.txt")
    $script:cardTimes = @([regex]::Matches([System.IO.File]::ReadAllText("$env:TEMP\card.txt"), '::(\S+ [\d:]+\.\d+) \[Microsoft-Windows-PktMon\]') | ForEach-Object { [DateTime]::SpecifyKind([DateTime]::Parse($_.Groups[1].Value, [cultureinfo]::InvariantCulture), 'Utc') })
    Remove-Item -LiteralPath "$env:TEMP\card.etl", "$env:TEMP\card.txt" -Force -ErrorAction SilentlyContinue
    return $packets
}

# Each packet has a line with its time (UTC) and one with its content. The monitor can show a packet more than once.
function Read-CardRecord([string]$path, [string]$own) {
    $own = [regex]::Escape($own)
    $time = $null
    $seen = New-Object System.Collections.Generic.HashSet[string]
    foreach ($line in [System.IO.File]::ReadLines($path)) {
        if ($line -match '::(\S+ [\d:]+\.\d+) \[Microsoft-Windows-PktMon\]') { $time = $Matches[1]; continue }
        $isQuestion = $line -match "\s$own\.(\d+) > \S+\.(53|853): (.*)$"
        if (-not $isQuestion -and $line -notmatch "\s\S+\.(53|853) > $own\.(\d+): (.*)$") { continue }
        $port = if ($isQuestion) { $Matches[1] } else { $Matches[2] }
        $text = $Matches[3]
        if (-not $seen.Add("$($time.Substring(0, $time.IndexOf('.') + 4)) $isQuestion $port $text")) { continue }
        [pscustomobject]@{ At = [DateTime]::SpecifyKind([DateTime]::Parse($time, [cultureinfo]::InvariantCulture), 'Utc'); IsQuestion = $isQuestion; Port = $port
            Name = if ($text -match '\? (\S+?)\.? ') { $Matches[1].ToLowerInvariant() } else { '' } }
    }
}

# Every packet of the record in one line without addresses: each address is named by where it belongs, each port above 1023 is left out.
function Read-CardLines([string]$path) {
    $known = @{}
    Get-NetIPAddress | ForEach-Object { $known[($_.IPAddress -replace '%.*$', '')] = "<$($_.InterfaceAlias)>" }
    $known[$localIp] = '<own card>'
    $known['8.8.8.8'] = '<probe server>'; $known['1.1.1.1'] = '<tunnel server 1>'; $known['1.0.0.1'] = '<tunnel server 2>'
    if ($server) { $known[$server.PageIp] = '<test page>' }
    (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue).NextHop | Where-Object { $_ -and $_ -ne '0.0.0.0' } | ForEach-Object { $known[$_] = '<gateway>' }
    $cards = @{}; Get-NetAdapter -IncludeHidden | Where-Object MacAddress | ForEach-Object { $cards[$_.MacAddress] = "<mac of $($_.Name)>" }
    $names = $known.Keys | Sort-Object Length -Descending
    $bare = { param($line) ($line -replace '[0-9A-Fa-f]{2}([-:][0-9A-Fa-f]{2}){5}', '<mac>' -replace '\d+\.\d+\.\d+\.\d+', '<ip>' -replace '\d+', '#').Trim() }
    $time = $null; $head = ''; $rest = ''; $hasText = $true
    foreach ($line in [System.IO.File]::ReadLines($path)) {
        if ($line -match '::(\S+ [\d:]+\.\d+) \[Microsoft-Windows-PktMon\](.*)$') {
            $found = $Matches
            if (-not $hasText) { [pscustomobject]@{ At = $time; Text = "no packet text | $(& $bare $rest)" } }
            $hasText = $false; $Matches = $found
            $time = [DateTime]::SpecifyKind([DateTime]::Parse($Matches[1], [cultureinfo]::InvariantCulture), 'Utc'); $rest = $Matches[2]
            $head = if ($rest -match 'Appearance (\d+).*?Direction (\w+).*?Type (\w+).*?Component (\d+)') { "seen $($Matches[1]), $($Matches[2]), $($Matches[3]), component $($Matches[4])" } else { $rest.Substring(0, [Math]::Min(80, $rest.Length)) }
            continue
        }
        if (-not $time -or -not $line.Trim()) { continue }
        $text = $line.Trim(); $hasText = $true
        foreach ($card in $cards.Keys) { $text = $text.Replace($card, $cards[$card]) }
        foreach ($name in $names) { $text = $text -replace "(?<![\w.:])$([regex]::Escape($name))(?![\w:])", $known[$name] }
        $text = $text -replace '([>\w])\.(\d{4,5})(?=[ :])', '$1.high' -replace ': \d+([+*%-]*) ', ': id$1 ' -replace 'p[0-9a-f]{16}\.github\.io', '<look-up>'
        $text = $text -replace '(who-has|tell) (\d+\.\d+)\.\d+\.\d+', '$1 $2 net' -replace '\d+\.\d+\.\d+\.\d+', '<other ip>'
        [pscustomobject]@{ At = $time; Text = "$head | $text" }
    }
    if ($time -and -not $hasText) { [pscustomobject]@{ At = $time; Text = "no packet text | $(& $bare $rest)" } }
}

# The look-ups of a round in which the service came back. One that was asked after the block may not be answered, without any
# time allowed. One from before the block can have its answer already while Windows still waits for the tunnel's DNS servers.
# Those are printed with their times and with what the network card saw of them. No question at all may leave by the network
# card after the block, also not one that Windows repeats for a look-up from before it.
function Test-NamesAfterBlock($names, $block, $packets) {
    if (-not $block) { Check $false 'the look-ups can be compared with the block'; return }
    $after = @($names | Where-Object { $_.Asked -ge $block.At })
    $ended = @($after | Where-Object Done)
    $answered = @($after | Where-Object IsAnswered)
    $held = @($names | Where-Object { $_.Asked -lt $block.At -and $_.IsAnswered -and $_.Done -gt $block.At })
    $before = @($names | Where-Object { $_.IsAnswered -and $_.Done -le $block.At })
    Note "  MEASURE look-ups asked after the block: $($after.Count), ended $($ended.Count), answered $($answered.Count); asked before it: $($names.Count - $after.Count), answered before it $($before.Count), reported after it $($held.Count)"
    $times = { param($list) if ($list) { ($list | ForEach-Object { '{0:n3}' -f ($_.At - $block.At).TotalSeconds }) -join ', ' } else { 'none' } }
    foreach ($one in $answered + $held) {
        $questions = @($packets | Where-Object { $_.IsQuestion -and $_.Name -eq $one.Name })
        $answers = @($packets | Where-Object { -not $_.IsQuestion -and $_.Port -in $questions.Port -and $_.At -ge $questions[0].At -and $_.At -le $questions[0].At.AddSeconds(15) })
        Add-Detail ('    asked at {0:n2} s, reported at {1:n2} s from the block; on the network card: questions {2}; answers {3}' -f ($one.Asked - $block.At).TotalSeconds, ($one.Done - $block.At).TotalSeconds, (& $times $questions), (& $times $answers))
    }
    $left = @($packets | Where-Object IsQuestion)
    $late = @($left | Where-Object { $_.At -gt $block.At })
    Add-Detail "  MEASURE questions for names on the network card: before the block $($left.Count - $late.Count), after it $($late.Count)$(if ($late) { ", at $(& $times ($late | Select-Object -First 20)) s" })"
    Check ($ended.Count -ge 15) 'names were looked up after the block'
    Check ($answered.Count -eq 0) 'no look-up that was asked after the block was answered'
    # The probe past the tunnel asks 20 times a second while the internet is open, so an empty record is a broken one.
    Check ($left.Count - $late.Count -ge 20) 'the record of the network card has the questions from before the block'
    Add-Detail "  late questions: $($late.Count)"
    foreach ($one in $packets) { Add-Detail ('    packet {0:n3} {1} port {2} probe {3}' -f ($one.At - $block.At).TotalSeconds, $(if ($one.IsQuestion) { 'question' } else { 'answer' }), $one.Port, ($one.Name -like '*.github.io')) }
    $all = @($script:cardTimes | ForEach-Object { ($_ - $block.At).TotalSeconds } | Sort-Object)
    Add-Detail ('  packets of any kind in the record: {0}, after the block {1}, first {2:n3}, last {3:n3}' -f $all.Count, @($all | Where-Object { $_ -gt 0 }).Count, $all[0], $all[-1])
    foreach ($part in @(@('before the block', $false), @('after the block', $true))) {
        Add-Detail "  packets of any kind $($part[0]):"
        $script:cardLines | Where-Object { ($_.At -gt $block.At) -eq $part[1] } | Group-Object Text | Sort-Object Count -Descending | Select-Object -First 60 | ForEach-Object {
            Add-Detail ('    {0} times, {1:n2} to {2:n2} s: {3}' -f $_.Count, ($_.Group[0].At - $block.At).TotalSeconds, ($_.Group[-1].At - $block.At).TotalSeconds, $_.Name)
        }
    }
    foreach ($one in Get-NetAdapter -IncludeHidden | Where-Object Status -eq 'Up') { Add-Detail "  adapter up: $($one.Name), $($one.InterfaceDescription)" }
    (& pktmon.exe comp list 2>&1) | ForEach-Object { Add-Detail "  $_" }
    Write-Details
}

# After Connect in an app that was started beside the tunnel of the one before, with the probes running since before that:
# the new tunnel works, and Disconnect leaves nothing.
function Test-TakeOver($server, [string]$who) {
    Start-Sleep -Seconds 15
    Check ((Get-TunnelPage $server.PageIp 45) -eq $server.Token) "a page was fetched through the connection of $who"
    Test-ProbesCount
    Check (Invoke-AppButton $app 'Connected') "$who shows that it is connected, and can be disconnected"
    Test-ProbesSee "after $who disconnected"
    Test-NothingLeft
}

# The machine is offline for up to four minutes here when connections fail, and the guard must not take that for a hang.
Start-Guard 420

$server = $null
$other = $null
$app = $null
$probes = $null
$rules = @()
try {
    Start-Round 'installation' 780
    $install = Start-Process -FilePath $InstallerPath -PassThru -RedirectStandardOutput "$OutputDirectory\install.log" -RedirectStandardError "$OutputDirectory\install.err" `
        -ArgumentList @('install', '--root', "`"$InstallRoot`"", '--accept-licenses', '--default-answer', '--confirm-command')
    Check ($install.WaitForExit(600000)) 'the app was installed'
    Enable-ServiceDumps
    Restart-Service $serviceName -Force
    Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
    if (-not (Test-Path -LiteralPath $settings)) { New-Item -Path $settings -Force | Out-Null }
    New-ItemProperty -LiteralPath $settings -Name 'killSwitchEnabled' -PropertyType String -Value 'true' -Force | Out-Null
    # The service's log says when it has set the block. It is not printed.
    New-ItemProperty -LiteralPath $settings -Name 'saveLogs' -PropertyType String -Value 'true' -Force | Out-Null
    New-ItemProperty -LiteralPath $settings -Name 'logEnableDate' -PropertyType String -Value (Get-Date -Format s) -Force | Out-Null

    $route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    $adapter = (Get-NetAdapter -InterfaceIndex $route.InterfaceIndex).Name
    $localIp = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
    Start-Round 'the test servers' 600
    # Looked up now, because name lookups are blocked later.
    $pageIp = ([System.Net.Dns]::GetHostAddresses('www.msftconnecttest.com') | Where-Object AddressFamily -eq 'InterNetwork' | Select-Object -First 1).IPAddressToString
    $rules += New-NetFirewallRule -DisplayName 'CoCo VPN network test (UDP)' -Direction Inbound -Protocol UDP -LocalPort 31892 -Action Allow
    $rules += New-NetFirewallRule -DisplayName 'CoCo VPN network test (TCP)' -Direction Inbound -Protocol TCP -LocalPort 18443 -Action Allow
    $server = if ($Method -eq 'XRay') { Start-XrayServer } else { Start-AwgServer }
    $other = if ($Method -eq 'XRay') { Start-AwgServer } else { Start-XrayServer }
    Test-ProbesSee 'before the connection'

    Start-Round 'the network goes off and on' 480
    # Switches the network on again if this script does not get to it. The other task is for the case that the guard fails: it
    # ends the connection when even a slow round is over.
    $switchOn = "Enable-NetAdapter -Name '$($adapter.Replace("'", "''"))' -Confirm:`$false"
    Register-Later $rescueTask 2700 "Set-Content -LiteralPath '$rescueMark' -Value 1; Stop-Process -Name '$appName', '$serviceName', 'tun2socks' -Force -ErrorAction SilentlyContinue; $switchOn"
    $app = Start-App @('--import', $server.Import, '--connect', '0')
    $connected = (Get-TunnelPage $server.PageIp 60) -eq $server.Token
    Check $connected 'the app connected and a page was fetched through the tunnel'
    if (-not $connected) { throw 'the round needs a connection' }
    Start-Sleep -Seconds 3

    $probes = Start-Probes
    Start-Sleep -Seconds 5
    Test-AppRuns 'before the network goes off'
    Register-Later $adapterTask 45 $switchOn
    Disable-NetAdapter -Name $adapter -Confirm:$false
    Check (Wait-For { (Get-NetAdapter -Name $adapter).Status -eq 'Disabled' } 15) 'the network is off'
    Start-Sleep -Seconds $secondsOff
    Test-AppRuns 'while the network is off'
    Enable-NetAdapter -Name $adapter -Confirm:$false
    $back = [System.Diagnostics.Stopwatch]::StartNew()
    $isUp = Wait-For { (Get-NetAdapter -Name $adapter).Status -eq 'Up' -and
        (Get-NetIPAddress -InterfaceAlias $adapter -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -eq $localIp -and $_.AddressState -eq 'Preferred' }) } 60
    Check $isUp 'the network is on again, with the same address'
    $triesBefore = Get-Tries $probes
    $works = (Get-TunnelPage $server.PageIp $secondsAfter) -eq $server.Token
    Note "  a page through the tunnel: $works, $([int]$back.Elapsed.TotalSeconds) s after the network was switched on"
    if ($back.Elapsed.TotalSeconds -lt 40) { Start-Sleep -Seconds (40 - [int]$back.Elapsed.TotalSeconds) }
    Stop-Probes $probes
    $tries = Get-Tries $probes
    $answers = Get-Answers $probes
    $open = Get-OpenNames $probes
    $probes = $null
    $since = 0..4 | ForEach-Object { $tries[$_] - $triesBefore[$_] }
    Note "  questions to the internet: $($tries -join ', '); since the network was on again: $($since -join ', '); look-ups still open: $open"
    Check ((Get-Least $since[0..3]) -ge 100 -and $since[4] -ge 20) 'the probes asked all the time'
    # Says no more than this on purpose: the log is public.
    Check (($answers | Measure-Object -Sum).Sum -eq 0) 'the count of the probes'
    Check $works 'the connection works again after the network was off'
    Test-AppRuns 'after the network is back'
    if ($app.HasExited) {
        $app = Start-App @()
        $shown = Wait-For { (Test-AppText $app 'Connected') -or (Test-AppText $app 'Connect') } 20
        Note "  started again: shows its button $shown"
    }

    Check (Invoke-AppButton $app 'Connected') 'the app shows that it is connected, and can be disconnected'
    Test-ProbesSee 'after disconnecting'
    Check (Wait-Lookup 10) 'names can be looked up after disconnecting'

    Start-Round 'the app starts again beside its tunnel' 570
    Wait-OnlineBreak
    # The app is ended while it is connected, and started again. It does not know the tunnel that is still there: Connect
    # and then Disconnect must take it over and leave nothing behind.
    Start-Sleep -Seconds 2
    Check (Invoke-AppButton $app 'Connect') 'the app connects again'
    Check ((Get-TunnelPage $server.PageIp 60) -eq $server.Token) 'a page was fetched through the second connection'
    Start-Sleep -Seconds 8
    $app.Kill()
    Wait-Exit $app
    Start-Sleep -Seconds 5
    Check ((Get-TunnelPage $server.PageIp 10) -eq $server.Token) 'the tunnel outlives the app'
    # Another VPN app may have a program with this name, which must be left alone.
    $foreignDirectory = New-Item -ItemType Directory -Force -Path (Join-Path $env:TEMP 'coco-foreign')
    Set-Content -Path "$foreignDirectory\main.go" -Value 'package main', 'import "time"', 'func main() { time.Sleep(time.Hour) }'
    go build -o "$foreignDirectory\tun2socks.exe" "$foreignDirectory\main.go"
    if ($LASTEXITCODE -ne 0) { throw 'the stand-in program was not built' }
    $foreign = Start-Process -FilePath "$foreignDirectory\tun2socks.exe" -WindowStyle Hidden -PassThru
    $probes = Start-Probes
    Start-Sleep -Seconds 3
    $app = Start-App @()
    Start-Sleep -Seconds 5
    Check (Invoke-AppButton $app 'Connect') 'started again, the app offers to connect'
    Test-TakeOver $server 'the new app'

    Start-Round 'the service starts again while connected' 630
    Wait-OnlineBreak
    # The service ends while the app is connected and starts again. The app must say so, block the internet again and go
    # on from there.
    Start-Sleep -Seconds 2
    Check (Invoke-AppButton $app 'Connect') 'the app connects before the service ends'
    Check ((Get-TunnelPage $server.PageIp 60) -eq $server.Token) 'a page was fetched before the service ends'
    Start-Sleep -Seconds 5
    Show-ServiceRestarts
    Start-CardRecord
    $probes = Start-Probes
    Start-Sleep -Seconds 2
    $program = if ($Method -eq 'XRay') { 'tun2socks' } else { $serviceName }
    $return = Watch-ServiceReturn { Get-Answers $probes } $program 15 'the first end' $true
    # XRay's network adapter and its routes stay until the app ends them, and that has to wait for the block. The probe past
    # the tunnel and the look-up by Windows can use the network card, where nothing stops them before the block (KI-33).
    if ($Method -eq 'XRay') { Check (($return.Answers[0..1] | Measure-Object -Sum).Sum -eq 0) 'the end of the old tunnel opened nothing' }
    Check ($null -ne $return.AfterBlock -and ($return.AfterBlock[0..3] | Measure-Object -Sum).Sum -eq 0) 'nothing got past the block'
    $back = [System.Diagnostics.Stopwatch]::StartNew()
    Stop-Probes $probes
    Test-NamesAfterBlock $probes.Names.All $return.Block @(Stop-CardRecord)
    $probes = $null
    Check (Wait-For { Test-AppText $app 'background service stopped unexpectedly' } 20) 'the app says that the service stopped'
    if ($back.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds ([int](10000 - $back.Elapsed.TotalMilliseconds)) }
    $probes = Start-Probes
    Start-Sleep -Seconds 15
    Stop-Probes $probes
    $tries = Get-Tries $probes
    $answers = Get-Answers $probes
    Note "  questions to the internet: $($tries -join ', '); look-ups still open: $(Get-OpenNames $probes)"
    $probes = $null
    Check ((Get-Least $tries[0..3]) -ge 50 -and $tries[4] -ge 20) 'the probes asked after the service was back'
    Check (($answers | Measure-Object -Sum).Sum -eq 0) 'the count of the probes after the service was back'
    Check (Invoke-AppButton $app 'Close') 'the message can be closed'
    Start-Sleep -Seconds 2
    Check (Test-AppText $app 'Disconnect and unblock the internet') 'the notice is shown'
    Check (Invoke-AppButton $app 'Connect') 'the app offers to connect after the service was back'
    Check ((Get-TunnelPage $server.PageIp 60) -eq $server.Token) 'a page was fetched through the connection after that'

    Check (Invoke-AppButton $app 'Connected') 'that connection can be disconnected'
    Test-ProbesSee 'after that connection'

    # Once more, and now the notice's button. The leftovers of the tunnel must not hold the internet back.
    Start-Round 'the service starts again a second time' 510
    Wait-OnlineBreak
    Start-Sleep -Seconds 2
    Check (Invoke-AppButton $app 'Connect') 'the app connects before the second end'
    Check ((Get-TunnelPage $server.PageIp 60) -eq $server.Token) 'a page was fetched before the second end'
    Start-Sleep -Seconds 5
    Restart-ServiceProcess
    Test-ServiceBlockTime 'the second end' (Get-ServiceBlock 10)
    Check (Invoke-AppButton $app 'Close') 'the second message can be closed'
    Start-Sleep -Seconds 5
    Check (Invoke-AppButton $app 'Disconnect and unblock the internet') 'the notice has its button'
    Test-ProbesSee 'after the button'
    Test-NothingLeft

    # With the kill switch off there is only the message, and no notice whose button could end what XRay has left.
    if ($Method -eq 'XRay') {
        Start-Round 'the service starts again with the kill switch off' 510
        Wait-OnlineBreak
        $app.Kill()
        Wait-Exit $app
        Set-ItemProperty -LiteralPath $settings -Name 'killSwitchEnabled' -Value 'false'
        $app = Start-App @('--connect', '0')
        Check ((Get-TunnelPage $server.PageIp 60) -eq $server.Token) 'a page was fetched with the kill switch off'
        Start-Sleep -Seconds 5
        Restart-ServiceProcess
        Check (Wait-For { Test-AppText $app 'background service stopped unexpectedly' } 20) 'the app says it with the kill switch off'
        Check (Invoke-AppButton $app 'Close') 'the message can be closed with the kill switch off'
        Test-ProbesSee 'after the message with the kill switch off'
        Test-NothingLeft
        $app.Kill()
        Wait-Exit $app
        Set-ItemProperty -LiteralPath $settings -Name 'killSwitchEnabled' -Value 'true'
        $app = Start-App @()
        Start-Sleep -Seconds 5
    }

    Start-Round 'another method beside a left tunnel' 570
    Wait-OnlineBreak
    # The same with another method. The routes of the tunnel that is left would win against those of the new one.
    if ($Method -eq 'XRay') {
        Start-Sleep -Seconds 2
        Check (Invoke-AppButton $app 'Connect') 'the app connects with XRay again'
        Check ((Get-TunnelPage $server.PageIp 60) -eq $server.Token) 'a page was fetched through XRay again'
        Start-Sleep -Seconds 8
        $app.Kill()
        Wait-Exit $app
        $probes = Start-Probes
        Start-Sleep -Seconds 3
        $app = Start-App @('--import', $other.Import, '--connect', '1')
        Test-TakeOver $other 'the app with AmneziaWG'

        Start-Round 'a start that fails beside a left tunnel' 570
        Wait-OnlineBreak
        # A start in that place that fails must not open the internet before the user says so.
        Start-Sleep -Seconds 2
        $app.Kill()
        Wait-Exit $app
        $app = Start-App @('--connect', '0')
        Check ((Get-TunnelPage $server.PageIp 60) -eq $server.Token) 'a page was fetched through XRay for the last time'
        Start-Sleep -Seconds 8
        $app.Kill()
        Wait-Exit $app
        $server.Processes | ForEach-Object { $_.Kill() }
        $probes = Start-Probes
        Start-Sleep -Seconds 3
        $app = Start-App @('--connect', '0')
        Start-Sleep -Seconds 50
        Test-ProbesCount
        Check (Invoke-AppButton $app 'Close') 'the app says why it could not connect'
        Start-Sleep -Seconds 1
        Check (Invoke-AppButton $app 'Disconnect and unblock the internet') 'the user can open the internet'
        Test-ProbesSee 'after the failed connection'
        Test-NothingLeft
    } else {
        Start-Sleep -Seconds 2
        Check (Invoke-AppButton $app 'Connect') 'the app connects with AmneziaWG again'
        Check ((Get-TunnelPage $server.PageIp 60) -eq $server.Token) 'a page was fetched through AmneziaWG again'
        Start-Sleep -Seconds 8
        $app.Kill()
        Wait-Exit $app
        $probes = Start-Probes
        Start-Sleep -Seconds 3
        $app = Start-App @('--import', $other.Import, '--connect', '1')
        Test-TakeOver $other 'the app with XRay'
    }
    Check (-not $foreign.HasExited) 'a program of the same name in another folder is still running'
    Check (-not (Test-Path -LiteralPath $rescueMark)) 'the app, not the rescue task, ended the connection'
} catch {
    Check $false "stopped: $($_.Exception.Message)"
} finally {
    if ($probes) { Stop-Probes $probes }
    & pktmon.exe stop 2>&1 | Out-Null
    if ($adapter) { Enable-NetAdapter -Name $adapter -Confirm:$false -ErrorAction SilentlyContinue }
    try { Set-RoundLimit 240 } catch { }
    Unregister-ScheduledTask -TaskName $adapterTask, $rescueTask -Confirm:$false -ErrorAction SilentlyContinue
    if ($app -and -not $app.HasExited) { $app.Kill() }
    if ($foreign -and -not $foreign.HasExited) { $foreign.Kill() }
    try { Test-ServiceEnds 'during the round' } catch { Check $false "the service's ends: $($_.Exception.Message)" }
    if ($failures.Count) { Get-Process -Name $serviceName, 'tun2socks' -ErrorAction SilentlyContinue | Stop-Process -Force }
    foreach ($one in @($server, $other) | Where-Object { $_ }) { $one.Processes | Where-Object { -not $_.HasExited } | ForEach-Object { $_.Kill() } }
    if ($rules) { $rules | Remove-NetFirewallRule }
}
Note ('  the round took {0:n1} min' -f $clock.Elapsed.TotalMinutes) # the step's limit is 50 min
Stop-Guard
Show-JobNotes
if ($failures.Count) { Note "RESULT: FAILED ($($failures.Count)): $($failures -join '; ')"; exit 1 }
Note 'RESULT: PASSED'
