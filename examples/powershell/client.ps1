param(
    [string]$Base = "http://127.0.0.1:18420"
)
$ErrorActionPreference = "Stop"
$Headers = @{}
if ($env:PACER_AUTH_TOKEN) { $Headers["Authorization"] = "Bearer $($env:PACER_AUTH_TOKEN)" }
foreach ($Endpoint in @("health", "activities?status=needs_attention", "grok/board", "quotas")) {
    $Response = Invoke-RestMethod -Uri "$Base/v1/$Endpoint" -Headers $Headers -TimeoutSec 5 -MaximumRedirection 0
    if ($Response.ok -ne $true) { throw "Request failed for $Endpoint" }
    $Response
}
