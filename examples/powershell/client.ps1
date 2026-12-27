param(
    [string]$Base = "http://127.0.0.1:18420"
)
$Headers = @{}
if ($env:PACER_AUTH_TOKEN) { $Headers["Authorization"] = "Bearer $($env:PACER_AUTH_TOKEN)" }
Invoke-RestMethod -Uri "$Base/v1/health" -Headers $Headers
Invoke-RestMethod -Uri "$Base/v1/activities?status=needs_attention" -Headers $Headers
Invoke-RestMethod -Uri "$Base/v1/grok/board" -Headers $Headers
Invoke-RestMethod -Uri "$Base/v1/quotas" -Headers $Headers
