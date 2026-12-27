param(
    [ValidateSet("x64", "arm64")]
    [string]$Architecture = "x64",
    [string]$Configuration = "release"
)
$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root
swift build -c $Configuration --product pacer-server
$BinDir = swift build -c $Configuration --product pacer-server --show-bin-path
$Out = Join-Path $Root "output/server/windows-$Architecture"
New-Item -ItemType Directory -Force -Path $Out | Out-Null
Copy-Item (Join-Path $BinDir "pacer-server.exe") (Join-Path $Out "pacer-server.exe") -Force
$Bundle = Join-Path $BinDir "CodexPacerPortable_PacerCore.bundle"
if (Test-Path $Bundle) { Copy-Item $Bundle (Join-Path $Out "CodexPacerPortable_PacerCore.bundle") -Recurse -Force }
$Resources = Join-Path $BinDir "CodexPacerPortable_PacerCore.resources"
if (Test-Path $Resources) { Copy-Item $Resources (Join-Path $Out "CodexPacerPortable_PacerCore.resources") -Recurse -Force }
Get-ChildItem $BinDir -Filter "*.dll" | ForEach-Object {
    Copy-Item $_.FullName (Join-Path $Out $_.Name) -Force
}
@"
Windows packages include pacer-server.exe and any Swift runtime DLLs copied from the build directory.
Keep those DLLs beside the executable. This daemon does not ship the WPF desktop or installer.
"@ | Set-Content (Join-Path $Out "DLLS.txt")
$hash = Get-FileHash (Join-Path $Out "pacer-server.exe") -Algorithm SHA256
"$($hash.Hash.ToLower())  pacer-server.exe" | Set-Content (Join-Path $Out "SHA256SUMS")
Write-Output (Join-Path $Out "pacer-server.exe")
