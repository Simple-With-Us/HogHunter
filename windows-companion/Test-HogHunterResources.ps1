#requires -version 5.1
#requires -RunAsAdministrator
# Runs on a disposable Windows CI runner. Does not start Tailscale Serve.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$installer = Join-Path $PSScriptRoot 'Install-HogHunterResources.ps1'
$taskName = 'HogHunter Windows Resources'
$root = Join-Path $env:ProgramFiles 'HogHunter Windows Resources'
$snapshot = Join-Path $root 'Data\snapshot.json'

function Wait-ForSnapshot([string]$After = '', [int]$Timeout = 55) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Timeout)
    do {
        if (Test-Path -LiteralPath $snapshot -PathType Leaf) {
            $value = Get-Content -LiteralPath $snapshot -Raw | ConvertFrom-Json
            if ($value.generated_at -ne $After) { return $value }
        }
        Start-Sleep -Seconds 2
    } while ([DateTime]::UtcNow -lt $deadline)
    Get-ScheduledTaskInfo -TaskName $taskName | Format-List | Out-Host
    throw 'The scheduled task did not write a new complete sample in time.'
}

if ((Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $root)) {
    throw 'Refusing to run a destructive smoke test over an existing install.'
}
try {
    & $installer
    $first = Wait-ForSnapshot
    if ($first.schema_version -ne 1 -or -not $first.host -or -not $first.os -or
        $first.cpu.logical_processors -lt 1 -or $first.memory.total_bytes -lt 1 -or
        $first.memory.available_bytes -gt $first.memory.total_bytes -or @($first.disks).Count -lt 1 -or
        $first.gpus -isnot [array]) {
        throw 'Snapshot has missing or invalid metrics.'
    }
    $second = Wait-ForSnapshot -After $first.generated_at -Timeout 90
    if ($second.generated_at -le $first.generated_at) { throw 'Snapshot time did not advance.' }
    Write-Host 'LocalService generated valid initial and recurring Windows snapshots.'
} finally {
    & $installer -Uninstall
}
if ((Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $root)) {
    throw 'Uninstall left a task or directory behind.'
}
