$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Exe = Join-Path $Root "pacer-server.exe"
if (-not (Test-Path $Exe)) { $Exe = "pacer-server.exe" }
Start-Process -FilePath $Exe -ArgumentList "--host","127.0.0.1","--port","18420" -WindowStyle Hidden
Write-Output "Started pacer-server on http://127.0.0.1:18420"
