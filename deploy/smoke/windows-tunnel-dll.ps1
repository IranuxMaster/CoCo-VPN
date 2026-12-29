# Builds the Windows tunnel's tunnel.dll as recipes/awg-windows does, but without the patches whose names start with one of
# $Without, and puts it into the installed app. Shows what each patch does alone. Runs the patches' own Go tests as well.
param([string[]]$Without = @(), [string]$InstallRoot = 'C:\CoCo VPN smoke')
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$recipe = Join-Path $PSScriptRoot '../../recipes/awg-windows'
$text = Get-Content (Join-Path $recipe 'conanfile.py') -Raw
$version = [regex]::Match($text, 'version = "([\d.]+)"').Groups[1].Value
$hash = [regex]::Match($text, 'sha256="([0-9a-f]{64})"').Groups[1].Value
$work = Join-Path $env:TEMP 'tunnel-build'
if (Test-Path $work) { Remove-Item $work -Recurse -Force }
$null = New-Item -ItemType Directory $work
Invoke-WebRequest "https://github.com/amnezia-vpn/amneziawg-windows/archive/refs/tags/v$version.zip" -OutFile "$work\source.zip" -MaximumRetryCount 3 -RetryIntervalSec 5
if ((Get-FileHash "$work\source.zip" -Algorithm SHA256).Hash -ne $hash) { throw 'the download has another hash' }
Expand-Archive "$work\source.zip" "$work\source"
Push-Location (Get-ChildItem "$work\source" -Directory)[0].FullName
try {
    & go mod vendor
    foreach ($patch in [regex]::Matches((Get-Content (Join-Path $recipe 'conandata.yml') -Raw), 'patches/([\w.-]+\.patch)')) {
        $name = $patch.Groups[1].Value
        if ($Without | Where-Object { $name.StartsWith($_) }) { Write-Host "left out: $name"; continue }
        # A checkout on Windows can have changed the ends of the lines.
        [IO.File]::WriteAllText("$work\$name", [IO.File]::ReadAllText((Join-Path $recipe "patches/$name")).Replace("`r`n", "`n"))
        & git apply --ignore-whitespace "$work\$name"
        Write-Host "applied: $name"
    }
    & go test -mod=vendor -run IsOwnPacket github.com/amnezia-vpn/amneziawg-go/v3/device
    $env:CGO_ENABLED = '1'
    & go build -mod=vendor -buildmode c-shared '-ldflags=-w -s' -trimpath -o "$work\tunnel.dll"
} finally { Pop-Location; $env:CGO_ENABLED = '' }
$installed = @(Get-ChildItem $InstallRoot -Recurse -Filter tunnel.dll)
if ($installed.Count -ne 1) { throw "$($installed.Count) files tunnel.dll in $InstallRoot" }
Copy-Item "$work\tunnel.dll" $installed[0].FullName -Force
Write-Host "PASS tunnel.dll was built and put into the app ($((Get-Item "$work\tunnel.dll").Length) bytes)"
