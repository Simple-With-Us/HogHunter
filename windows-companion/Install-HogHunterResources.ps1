#requires -version 5.1
#requires -RunAsAdministrator
[CmdletBinding()]
param([switch]$Uninstall)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$taskName = 'HogHunter Windows Resources'
$root = Join-Path $env:ProgramFiles 'HogHunter Windows Resources'
$collector = Join-Path $root 'Collect-HogHunterResources.ps1'
$data = Join-Path $root 'Data'
$snapshot = Join-Path $data 'snapshot.json'
$task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue

if ($Uninstall) {
    # The documented Tailscale Serve mapping is managed separately.
    if ($task) {
        Stop-ScheduledTask -TaskName $taskName -TaskPath '\'
        Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false
    }
    foreach ($path in @($collector, $snapshot)) {
        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path }
    }
    if ((Test-Path -LiteralPath $data -PathType Container) -and -not (Get-ChildItem -LiteralPath $data -Force)) {
        Remove-Item -LiteralPath $data
    }
    if ((Test-Path -LiteralPath $root -PathType Container) -and -not (Get-ChildItem -LiteralPath $root -Force)) {
        Remove-Item -LiteralPath $root
    }
    return
}

if (-not [Environment]::Is64BitProcess) { throw 'Open 64-bit Windows PowerShell as Administrator.' }
if ($task -or (Test-Path -LiteralPath $root)) {
    throw 'An install or leftover directory exists. Use the documented uninstall before reinstalling.'
}
$source = Join-Path $PSScriptRoot 'Collect-HogHunterResources.ps1'
if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw 'Extract both scripts into the same folder.' }

# Use an administrator-controlled script under Program Files. LocalService
# keeps the task separate from RDP and gives it no administrator privileges.
try {
    [void](New-Item -ItemType Directory -Path $root)
    [void](New-Item -ItemType Directory -Path $data)
    # The service identity may modify its snapshot directory, not the script.
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    & $icacls $data /grant '*S-1-5-19:(OI)(CI)M' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not grant LocalService access to the snapshot directory.' }
    Copy-Item -LiteralPath $source -Destination $collector
    Unblock-File -LiteralPath $collector
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = '-NoLogo -NoProfile -NonInteractive -File "{0}" -OutputPath "{1}"' -f $collector, $snapshot
    $action = New-ScheduledTaskAction -Execute $ps -WorkingDirectory $root -Argument $arguments
    # A repetition interval with no end duration is indefinite in Task Scheduler.
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Seconds 30)
    $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-19' -LogonType ServiceAccount
    $registration = @{
        TaskName = $taskName
        TaskPath = '\'
        Action = $action
        Trigger = $trigger
        Settings = $settings
        Principal = $principal
        Description = 'Once a minute, writes local CPU, memory, disk and optional NVIDIA readings for Hog Hunter.'
    }
    [void](Register-ScheduledTask @registration)
    Start-ScheduledTask -TaskName $taskName -TaskPath '\'
} catch {
    Write-Warning 'Install did not finish. Use the documented uninstall to clean up only HogHunter Windows Resources.'
    throw
}

Write-Host "Collector scheduled. Check the first sample before setting up Tailscale Serve: $snapshot"
