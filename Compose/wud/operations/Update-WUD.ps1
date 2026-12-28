$ErrorActionPreference = 'Stop'
$dir = Split-Path -Parent $PSScriptRoot

$files = @(
    'compose.yaml'
    'compose.override.yaml'
    'compose.bi-daily-only.yaml'
    'compose.network-fix.yaml'
    'compose.local-exclusions.yaml'
)

$argsList = @()

foreach ($file in $files) {
    $path = Join-Path $dir $file

    if (-not (Test-Path $path)) {
        throw "Missing: $path"
    }

    $argsList += @('-f', $path)
}

$configJson = & docker compose @argsList config --format json

if ($LASTEXITCODE -ne 0) {
    throw 'Compose validation failed.'
}

$config = $configJson | ConvertFrom-Json
$wud = $config.services.wud

$cron = [string]$wud.environment.WUD_WATCHER_LOCAL_CRON

if ($cron -ne '0 0 4,16 * * *') {
    throw "Unexpected watcher cron: $cron"
}

if ('local-ai-network' -notin @($wud.networks.PSObject.Properties.Name)) {
    throw 'Shared network missing.'
}

if ($wud.labels.'wud.watch.digest' -ne 'true') {
    throw 'Digest monitoring missing.'
}

if ($wud.labels.'wud.trigger.docker.enabled' -ne 'false') {
    throw 'Self-update restriction missing.'
}

Write-Host 'Configuration validated.'

& docker compose @argsList pull wud

if ($LASTEXITCODE -ne 0) {
    throw 'Image pull failed.'
}

& docker compose @argsList up -d --no-deps wud

if ($LASTEXITCODE -ne 0) {
    throw 'Container recreation failed.'
}

$info = docker inspect local-wud | ConvertFrom-Json

$networks = @(
    $info[0].NetworkSettings.Networks.PSObject.Properties.Name
)

if ('local-ai-network' -notin $networks) {
    throw 'Network attachment missing after update.'
}

$actualCron = @(
    $info[0].Config.Env |
    Where-Object { $_ -like 'WUD_WATCHER_LOCAL_CRON=*' }
)

if ($actualCron.Count -ne 1 -or
    $actualCron[0] -ne 'WUD_WATCHER_LOCAL_CRON=0 0 4,16 * * *') {
    throw 'Watcher schedule verification failed.'
}

Write-Host 'WUD recreated with expected configuration.'
Write-Host 'Watcher: 04:00 and 16:00 (scheduler timezone)'
Write-Host 'Shared network: restored'
Write-Host 'Docker self-update: disabled'
Write-Host 'Digest watching: enabled'

docker inspect local-wud --format 'Status={{.State.Status}} Health={{if .State.Health}}{{.State.Health.Status}}{{else}}N/A{{end}}'

