#requires -Version 7.0
param([switch]$ReadOnly)
$ErrorActionPreference='Stop'
$root='D:\Docker\Compose\wud'
$baseline=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'deployment-integrity-approved.json') -Raw | ConvertFrom-Json -AsHashtable
$problems=[Collections.Generic.List[string]]::new()
try {
 $raw=docker.exe --context desktop-linux inspect wud
 if($LASTEXITCODE -ne 0){throw 'Cannot inspect wud'}
 $c=@($raw | ConvertFrom-Json -AsHashtable)[0]
 if($c.State.Status -cne 'running' -or $c.State.Health.Status -cne 'healthy'){$problems.Add('WUD not healthy')}
 if($c.Image -cne $baseline.ImageId -or $c.Config.Image -cne $baseline.ImageReference){$problems.Add('Image differs from approved baseline')}
 $files=@($c.Config.Labels['com.docker.compose.project.config_files'] -split ',')
 if(($files -join '|') -cne ($baseline.Files -join '|')){$problems.Add('Compose file order differs')}
 foreach($f in $baseline.Files){if(!(Test-Path -LiteralPath $f -PathType Leaf)){$problems.Add('Missing approved Compose file')}}
 $actual=@($c.Config.Env | Where-Object {$_ -cmatch '^WUD_TRIGGER_' } | Sort-Object)
 if(($actual -join "`n") -cne (@($baseline.Triggers | Sort-Object) -join "`n")){$problems.Add('Trigger configuration differs')}
 foreach($p in $baseline.SourceHashes.Keys){$line=docker.exe --context desktop-linux exec wud sha256sum $p;if($LASTEXITCODE -ne 0 -or (($line -split '\s+')[0] -cne $baseline.SourceHashes[$p])){$problems.Add('WUD source differs: '+$p)}}
}catch{$problems.Add('Inspection failed: '+$_.Exception.Message)}
$status=if($problems.Count){'DRIFT'}else{'OK'}
if(!$ReadOnly){
 $statePath=Join-Path $root 'State\deployment-integrity.json';$log=Join-Path $root 'Logs\wud-deployment-integrity.log'
 $prev=$null;try{$prev=Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json}catch{}
 if(!$prev -or $prev.status -ne $status -or ($prev.details -join '|') -ne ($problems -join '|')){Add-Content -LiteralPath $log -Value "$(Get-Date -Format o) [$status] $($problems -join ' | ')"}
 $temp="$statePath.$PID.tmp";@{status=$status;details=@($problems);checkedAt=(Get-Date).ToString('o')} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $temp -Encoding utf8
 Move-Item -LiteralPath $temp -Destination $statePath -Force
}
Write-Host "Integrity: $status $($problems -join ' | ')"
if($problems.Count){exit 2};exit 0
