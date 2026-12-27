[CmdletBinding()]
param([ValidateSet('Validate','Status','Up')][string]$Action='Validate')
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSCommandPath
$names = @(
    'compose.yaml',
    'compose.registry-fix.yaml',
    'compose.scan-schedule.yaml',
    'compose.network-fix.yaml',
    'compose.custom-wud-notifications.yaml',
    'compose.curated-manual-only.json',
    'compose.discord-dedupe.json'
)
$composeArgs = @('-p','wud')
foreach ($name in $names) {
 $path = Join-Path $root $name
 if(-not (Test-Path -LiteralPath $path)){throw "Missing $path"}
 $composeArgs += @('-f',$path)
}
$json = & docker compose @composeArgs config --format json
if($LASTEXITCODE -ne 0){throw 'Compose configuration invalid'}
$config = ($json -join "`n") | ConvertFrom-Json
$env = $config.services.wud.environment
$groups = @($env.PSObject.Properties | Where-Object Name -like 'WUD_TRIGGER_*' | ForEach-Object {
 if($_.Name -match '^WUD_TRIGGER_([^_]+)_([^_]+)_'){"$($Matches[1]).$($Matches[2])".ToLowerInvariant()}
} | Sort-Object -Unique)
$expected = @('discord.available','discord.failure','discord.rollback','discord.success','docker.autoupdate','docker.manual')
if(@($groups | Where-Object {$_ -notin $expected}).Count -gt 0 -or @($expected | Where-Object {$_ -notin $groups}).Count -gt 0){throw "Unexpected WUD triggers: $($groups -join ', ')"}
foreach($key in @('WUD_TRIGGER_DOCKER_AUTOUPDATE_AUTO','WUD_TRIGGER_DOCKER_MANUAL_AUTO','WUD_TRIGGER_DISCORD_SUCCESS_AUTO')){
 if([string]$env.$key -ne 'false'){throw "Unsafe trigger state $key"}
}
if($Action -eq 'Validate'){ Write-Host 'PASS: 6 WUD triggers; updater auto=false; generic success auto=false.'; return }
if($Action -eq 'Status'){ & docker compose @composeArgs ps wud; return }
$approval = Read-Host 'Type RECREATE-WUD to recreate only WUD'
if($approval -cne 'RECREATE-WUD'){ Write-Host 'Cancelled.'; return }
& docker compose @composeArgs up -d --no-deps --no-build --pull never wud
if($LASTEXITCODE -ne 0){throw 'WUD deployment failed'}
& docker inspect local-wud --format '{{.State.Status}} | {{if .State.Health}}{{.State.Health.Status}}{{end}}'
