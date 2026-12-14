#Requires -Version 7.5
[CmdletBinding()]
param([switch]$Apply)
$ErrorActionPreference = 'Stop'
$root = 'C:\Program Files\AWAC'
$state = "$root\state\native-residency"
$live = "$root\Start-AWACController.ps1"
$old = 'code-rp-gemma4-12b-v1'
$new = 'code-rp-gemma4-12b-q5-v1'
$weight = 'gemma-4-12b-heretic-Q5_K_M.gguf'
$digest = '02635254D20E4732B9B2B2AE4504509195FF88E6BD9FB1FAC445B20DC9416BEA'
$original = 'F09C2F1B8C142FD5720099CCCD96D3F1FFF266CB4DCB5002EDE943F1F95BCF72'
$controller = 'Custom - AWAC - Controller'
$watchdog = 'Custom - AWAC - Controller Recovery Watchdog'

function Confirm-AwacDrain {
    $check = @'
import sys
sys.path.insert(0, r'C:\Program Files\AWAC')
from win_pipe import client
def read(action):
    return client('AWAC-Production',dict(action=action),timeout=10)['result']
s=read('status')
if s['mode'] != 'maintenance' or s['target'] or not s['ready'] or s['fault']:
    sys.exit('Controller must be in stable maintenance')
if read('native-storage-status')['gateway'] != dict(admitting=False, active=0, drained=True):
    sys.exit('Gateway must be drained')
'@
    & "$root\.venv\Scripts\python.exe" -I -B -c $check
    if ($LASTEXITCODE) { throw 'AWAC drain check failed' }
}

if ((Get-FileHash -LiteralPath $live).Hash -ne $original) { throw 'Unexpected AWAC version' }
if ((Get-FileHash -LiteralPath "D:\AI\Models\Gemma4-12B\$weight").Hash -ne $digest) { throw 'Incorrect Q5 weights' }
$launcher = [IO.File]::ReadAllText($live)
$pins = ($launcher -split 'native_pins=')[1].Split([char]10)[0] | ConvertFrom-Json -AsHashtable
$files = @{}
foreach ($name in $pins.Keys) {
    $path = "$state\$old\$name.py"
    $hash = $pins[$name]
    if ((Get-FileHash -LiteralPath $path).Hash -ne $hash) { throw "Unexpected source $name" }
    $bytes = [IO.File]::ReadAllBytes($path)
    if ($name -in 'production_native_factory','residency_requests') {
        $source = [Text.Encoding]::UTF8.GetString($bytes)
        if ($name -eq 'production_native_factory') {
            $source = $source.Replace('Gemma4-12B-QAT-Uncensored-HauhauCS-Balanced-Q4_K_M.gguf', $weight).
                Replace('59656D7494D6376CA97E9E20B64EA2E16CD97F12EC6D47BFCCBA91CB785B5134', $digest).
                Replace('7381381760', '8547267936').Replace("quantization_level='Q4_K_M'", "quantization_level='Q5_K_M'")
        } else {
            # Only automatic loads have no explicit draft count.
            $source = $source.Replace('self.draft = draft or 0', 'self.draft = 2 if draft is None else draft')
        }
        $source | & "$root\.venv\Scripts\python.exe" -I -B -c 'import sys; compile(sys.stdin.buffer.read(), "awac", "exec")'
        if ($LASTEXITCODE) { throw "Invalid module $name" }
        $bytes = [Text.Encoding]::UTF8.GetBytes($source)
        $updated = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
        if ($updated -eq $hash) { throw "Missing change to $name" }
        $launcher = $launcher.Replace($hash,$updated)
        Write-Output "$name $updated"
    }
    $files[$name] = $bytes
}
$launcher = $launcher.Replace($old,$new)
# Keep AWAC's existing manual schedule separate from WhisperSubs' training gate.
$baseHash = '094B54D6B28FBDA99AC41CA37968D2202A19B88C3C248D5A9A6C939F0CADB80F'
$base = "$root\monitoring_production.py"
if ((Get-FileHash $base).Hash -ne $baseHash) { throw 'Unknown Kuma adapter version' }
$monitor = [IO.File]::ReadAllText($base).Replace("Path(__file__).with_name('kuma_rpc.js')","(Path(__file__).parent.parent / 'kuma_rpc.js')")
$scope = @'
            if not isinstance(monitors,list) or any(not isinstance(x,dict) or type(x.get('id')) is not int for x in monitors):
                raise RuntimeError('Invalid Kuma monitor IDs')
            ids=sorted(x['id'] for x in monitors)
            if ids!=[3,86] or row['getMaintenanceStatusPage'].get('statusPages')!=[]:
                raise RuntimeError('Scope verification failed')
