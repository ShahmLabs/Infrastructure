param(
    [Parameter(Mandatory)]
    [ValidateSet('Success', 'Failure')]
    [string]$Result
)

$ErrorActionPreference = 'Stop'

$envFile = 'D:\Docker\Compose\wud\discord-daily.env'

$entry = Get-Content $envFile |
    Where-Object { $_ -match '^WUD_TRIGGER_DISCORD_DAILY_URL=' } |
    Select-Object -First 1

if (-not $entry) {
    throw 'Discord webhook is missing.'
}

$url = $entry.Substring($entry.IndexOf('=') + 1).Trim()

if ($Result -eq 'Success') {
    $title = 'WUD Update Test | SUCCESS'
    $description = 'Test notification delivered successfully. No container was modified.'
    $color = 3066993
}
else {
    $title = 'WUD Update Test | FAILURE'
    $description = 'Simulated update failure. This tests the Discord failure alert, not an actual deployment rollback.'
    $color = 15158332
}

$payload = @{
    username = 'Docker Updates | WUD | PC'
    embeds = @(
        @{
            title = $title
            description = $description
            color = $color
            fields = @(
                @{
                    name = 'Host'
                    value = $env:COMPUTERNAME
                    inline = $true
                }
                @{
                    name = 'Result'
                    value = $Result.ToUpperInvariant()
                    inline = $true
                }
                @{
                    name = 'Test Type'
                    value = 'Notification only'
                    inline = $false
                }
            )
            timestamp = (Get-Date).ToUniversalTime().ToString('o')
            footer = @{
                text = 'Manual WUD Alert Test'
            }
        }
    )
} | ConvertTo-Json -Depth 8

try {
    $response = Invoke-RestMethod `
        -Uri ($url + '?wait=true') `
        -Method Post `
        -ContentType 'application/json' `
        -Body $payload `
        -TimeoutSec 30

    if (-not $response.id) {
        throw 'Discord did not confirm message creation.'
    }

    Write-Host "[$($Result.ToUpperInvariant())] Discord test delivered." -ForegroundColor Green
}
finally {
    Remove-Variable url -ErrorAction SilentlyContinue
}
