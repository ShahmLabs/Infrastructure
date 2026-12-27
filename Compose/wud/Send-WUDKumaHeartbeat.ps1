param(
    [Parameter(Mandatory)]
    [ValidateSet('Daily','Scan')]
    [string]$Job,

    [ValidateSet('up','down')]
    [string]$Status = 'up',

    [string]$Message = 'Job completed'
)

$ErrorActionPreference = 'Stop'
$envFile = 'D:\Docker\Compose\wud\kuma-heartbeats.env'

$key = if ($Job -eq 'Daily') {
    'WUD_DAILY_PUSH_URL'
} else {
    'WUD_SCAN_PUSH_URL'
}

$entry = Get-Content $envFile |
    Where-Object { $_.StartsWith("$key=") } |
    Select-Object -First 1

if (-not $entry) {
    throw "Missing heartbeat URL for $Job."
}

$url = $entry.Substring($entry.IndexOf('=') + 1).Trim()
$separator = if ($url.Contains('?')) { '&' } else { '?' }

$target = $url + $separator +
    'status=' + $Status +
    '&msg=' + [uri]::EscapeDataString($Message)

$result = Invoke-RestMethod `
    -Uri $target `
    -Method Get `
    -TimeoutSec 20

if (-not $result.ok) {
    throw "Kuma rejected the $Job heartbeat."
}

Write-Host "[OK] $Job heartbeat accepted: $Status" -ForegroundColor Green
