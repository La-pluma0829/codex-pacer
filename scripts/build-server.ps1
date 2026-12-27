param(
    [ValidateSet("x64", "arm64")]
    [string]$Architecture = "x64",
    [ValidateSet("release", "debug")]
    [string]$Configuration = "release"
)
$ErrorActionPreference = "Stop"
$env:PACER_ARCHITECTURE = $Architecture
. (Join-Path $PSScriptRoot "windows/environment.ps1")
if (!$taskRuntime -or $taskHostArchitecture -ne $Architecture) {
    throw "Run scripts/windows/setup-swift.ps1 on a matching host to install the pinned Swift runtime."
}
Set-Location $taskRoot
swift --version
if ($LASTEXITCODE -ne 0) { throw "Swift is not available after loading the Windows toolchain environment." }
swift build --build-system native @taskSwiftFlags @taskSwiftTargetFlags -c $Configuration --product pacer-server
if ($LASTEXITCODE -ne 0) { throw "pacer-server build failed." }
$BinDir = swift build --build-system native @taskSwiftFlags @taskSwiftTargetFlags -c $Configuration --product pacer-server --show-bin-path
if ($LASTEXITCODE -ne 0) { throw "Cannot locate pacer-server." }
$Out = Join-Path $taskRoot "output/server/windows-$Architecture"
$Stage = "$Out.tmp.$([Guid]::NewGuid())"
New-Item -ItemType Directory -Path $Stage -Force | Out-Null
try {
    Copy-Item -LiteralPath (Join-Path $BinDir "pacer-server.exe") -Destination $Stage
    $bundles = @(Get-ChildItem -LiteralPath $BinDir -Directory | Where-Object {
        $_.Name -in @("CodexPacerPortable_PacerCore.resources", "CodexPacerPortable_PacerCore.bundle")
    })
    if (!$bundles.Count) { throw "Missing PacerCore resources." }
    $bundles | Copy-Item -Destination $Stage -Recurse
    Get-ChildItem -LiteralPath $BinDir -Filter "*.dll" -File |
        Where-Object Name -ne "PacerWindowsBridge.dll" | Copy-Item -Destination $Stage
    Get-ChildItem -LiteralPath (Join-Path $taskRuntime.FullName "usr/bin") -Filter "*.dll" -File |
        Copy-Item -Destination $Stage -Force
    if (!(Test-Path -LiteralPath (Join-Path $Stage "swiftCore.dll"))) { throw "Missing Swift runtime." }
    foreach ($file in @("docs/server-api.md", "openapi.yaml", "LICENSE")) {
        Copy-Item -LiteralPath (Join-Path $taskRoot $file) -Destination $Stage
    }
    $notices = Join-Path $Stage "Licenses"
    Copy-Item -LiteralPath (Join-Path $taskRoot "windows/ThirdParty/Swift") -Destination $notices -Recurse
    Copy-Item -LiteralPath (Join-Path $taskRoot "native/Sources/CZstd/LICENSE") -Destination (Join-Path $notices "Zstd-LICENSE.txt")
    Copy-Item -LiteralPath (Join-Path $taskRoot "native/Sources/CGzip/vendor/LICENSE") -Destination (Join-Path $notices "Zlib-LICENSE.txt")
    Copy-Item -LiteralPath (Join-Path $taskRoot "packaging/windows/start-pacer-server.ps1") -Destination $Stage
    @"
Keep the PacerCore resources and Swift runtime DLLs beside pacer-server.exe.
This daemon does not ship the WPF desktop or installer.
"@ | Set-Content (Join-Path $Stage "DLLS.txt") -Encoding utf8
    $hashes = Get-ChildItem -LiteralPath $Stage -Recurse -File | Sort-Object FullName | ForEach-Object {
        $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $relative = $_.FullName.Substring($Stage.Length + 1).Replace('\', '/')
        "$hash  $relative"
    }
    [IO.File]::WriteAllLines((Join-Path $Stage "SHA256SUMS"), [string[]]$hashes)

    # Avoid nesting resources or shipping stale DLLs on repeated builds.
    if (Test-Path -LiteralPath $Out) { Move-Item -LiteralPath $Out -Destination "$Stage.previous" }
    try { Move-Item -LiteralPath $Stage -Destination $Out }
    catch {
        if (Test-Path -LiteralPath "$Stage.previous") { Move-Item -LiteralPath "$Stage.previous" -Destination $Out }
        throw
    }
    if (Test-Path -LiteralPath "$Stage.previous") { Remove-Item -LiteralPath "$Stage.previous" -Recurse -Force }
} finally {
    if (Test-Path -LiteralPath $Stage) { Remove-Item -LiteralPath $Stage -Recurse -Force }
}
Write-Output (Join-Path $Out "pacer-server.exe")
if ($Architecture -eq "x64") {
    & (Join-Path $taskRoot "packaging/windows/build-launcher.ps1") -Payload $Out -OutputDirectory (Join-Path $taskRoot "output/deliverables/windows-x64")
}
