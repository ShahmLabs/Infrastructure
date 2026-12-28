# UnifiedNotificationCallerV1
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$dir = 'D:\Docker\Compose\wud'
$report = Join-Path $dir 'Send-WUDDailyDiscordReport.ps1'
$envFile = Join-Path $dir 'discord-daily.env'
$logDir = Join-Path $dir 'Logs'
$logFile = Join-Path $logDir 'wud-guard.log'
$heartbeat = Join-Path $dir 'Send-WUDKumaHeartbeat.ps1'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null

function Write-GuardLog {
    param([string]$Message)
    "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message" | Add-Content -LiteralPath $logFile
}

function Send-WudGuardKumaHeartbeat {
    param([ValidateSet('up', 'down')][string]$Status)
    if (-not (Test-Path -LiteralPath $heartbeat)) {
        Write-GuardLog 'Kuma script missing.'
        return
    }
    $message = if ($Status -eq 'up') { 'Midnight WUD report completed successfully' } else { 'Midnight WUD report failed; see guard log' }
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            & $heartbeat -Job Daily -Status $Status -Message $message | Out-Null
            Write-GuardLog "Kuma Daily $Status heartbeat delivered."
            return
        }
        catch {
            Write-GuardLog "Kuma Daily $Status heartbeat attempt $attempt/5 failed: $($_.Exception.Message)"
            if ($attempt -lt 5) { Start-Sleep -Seconds (10 * $attempt) }
        }
    }
    Write-GuardLog "Kuma Daily $Status heartbeat could not be delivered."
}

function Send-FailureAlert {
    param([string]$Reason)
    if (-not (Test-Path -LiteralPath $envFile)) {
        Write-GuardLog 'Webhook configuration unavailable.'
        return
    }
    $entry = Get-Content -LiteralPath $envFile | Where-Object { $_ -match '^WUD_TRIGGER_DISCORD_DAILY_URL=' } | Select-Object -First 1
    if (-not $entry) { Write-GuardLog 'Discord webhook not configured.'; return }
    $url = $entry.Substring($entry.IndexOf('=') + 1).Trim()
    if (-not $url) { Write-GuardLog 'Discord webhook URL empty.'; return }
    $safeReason = $Reason.Replace($url, '[REDACTED]')
    $safeReason = $safeReason -replace 'https?://\S+', '[URL]'
    if ($safeReason.Length -gt 500) { $safeReason = $safeReason.Substring(0, 500) }
    $payload = @{
        username = 'Docker Updates | WUD | PC'
        embeds = @(@{
            title = 'WUD Daily Scan Failed'
            description = 'The scheduled Docker update check did not complete successfully.'
            color = 15158332
            fields = @(
                @{ name = 'Host'; value = $env:COMPUTERNAME; inline = $true },
                @{ name = 'Status'; value = 'FAILED'; inline = $true },
                @{ name = 'Error'; value = $safeReason; inline = $false }
            )
            timestamp = (Get-Date).ToUniversalTime().ToString('o')
            footer = @{ text = 'WUD Daily Report | Asia/Amman' }
        })
    } | ConvertTo-Json -Depth 8
    # Failure posts may be retried for delivery errors as in the original guard.
    # A network break after posting can still cause duplicate notifications.
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            & 'D:\Docker\Maintenance\Notification-ServiceAPI\Submit-UnifiedEvent.ps1' -Source 'WUD' -PayloadJson $payload -DestinationUrl $url | Out-Null
            Write-GuardLog 'Failure alert sent to Discord.'
            return
        }
        catch {
            Write-GuardLog "Webhook delivery attempt $attempt failed."
            if ($attempt -lt 3) { Start-Sleep -Seconds (5 * $attempt) }
        }
    }
    Write-GuardLog 'Discord failure alert could not be delivered.'
}

# Avoid two runs concurrently, including manual execution outside Task Scheduler.
$mutex = [System.Threading.Mutex]::new($false, 'Local\WUD-Daily-Report-Guard')
$ownsMutex = $false
try {
    try { $ownsMutex = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) {
        Write-GuardLog 'Another WUD daily report is already running. Skipping duplicate run.'
        exit 0
    }
    try {
        Write-GuardLog 'Daily WUD scan started.'
        if (-not (Test-Path -LiteralPath $report)) { throw 'Daily report script is missing.' }
        $pwsh = (Get-Command pwsh.exe -ErrorAction Stop).Source
        $output = @(& $pwsh -NoLogo -NoProfile -NonInteractive -File $report 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
        if ($code -ne 0) {
            $tail = ($output | Select-Object -Last 5) -join ' | '
            $tail = $tail -replace 'https?://\S+', '[URL]'
            Write-GuardLog "Report process failed (exit $code): $tail"
            throw "WUD report failed with exit code $code. See Logs\discord-daily.log and Logs\wud-guard.log."
        }
        Write-GuardLog 'Daily WUD scan completed successfully.'
        Send-WudGuardKumaHeartbeat -Status up
        exit 0
    }
    catch {
        $reason = $_.Exception.Message
        Write-GuardLog "ERROR: $reason"
        Send-FailureAlert -Reason $reason
        Send-WudGuardKumaHeartbeat -Status down
        exit 1
    }
}
finally {
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}

