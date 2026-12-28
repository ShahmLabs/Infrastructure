param(
    [Parameter(Mandatory)]
    [ValidateSet('Setup','Status','Cleanup')]
    [string]$Action
)

$ErrorActionPreference = 'Stop'

$names = @(
    'wud-lab-failure'
    'wud-lab-rollback'
    'wud-lab-success'
)

$dir = 'D:\Docker\Compose\wud'
$marker = Join-Path $dir 'wud-lab.active'

function Assert-Docker {
    docker info --format '{{.ServerVersion}}' | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw 'Docker Engine is unavailable.'
    }
}

Assert-Docker

switch ($Action) {

    'Setup' {
        if (Test-Path $marker) {
            throw 'A WUD test environment already exists.'
        }

        foreach ($name in $names) {
            docker inspect $name 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                throw "Container already exists: $name"
            }
        }

        docker image inspect alpine:latest 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) {
            throw 'alpine:latest already exists locally. No images were modified.'
        }

        docker pull alpine:3.18
        if ($LASTEXITCODE -ne 0) {
            throw 'Could not pull the baseline image.'
        }

        docker tag alpine:3.18 alpine:latest
        if ($LASTEXITCODE -ne 0) {
            throw 'Could not create the test image tag.'
        }

        'created' | Set-Content $marker

        $common = @(
            '--detach'
            '--label', 'wud.watch=true'
            '--label', 'wud.trigger.docker.manual.enabled=true'
            '--label', 'wud.trigger.docker.test.enabled=true'
            '--label', 'wud.trigger.dockercompose.webui.enabled=false'
            '--label', 'wud.lab=true'
        )

        # Failure: deliberately rejected pre-update hook
        docker run @common `
            --name wud-lab-failure `
            --label 'wud.hook.1.phase=pre' `
            --label 'wud.hook.1.type=exec' `
            --label 'wud.hook.1.command=sh -c "exit 42"' `
            alpine:latest sleep 3600

        if ($LASTEXITCODE -ne 0) {
            throw 'Failed to create failure test container.'
        }

        # Rollback: old Alpine is healthy, new Alpine is unhealthy
        docker run @common `
            --name wud-lab-rollback `
            --label 'wud.rollback.enable=true' `
            --label 'wud.rollback.window=45000' `
            --label 'wud.rollback.interval=3000' `
            --health-cmd "grep -q '^3\.18\.' /etc/alpine-release" `
            --health-interval 3s `
            --health-timeout 2s `
            --health-retries 2 `
            --health-start-period 1s `
            alpine:latest sleep 3600

        if ($LASTEXITCODE -ne 0) {
            throw 'Failed to create rollback test container.'
        }

        # Success: replace with newest Alpine and stay running
        docker run @common `
            --name wud-lab-success `
            alpine:latest sleep 3600

        if ($LASTEXITCODE -ne 0) {
            throw 'Failed to create success test container.'
        }

        Write-Host "`n[OK] Three disposable containers created" -ForegroundColor Green

        foreach ($name in $names) {
            $info = docker inspect $name --format '{{.Name}} | {{.State.Status}} | {{.Image}}'
            Write-Host $info
        }

        Write-Host "`nBaseline Alpine version:"
        docker exec wud-lab-rollback cat /etc/alpine-release

        Write-Host "`nOpen https://wud.lab.home.arpa and scan for updates." -ForegroundColor Cyan
    }

    'Status' {
        foreach ($name in $names) {
            $exists = docker inspect $name 2>$null

            if ($LASTEXITCODE -ne 0) {
                Write-Host "[MISSING] $name" -ForegroundColor Yellow
                continue
            }

            $info = $exists | ConvertFrom-Json
            $health = if ($info.State.Health) {
                $info.State.Health.Status
            }
            else {
                'none'
            }

            $version = docker exec $name cat /etc/alpine-release 2>$null

            Write-Host "$name | $($info.State.Status) | $health | Alpine $version"
        }

        Write-Host "`n=== WUD LIFECYCLE EVENTS ===" -ForegroundColor Cyan

        docker logs local-wud --since 60m 2>&1 |
            Where-Object {
                $_ -match 'wud-lab-|trigger\.discord\.life|Rollback|rolled back' -and
                $_ -notmatch 'Register with configuration|Registering for auto execution'
            } |
            ForEach-Object {
                ($_ -split 'container=\{')[0]
            } |
            Select-Object -Last 45
    }

    'Cleanup' {
        if (-not (Test-Path $marker)) {
            throw 'Test marker not found. Refusing automatic cleanup.'
        }

        foreach ($name in $names) {
            $exists = docker inspect $name 2>$null

            if ($LASTEXITCODE -ne 0) {
                continue
            }

            $info = $exists | ConvertFrom-Json

            if ($info.Config.Labels.'wud.lab' -ne 'true') {
                throw "Container is not marked as a test: $name"
            }

            docker rm -f $name

            if ($LASTEXITCODE -ne 0) {
                throw "Could not remove $name"
            }
        }

        Remove-Item $marker

        Write-Host '[OK] Test containers removed' -ForegroundColor Green
        Write-Host 'Downloaded Docker images were retained.'
    }
}

