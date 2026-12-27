param(
    [ValidateSet("x64", "arm64")]
    [string]$Architecture = "x64",
    [string]$Configuration = "release"
)
$ErrorActionPreference = "Stop"
$env:PACER_ARCHITECTURE = $Architecture
. (Join-Path $PSScriptRoot "windows/environment.ps1")
Set-Location $taskRoot
swift --version
if ($LASTEXITCODE -ne 0) { throw "Swift is not available after loading the Windows toolchain environment." }
swift build --build-system native @taskSwiftFlags @taskSwiftTargetFlags -c $Configuration --product pacer-server
if ($LASTEXITCODE -ne 0) { throw "pacer-server build failed." }
$BinDir = swift build --build-system native @taskSwiftFlags @taskSwiftTargetFlags -c $Configuration --product pacer-server --show-bin-path
$Out = Join-Path $taskRoot "output/server/windows-$Architecture"
New-Item -ItemType Directory -Force -Path $Out | Out-Null
Copy-Item (Join-Path $BinDir "pacer-server.exe") (Join-Path $Out "pacer-server.exe") -Force
$Bundle = Join-Path $BinDir "CodexPacerPortable_PacerCore.bundle"
if (Test-Path $Bundle) { Copy-Item $Bundle (Join-Path $Out "CodexPacerPortable_PacerCore.bundle") -Recurse -Force }
$Resources = Join-Path $BinDir "CodexPacerPortable_PacerCore.resources"
if (Test-Path $Resources) { Copy-Item $Resources (Join-Path $Out "CodexPacerPortable_PacerCore.resources") -Recurse -Force }
Get-ChildItem $BinDir -Filter "*.dll" -ErrorAction SilentlyContinue | ForEach-Object {
    Copy-Item $_.FullName (Join-Path $Out $_.Name) -Force
}
$taskSwiftRoot = if ($env:PACER_SWIFT_ROOT) { $env:PACER_SWIFT_ROOT } else { Join-Path $taskRoot "output/toolchains/swift" }
$taskRuntime = Get-ChildItem -LiteralPath (Join-Path $taskSwiftRoot "Runtimes") -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
if ($taskRuntime) {
    Get-ChildItem (Join-Path $taskRuntime.FullName "usr/bin") -Filter "*.dll" -ErrorAction SilentlyContinue | ForEach-Object {
        Copy-Item $_.FullName (Join-Path $Out $_.Name) -Force
    }
}
@"
Windows packages include pacer-server.exe, the PacerCore resource bundle, and Swift runtime DLLs.
Keep those files beside the executable. This daemon does not ship the WPF desktop or installer.
"@ | Set-Content (Join-Path $Out "DLLS.txt")
$hashes = Get-ChildItem $Out -File | Where-Object { $_.Name -ne "SHA256SUMS" } | Sort-Object Name | ForEach-Object {
    $hash = Get-FileHash $_.FullName -Algorithm SHA256
    "$($hash.Hash.ToLower())  $($_.Name)"
}
$hashes | Set-Content (Join-Path $Out "SHA256SUMS")
Write-Output (Join-Path $Out "pacer-server.exe")