'@
$monitor = $monitor -replace '(?m)^            if not isinstance\(monitors,list\).*$', $scope
$monitor = $monitor.Replace("'monitors':[86]", "'monitors':ids").Replace('[86]', '[3,86]')
$monitor | & "$root\.venv\Scripts\python.exe" -I -B -c 'import sys; compile(sys.stdin.buffer.read(), "monitoring", "exec")'
if ($LASTEXITCODE) { throw 'Invalid Kuma adapter' }
$monitorHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($monitor)))
$overlay = 'monitoring_ollama.py'
$launcher = $launcher.Replace("    load_overlay('boot_gate'", "    load_overlay('monitoring_production','$baseHash','$overlay','$monitorHash')`n    load_overlay('boot_gate'").
    Replace("STAGED_HASHES={", "STAGED_HASHES={'$overlay': '$monitorHash', ")
Write-Output "Kuma adapter $monitorHash"
[void][scriptblock]::Create($launcher)
if (!$Apply) { return }
if (![Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Windows administrator approval required'
}
Confirm-AwacDrain
$scopeQuery = @'
SELECT mm.monitor_id FROM maintenance m JOIN monitor_maintenance mm ON m.id=mm.maintenance_id
WHERE m.id=4 AND m.title='AWAC' AND m.strategy='manual' AND m.active=1 ORDER BY mm.monitor_id
'@
$covered = & 'C:\Program Files\Docker\Docker\resources\bin\docker.exe' --context desktop-linux exec local-uptime-kuma sqlite3 -readonly /app/data/kuma.db $scopeQuery
if ($LASTEXITCODE -or ($covered -join ',') -ne '3,86') {
    throw 'The active AWAC maintenance must cover exactly Ollama API Availability and Inference Readiness.'
}
foreach ($task in $controller,$watchdog) {
    if (!(Get-ScheduledTask -TaskPath '\' -TaskName $task).Settings.Enabled) { throw "Task disabled: $task" }
}
if ((Get-ScheduledTask -TaskPath '\' -TaskName $controller).State -ne 'Running') { throw 'Controller unavailable' }
$backup = "$state\Start-AWACController.before-Q5-Kuma.ps1"
$candidate = "$state\Start-AWACController.Q5-Kuma.ps1"
if ((Test-Path $backup) -or (Test-Path $candidate)) { throw 'Previous Q5 deployment present' }
if (!(Test-Path "$state\$new")) {
    New-Item -ItemType Directory -Path "$state\$new" | Out-Null
    foreach ($name in $files.Keys) { [IO.File]::WriteAllBytes("$state\$new\$name.py",$files[$name]) }
}
foreach ($name in $files.Keys) {
    $expected = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($files[$name]))
    if ((Get-FileHash "$state\$new\$name.py").Hash -ne $expected) { throw "Changed module $name" }
}
[IO.File]::WriteAllText("$root\state\$overlay",$monitor)
[IO.File]::WriteAllText($candidate,$launcher)
Confirm-AwacDrain
Disable-ScheduledTask -TaskPath '\' -TaskName $watchdog | Out-Null
try {
    Stop-ScheduledTask -TaskPath '\' -TaskName $watchdog
    Disable-ScheduledTask -TaskPath '\' -TaskName $controller | Out-Null
    try {
        Stop-ScheduledTask -TaskPath '\' -TaskName $controller
        Start-Sleep 3
        if ((Get-ScheduledTask -TaskPath '\' -TaskName $controller).State -ne 'Disabled') { throw 'Controller still running' }
        if ((Get-FileHash -LiteralPath $live).Hash -ne $original) { throw 'Launcher changed during maintenance' }
        [IO.File]::Replace($candidate,$live,$backup)
    } finally {
        Enable-ScheduledTask -TaskPath '\' -TaskName $controller | Out-Null
        Start-ScheduledTask -TaskPath '\' -TaskName $controller
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(360)
    do {
        Start-Sleep 4
        try { Confirm-AwacDrain; return } catch { Write-Warning 'Waiting for AWAC maintenance' }
    } while ([DateTime]::UtcNow -lt $deadline)
    if ((Get-FileHash -LiteralPath $backup).Hash -ne $original) { throw 'Rollback copy changed' }
    Stop-ScheduledTask -TaskPath '\' -TaskName $controller
    Start-Sleep 3
    [IO.File]::Replace($backup,$live,$candidate)
    Start-ScheduledTask -TaskPath '\' -TaskName $controller
    throw 'Q5 startup failed. Restored the previous launcher.'
} finally {
    Enable-ScheduledTask -TaskPath '\' -TaskName $watchdog | Out-Null
}
