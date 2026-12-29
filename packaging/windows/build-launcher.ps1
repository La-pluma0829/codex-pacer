# Run after staging the standalone Swift server. Build with Windows' inbox .NET
# Framework compiler so the launcher needs neither a .NET SDK nor PowerShell.
param(
    [Parameter(Mandatory)][string]$Payload,
    [Parameter(Mandatory)][string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'
$compiler = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
$name = 'pacer-server-windows-x64.exe'
$work = "$OutputDirectory.tmp.$([Guid]::NewGuid())"
New-Item -ItemType Directory -Path $work -Force | Out-Null
try {
    $archive = Join-Path $work 'payload.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($Payload, $archive, [IO.Compression.CompressionLevel]::Optimal, $false)
    Push-Location -LiteralPath $work
    try {
        & $compiler /nologo /noconfig /target:exe /platform:x64 /optimize+ /warnaserror+ "/out:$name" `
            /reference:System.dll /reference:System.IO.Compression.dll /reference:System.IO.Compression.FileSystem.dll `
            '/resource:payload.zip,Pacer.zip' (Join-Path $PSScriptRoot 'ServerLauncher.cs')
        if ($LASTEXITCODE -ne 0) { throw 'Server launcher compilation failed.' }
    } finally { Pop-Location }
    Remove-Item -LiteralPath $archive
    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $work $name)).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText((Join-Path $work 'SHA256SUMS'), "$hash  $name`n", [Text.Encoding]::ASCII)
    if (Test-Path -LiteralPath $OutputDirectory) { Move-Item -LiteralPath $OutputDirectory -Destination "$work.previous" }
    try { Move-Item -LiteralPath $work -Destination $OutputDirectory }
    catch {
        if (Test-Path -LiteralPath "$work.previous") { Move-Item -LiteralPath "$work.previous" -Destination $OutputDirectory }
        throw
    }
    if (Test-Path -LiteralPath "$work.previous") { Remove-Item -LiteralPath "$work.previous" -Recurse -Force }
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}
Write-Output (Join-Path $OutputDirectory $name)
