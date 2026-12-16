#Requires -Version 7.5
[CmdletBinding()]
param([switch]$Apply)
$ErrorActionPreference = 'Stop'
$root = 'C:\Program Files\AWAC'
$state = "$root\state\native-residency"
$live = "$root\Start-AWACController.ps1"
$original = '000BF42A4AF0F8F686966EE810950092DBC2AB430F3EB471CF21DF7786F8C69D'
$old = 'code-rp-gemma4-12b-q5-v1'
$new = 'code-direct-27b-v1'
$python = "$root\.venv\Scripts\python.exe"
$controller = 'Custom - AWAC - Controller'
$watchdog = 'Custom - AWAC - Controller Recovery Watchdog'

if ((Get-FileHash -LiteralPath $live).Hash -ne $original) { throw 'Unexpected AWAC launcher version' }
$launcher = [IO.File]::ReadAllText($live)
$pins = ($launcher -split 'native_pins=')[1].Split([char]10)[0] | ConvertFrom-Json -AsHashtable
$files = @{}
foreach ($name in $pins.Keys) {
    $bytes = [IO.File]::ReadAllBytes("$state\$old\$name.py")
    if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ne $pins[$name]) {
        throw "Unexpected AWAC module $name"
    }
    $files[$name] = $bytes
}

# Keep the signed 4B manifest for Intel and roleplay. The 27B runner uses DavidAU directly.
$source = [Text.Encoding]::UTF8.GetString($files.production_native_factory)
$start = $source.IndexOf('            files = {}')
$end = $source.IndexOf('            metadata_27b[''digest'']')
$replacement = @'
            files = {}
            files[MODEL_4B], manifest = model_files(Path(spec['model_root']), spec['manifests'][MODEL_4B],
                                                    spec['model_inventory'], protect)
            metadata = spec['metadata'][MODEL_4B]
            size = manifest['config']['size'] + sum(layer['size'] for layer in manifest['layers']
                if layer['mediaType'] != 'application/vnd.docker.distribution.manifest.v2+json')
            if (set(metadata) != {'name', 'model', 'size', 'digest', 'details'} or metadata['name'] != MODEL_4B
                    or metadata['model'] != MODEL_4B or metadata['size'] != size
                    or not re.fullmatch(r'[a-f0-9]{64}', metadata['digest']) or not isinstance(metadata['details'], dict)):
                raise RuntimeError('Approved 4B metadata does not match the manifest')

            weights_27b = verify_input(WEIGHTS_27B, WEIGHTS_27B_SHA256, protect, 15534067200)
            projector_27b = verify_input(PROJECTOR_27B, PROJECTOR_27B_SHA256, protect, 931145920)
            files[MODEL_27B] = dict(weights=str(weights_27b), projector=str(projector_27b))
            metadata_27b = spec['metadata'][MODEL_27B]
            metadata_27b['size'] = weights_27b.stat().st_size + projector_27b.stat().st_size
'@
$source = $source.Substring(0,$start) + $replacement + [char]10 + $source.Substring($end)
$source | & $python -I -B -c 'import sys; compile(sys.stdin.buffer.read(), "production_native_factory.py", "exec")'
if ($LASTEXITCODE) { throw 'Invalid native factory' }
$files.production_native_factory = [Text.Encoding]::UTF8.GetBytes($source)
$hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($files.production_native_factory))
$launcher = $launcher.Replace($pins.production_native_factory,$hash).Replace($old,$new)
[void][scriptblock]::Create($launcher)
Write-Output "Direct DavidAU factory $hash"
if (!$Apply) { return }
if (![Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Windows administrator approval required'
}

function Invoke-AwacMode([string]$Action) {
    $command = @'
import sys
sys.path.insert(0, r'C:\Program Files\AWAC')
from win_pipe import client
def request(action):
    reply = client('AWAC-Production', dict(action=action), timeout=360)
    if not reply['ok']:
        raise RuntimeError(action + ' failed')
    return reply['result']
action = sys.argv[1]
if action in ('maintenance', 'normal'):
    if request(action) != {'ok': True}:
        raise RuntimeError('Mode transition failed')
else:
    state = request('status')
    gateway = request('native-storage-status')['gateway']
    mode = action.removeprefix('check-')
    if state['mode'] != mode or state['target'] or not state['ready'] or state['fault']:
        sys.exit('Controller is not ready in ' + mode)
    if mode == 'maintenance' and gateway != dict(admitting=False, active=0, drained=True):
        sys.exit('Gateway is not drained')
    if mode == 'normal' and not gateway['admitting']:
        sys.exit('Gateway is not ready')
'@
    & $python -I -B -c $command $Action
    if ($LASTEXITCODE) { throw "AWAC $Action failed" }
}

function Install-AwacLauncher($Path,$Backup) {
    Disable-ScheduledTask -TaskPath '\' -TaskName $controller | Out-Null
    try {
        Stop-ScheduledTask -TaskPath '\' -TaskName $controller
        Start-Sleep 3
        if ((Get-ScheduledTask -TaskPath '\' -TaskName $controller).State -ne 'Disabled') { throw 'Controller still running' }
        [IO.File]::Replace($Path,$live,$Backup)
    } finally {
        Enable-ScheduledTask -TaskPath '\' -TaskName $controller | Out-Null
        Start-ScheduledTask -TaskPath '\' -TaskName $controller
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(360)
    do {
        Start-Sleep 5
        try { Invoke-AwacMode check-maintenance; return } catch { Write-Verbose 'Waiting for AWAC startup' }
    } while ([DateTime]::UtcNow -lt $deadline)
    throw 'Controller failed to restart in maintenance'
}

foreach ($task in $controller,$watchdog) {
    if (!(Get-ScheduledTask -TaskPath '\' -TaskName $task).Settings.Enabled) { throw "Disabled task $task" }
}
Invoke-AwacMode check-normal
$candidate = "$state\Start-AWACController.direct-27b.ps1"
$backup = "$state\Start-AWACController.pre-direct-27b.ps1"
if ((Test-Path $backup) -or (Test-Path $candidate)) { throw 'Previous deployment present' }
New-Item -ItemType Directory -Path "$state\$new" | Out-Null
foreach ($name in $files.Keys) { [IO.File]::WriteAllBytes("$state\$new\$name.py",$files[$name]) }
[IO.File]::WriteAllText($candidate,$launcher)
Invoke-AwacMode maintenance
try {
    Invoke-AwacMode check-maintenance
    Disable-ScheduledTask -TaskPath '\' -TaskName $watchdog | Out-Null
    try {
        Stop-ScheduledTask -TaskPath '\' -TaskName $watchdog
        if ((Get-FileHash $live).Hash -ne $original) { throw 'Launcher changed during maintenance' }
        Install-AwacLauncher $candidate $backup
    } catch {
        if ((Test-Path $backup) -and (Get-FileHash $backup).Hash -eq $original) {
            Install-AwacLauncher $backup $candidate
        }
        throw
    } finally {
        Enable-ScheduledTask -TaskPath '\' -TaskName $watchdog | Out-Null
    }
} finally {
    Invoke-AwacMode normal
    Invoke-AwacMode check-normal
}
Remove-Item -LiteralPath $backup
