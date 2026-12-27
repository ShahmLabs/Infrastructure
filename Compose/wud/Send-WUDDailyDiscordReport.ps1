<#
.SYNOPSIS
Announce changed Docker updates once per service.
.DESCRIPTION
Compare complete WUD update identities and commit the announcement state only after delivery or an unchanged scan.
.EXAMPLE
Get-Help .\Send-WUDDailyDiscordReport.ps1 -Full
.NOTES
Name: Send-WUDDailyDiscordReport.ps1
Component: WUD
Maintainer: HomeLab
Execution: Scheduled
Trigger: \HomeLab\Docker\WUD\SendDailyReport
Parameters: None
Dependencies: PowerShell 7, Docker, WUD and the local notification relay
Permissions: Scheduled user with access to WUD configuration and state
Inputs: WUD scan results and last announced updates
Outputs: One Discord field per new or changed service
Logging: Logs/discord-daily.log
ExitCodes: Zero on success. Errors produce a nonzero result.
SideEffects: Runs a temporary scanner, sends new updates and stores the last successful set.
Recovery: Review delivery evidence before retrying a failed scan.
#>
# UnifiedNotificationCallerV1
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$dir = 'D:\Docker\Compose\wud'
$envFile = Join-Path $dir 'discord-daily.env'
$logDir = Join-Path $dir 'Logs'
$log = Join-Path $logDir 'discord-daily.log'
$network = 'homelab-network'
$docker = (Get-Command docker.exe -ErrorAction Stop).Source

New-Item -ItemType Directory -Path $logDir -Force | Out-Null

function Write-DailyLog {
    param([string]$Message)
    "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message" | Add-Content -LiteralPath $log
}

function Invoke-DockerNative {
    param([string[]]$Arguments)
    $output = @(& $docker @Arguments 2>&1 | ForEach-Object { "$_" })
    $code = $LASTEXITCODE
    return [pscustomobject]@{ Output = $output; ExitCode = $code }
}

function Wait-DockerReady {
    param([int]$Attempts = 12, [int]$DelaySeconds = 10)
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $check = Invoke-DockerNative -Arguments @('info', '--format', '{{.ServerVersion}}')
        if ($check.ExitCode -eq 0) {
            $networkCheck = Invoke-DockerNative -Arguments @('network', 'inspect', $network, '--format', '{{.Name}}')
            if ($networkCheck.ExitCode -eq 0) { return }
            Write-DailyLog "Docker network '$network' unavailable (check $attempt/$Attempts, exit $($networkCheck.ExitCode))"
            if ($attempt -eq $Attempts) { throw "Required shared Docker network '$network' unavailable after $Attempts checks." }
        } else {
            Write-DailyLog "Docker unavailable (check $attempt/$Attempts, exit $($check.ExitCode)): $(($check.Output -join ' ') -replace '(https?://\S+)', '[URL]')"
        }
        if ($attempt -lt $Attempts) { Start-Sleep -Seconds $DelaySeconds }
    }
    throw "Docker engine did not become ready after $Attempts checks."
}

function Remove-OwnTemporaryContainer {
    param([string]$Name)
    $result = Invoke-DockerNative -Arguments @('container', 'inspect', $Name, '--format', '{{.Id}}')
    if ($result.ExitCode -eq 0) {
        $remove = Invoke-DockerNative -Arguments @('rm', '-f', $Name)
        if ($remove.ExitCode -ne 0) {
            Write-DailyLog "Could not clean temporary container $Name (Docker exit $($remove.ExitCode))."
        }
    }
}

Write-DailyLog 'Starting daily scan'
if (-not (Test-Path -LiteralPath $envFile)) { throw 'Discord webhook configuration file is missing.' }
$entry = Get-Content -LiteralPath $envFile | Where-Object { $_ -match '^WUD_TRIGGER_DISCORD_DAILY_URL=' } | Select-Object -First 1
if (-not $entry) { throw 'Discord webhook is not configured.' }
$url = $entry.Substring($entry.IndexOf('=') + 1).Trim()
if (-not $url) { throw 'Discord webhook URL is empty.' }

$output = @()
$exitCode = 125
$maxAttempts = 4
for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
    Wait-DockerReady
    $tempName = 'wud-daily-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
    Write-DailyLog "Scan attempt $attempt/$maxAttempts, temporary container $tempName"
    $args = @(
        'run', '--rm', '--name', $tempName,
        '--network', $network,
        '--mount', 'type=bind,source=/var/run/docker.sock,target=/var/run/docker.sock,readonly',
        '-e', 'WUD_RUN_MODE=oneshot',
        '-e', 'WUD_WATCHER_LOCAL_WATCHDIGESTDEFAULT=true',
        'getwud/wud:latest', 'watch', '--update-available'
    )
    try {
        $result = Invoke-DockerNative -Arguments $args
        $output = @($result.Output)
        $exitCode = $result.ExitCode
    }
    catch {
        $output = @($_.Exception.Message)
        $exitCode = 125
    }
    $output | Out-File -LiteralPath $log -Append -Encoding utf8
    if ($exitCode -eq 0) { break }
    Write-DailyLog "Attempt $attempt failed with Docker exit code $exitCode."
    # Remove only the uniquely named container created by this attempt.
    # After a daemon restart, the container may have survived a lost CLI connection.
    Remove-OwnTemporaryContainer -Name $tempName
    $combined = $output -join "`n"
    $transient = $exitCode -eq 125 -or $combined -match '(?i)unexpected EOF|connection refused|connection reset|daemon|temporarily unavailable|timeout|timed out|TLS handshake|status code 429|rate.limit'
    if (-not $transient -or $attempt -eq $maxAttempts) { break }
    Start-Sleep -Seconds ([Math]::Min(15 * $attempt, 45))
}

