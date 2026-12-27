# UnifiedNotificationCallerV1
# PowerShell 7. Alert once when WUD daily guard fails to log a successful scan for 36h.
# Notifications use the existing ServiceAPI watcher relay.
$ErrorActionPreference = 'Stop'
$root = 'D:\Docker\Compose\wud'
$stateDir = Join-Path $root 'State'
$statePath = Join-Path $stateDir 'scan-health.json'
$logPath = Join-Path $root 'Logs\wud-guard.log'
$threshold = [TimeSpan]::FromHours(36)
$now = Get-Date
New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
$state = $null
if (Test-Path $statePath) {
    try { $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -DateKind String } catch { $state=$null }
}
$since = if ($state -and $state.firstSeen) { [datetime]$state.firstSeen } else { $now }
$last = $null
if (Test-Path $logPath) {
    foreach ($line in [IO.File]::ReadLines($logPath)) {
        if ($line -match '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\] Daily WUD scan completed successfully\.') {
            $dt = [datetime]::ParseExact($Matches[1],'yyyy-MM-dd HH:mm:ss',[Globalization.CultureInfo]::InvariantCulture)
            if ($null -eq $last -or $dt -gt $last) { $last = $dt }
        }
    }
}
$baseline = if ($last) { $last } else { $since }
$stale = ($now-$baseline) -ge $threshold
$previous = if ($state) { [string]$state.status } else { 'UNKNOWN' }
$current = if ($stale) { 'STALE' } else { 'HEALTHY' }
# Persist observation independently of delivery. Retry unacknowledged transitions.
$notified = if ($state -and $state.PSObject.Properties['notifiedStatus']) { [string]$state.notifiedStatus } else { $previous }
$newState = @{
    firstSeen = $since.ToString('o')
    status = $current
    checkedAt = $now.ToString('o')
    lastSuccess = if ($last) { $last.ToString('o') } else { $null }
    notifiedStatus = $notified
}
function Save-ScanState {
    $temp = "$statePath.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $newState | ConvertTo-Json | Set-Content -LiteralPath $temp -Encoding utf8
        if ([IO.File]::Exists($statePath)) {
            $old = "$temp.previous"
            [IO.File]::Replace($temp,$statePath,$old)
            Remove-Item -LiteralPath $old -Force
        } else { [IO.File]::Move($temp,$statePath) }
    } finally { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } }
}
Save-ScanState
if ($notified -ne $current -and ($current -eq 'STALE' -or $notified -eq 'STALE')) {
    # Reuse the existing WUD watcher ServiceAPI relay route. Never expose the route token.
    $source = [IO.File]::ReadAllText((Join-Path $root 'event-watcher\watcher.rich.py'))
    $route = [regex]::Match($source, '(?m)^WEBHOOK\s*=\s*"(http://host\.docker\.internal:8719/hook/[A-Za-z0-9_-]+/watcher)"\s*$')
    if (!$route.Success) { throw 'Existing ServiceAPI watcher route not found; observation saved, delivery pending.' }
    $uri = [uri]$route.Groups[1].Value
    $localUri = 'http://127.0.0.1:8719' + $uri.AbsolutePath + '?wait=true'
    $title = if ($stale) { 'WUD Scan | STALE' } else { 'WUD Scan | RECOVERED' }
    $description = if ($stale) { "No successful WUD guard scan in 36 hours. Last success: $(if ($last) {$last.ToString('s')} else {'none recorded'})." } else { "WUD guard scan recovered at $($last.ToString('s'))." }
    $payload = @{username='Docker Updates | WUD'; embeds=@(@{title=$title; description=$description; color=if ($stale) {16776960} else {5763719}; timestamp=$now.UtcDateTime.ToString('o')})} | ConvertTo-Json -Depth 6
    try {
        $response = Invoke-WebRequest -Uri $localUri -Method Post -ContentType 'application/json' -Body $payload -TimeoutSec 30 -ErrorAction Stop
        if ([int]$response.StatusCode -ne 200) { throw 'Unexpected relay response.' }
        $ack = $response.Content | ConvertFrom-Json -DateKind String
        if (-not $ack.id) { throw 'Relay did not acknowledge message delivery.' }
    } catch { throw 'ServiceAPI relay delivery failed; observation saved and delivery will retry.' }
    $newState.notifiedStatus = $current
    Save-ScanState
} elseif ($notified -ne $current) {
    $newState.notifiedStatus = $current
    Save-ScanState
}
Write-Host "WUD guard scan: $current"
