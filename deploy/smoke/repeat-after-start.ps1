# For repeat-prepare.ps1: runs when the machine has started again by itself. Sends Windows' own record of that, encrypted.
$status = Get-Content -LiteralPath 'C:\repeat\status.json' -Raw | ConvertFrom-Json
$ids = @{ 'Microsoft-Windows-Kernel-Power' = 41; 'Microsoft-Windows-WER-SystemErrorReporting' = 1001 }
Start-Sleep -Seconds 40 # the second record comes a little later
$text = foreach ($name in $ids.Keys) {
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = $name; Id = $ids[$name] } -MaxEvents 1 -ErrorAction SilentlyContinue | ForEach-Object {
        $values = $_.Properties | Select-Object -First $(if ($_.Id -eq 41) { 5 } else { 1 }) | ForEach-Object { if ($_.Value -is [string]) { $_.Value } else { '{0:x}' -f $_.Value } }
        "$($_.Id) $($_.TimeCreated.ToUniversalTime().ToString('HH:mm:ss')) $($values -join ' ')"
    }
}
$text = "$($text -join '; ')"
$rsa = [System.Security.Cryptography.RSA]::Create()
$rsa.ImportSubjectPublicKeyInfo([Convert]::FromBase64String('MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAv5ZTO/+EAtb0y04ASG17GD3gb+BRPBDqoYW0EA1/5lQDlutvEx8svNz/HBbwByXVYTXGLQfeMFm8HWxG11LRA8+woM0GwExyGhREqrhpVQBAMVOKqkZqVEtzaiPDbGoZ12c8FBQGj2ZdD8dfUNluPdb711PkppVDUFR8sE/W2gA4XFIzzsUV/3U5v0Hvg1exTVwPb+xNG9KTa4J4/qhKeaEVx8I4nVcb+lVluMuyxtNDU+MQ7xwC1EuvVyqVadFFcKZhIFFCimbRPIUAxwPgoSlh+rLL3H43VbCteCwHP+TtfagIDXILiTgHlO4xqA1enNxtPj9ecMMVZVKvnxZbmwIDAQAB'), [ref]0)
$bytes = [Text.Encoding]::ASCII.GetBytes($text.Substring(0, [Math]::Min(185, $text.Length)))
$sent = [Convert]::ToBase64String($rsa.Encrypt($bytes, [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256))
for ($part = 0; $part -lt 3; $part++) {
    $body = @{ state = 'success'; context = "$($status.name) $part"; description = $sent.Substring(115 * $part, [Math]::Min(115, $sent.Length - 115 * $part)) } | ConvertTo-Json
    for ($i = 0; $i -lt 60; $i++) {
        try { $null = Invoke-RestMethod -Method Post -Uri $status.url -Body $body -Headers @{ Authorization = "Bearer $($status.token)"; Accept = 'application/vnd.github+json' } -TimeoutSec 20; break }
        catch { Start-Sleep -Seconds 10 }
    }
}