if ($exitCode -ne 0) { throw "WUD scan exited with code $exitCode. See $log for the Docker error." }

# Scan output must contain a JSON array of available updates. Support single-line
# and multiline arrays without mistaking regular WUD log lines for the report.
$jsonCandidates = @($output | Where-Object { "$($_)".TrimStart().StartsWith('[') })
$updates = $null
foreach ($candidate in @($jsonCandidates | Select-Object -Last 10)) {
    try {
        $parsed = ConvertFrom-Json -InputObject "$candidate" -NoEnumerate -ErrorAction Stop
        if ($candidate.Trim() -eq '[]' -or $parsed -is [array]) {
            $updates = @($parsed)
        }
    }
    catch { }
}
if ($null -eq $updates) {
    $joined = ($output -join "`n")
    $possibleStart = $joined.LastIndexOf("`n[")
    if ($possibleStart -ge 0) {
        try { $updates = @(ConvertFrom-Json -InputObject $joined.Substring($possibleStart + 1) -NoEnumerate -ErrorAction Stop) } catch { }
    }
}
if ($null -eq $updates) { throw 'WUD did not return a valid JSON update array.' }
$ledger = Join-Path $dir 'State\daily-announced.json'
function Save-Announcements($entries) {
    $tmp = "$ledger.$PID.tmp"
    [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $entries -Compress))
    [IO.File]::Move($tmp, $ledger, $true)
}
function Select-NewUpdates($items, $previous, $current) {
    foreach ($item in $items) {
        if ($item.name -match '^wud-daily-[a-f0-9]{12}$') { continue }
        if (!$item.name -or !$item.updateKind.localValue -or !$item.updateKind.remoteValue) {
            throw 'Incomplete WUD change identity'
        }
        $signature = ConvertTo-Json -Compress -InputObject @($item.image.name, $item.updateKind.kind,
            $item.updateKind.localValue, $item.updateKind.remoteValue)
        if ($current.ContainsKey($item.name)) {
            if ($current[$item.name] -cne $signature) { throw 'Conflicting updates for a service' }
            continue
        }
        $current[$item.name] = $signature
        if ($previous[$item.name] -cne $signature) { $item }
    }
}
$previous = @{}
if (Test-Path -LiteralPath $ledger) {
    $previous = Get-Content -LiteralPath $ledger -Raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop
}
$current = @{}
$updates = @(Select-NewUpdates $updates $previous $current)
if (!$updates.Count) {
    Save-Announcements $current
    Write-DailyLog 'No new updates. Daily scan completed successfully.'
    exit 0
}

function Format-Version {
    param([AllowNull()][string]$Value)
    if (-not $Value) { return 'unknown' }
    if ($Value.StartsWith('sha256:')) { return $Value.Substring(7, [Math]::Min(12, $Value.Length - 7)) }
    return $Value
}

$tick = [char]96
$sections = foreach ($item in $updates) {
    $kind = if ($item.updateKind.kind -eq 'digest') { 'Image update' } else { 'Version update' }
    $old = Format-Version $item.updateKind.localValue
    $new = Format-Version $item.updateKind.remoteValue
    @{name=[string]$item.name; value="$kind $tick$old$tick → $tick$new$tick"; inline=$false}
}
$description = "New or changed image updates for $($updates.Count) services."
if ($updates.Count -gt 25 -or ($sections | ForEach-Object { $_.name.Length + $_.value.Length } | Measure-Object -Sum).Sum -gt 5500) {
    throw 'Discord update report exceeds the embed field limit.'
}

$payload = @{
    username = 'Docker Updates | WUD | PC'
    content = "@everyone [Shahm's PC Server WUD agent here to Report!]"
    allowed_mentions = @{ parse = @('everyone') }
    embeds = @(@{
        title = "$($updates.Count) Docker Updates Available"
        description = $description
        fields = @($sections)
        color = 3066993
        footer = @{ text = 'SHAHM Server | Asia/Amman' }
        timestamp = (Get-Date).ToUniversalTime().ToString('o')
    })
} | ConvertTo-Json -Depth 10

# Do not blindly retry webhook POSTs. The server can accept a message while
# the response is lost, and retrying would create duplicate Discord messages.
& 'D:\Docker\Maintenance\Notification-ServiceAPI\Submit-UnifiedEvent.ps1' -Source 'WUD' -PayloadJson $payload -DestinationUrl $url | Out-Null
Save-Announcements $current
Write-DailyLog 'Report delivered successfully'
exit 0

