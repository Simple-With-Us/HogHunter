#requires -version 5.1
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutputPath)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Convert-NvidiaReading([string]$Value) {
    [long]$parsed = 0
    if ([long]::TryParse($Value.Trim(), [ref]$parsed) -and $parsed -ge 0) { return $parsed }
    return $null
}

function Convert-NvidiaDecimal([string]$Value) {
    [double]$parsed = 0
    if ([double]::TryParse($Value.Trim(), [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed) -and
        $parsed -ge 0 -and -not [double]::IsInfinity($parsed)) { return $parsed }
    return $null
}

function Get-NvidiaResources {
    # Never load a program from a user's PATH in the scheduled task.
    $candidates = @(
        (Join-Path $env:SystemRoot 'System32\nvidia-smi.exe'),
        (Join-Path $env:ProgramFiles 'NVIDIA Corporation\NVSMI\nvidia-smi.exe')
    )
    $exe = $candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if (-not $exe) { return }

    $proc = New-Object System.Diagnostics.Process
    try {
        $proc.StartInfo.FileName = $exe
        $proc.StartInfo.Arguments = '--query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw --format=csv,noheader,nounits'
        $proc.StartInfo.UseShellExecute = $false
        $proc.StartInfo.CreateNoWindow = $true
        $proc.StartInfo.RedirectStandardOutput = $true
        $proc.StartInfo.RedirectStandardError = $true
        [void]$proc.Start()
        $output = $proc.StandardOutput.ReadToEndAsync()
        $stderr = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(5000)) {
            # This is the short-lived query subprocess, not a GPU worker.
            try { $proc.Kill() } catch { }
            return
        }
        if ($proc.ExitCode -ne 0 -or -not $output.Wait(1000) -or -not $stderr.Wait(1000)) { return }
        foreach ($line in ($output.Result -split '\r?\n')) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $cols = $line -split ','
            if ($cols.Count -ne 7) { continue }
            $index = Convert-NvidiaReading $cols[0]
            if ($null -eq $index -or $cols[1].Trim().Length -eq 0) { continue }
            $usage = Convert-NvidiaReading $cols[2]
            $used = Convert-NvidiaReading $cols[3]
            $total = Convert-NvidiaReading $cols[4]
            if ($null -ne $usage -and $usage -gt 100) { $usage = $null }
            if (-not $total -or $null -eq $used -or $used -gt $total) { $used = $null }
            [ordered]@{
                index = $index
                name = $cols[1].Trim()
                usage_percent = $usage
                memory_used_bytes = if ($null -ne $used) { $used * 1MB } else { $null }
                memory_total_bytes = if ($total) { $total * 1MB } else { $null }
                temperature_celsius = Convert-NvidiaDecimal $cols[5]
                power_watts = Convert-NvidiaDecimal $cols[6]
            }
        }
    } catch {
        # NVIDIA availability must not prevent CPU, memory, or disk reporting.
        Write-Verbose "NVIDIA counters unavailable: $($_.Exception.Message)"
    } finally {
        $proc.Dispose()
    }
}

# Use CIM class/property names rather than locale-specific Performance Monitor paths.
$processors = @(Get-CimInstance -ClassName Win32_Processor -OperationTimeoutSec 5)
if ($processors.Count -eq 0) { throw 'CPU inventory unavailable' }
$os = Get-CimInstance -ClassName Win32_OperatingSystem -OperationTimeoutSec 5
if ($os.TotalVisibleMemorySize -le 0 -or $os.FreePhysicalMemory -gt $os.TotalVisibleMemorySize) {
    throw 'Physical memory counters unavailable'
}
$cpuUsage = $null
try {
    $counter = Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -OperationTimeoutSec 5
    if ($null -ne $counter -and $null -ne $counter.PercentProcessorTime) {
        $cpuUsage = [Math]::Min(100, [int]$counter.PercentProcessorTime)
    }
} catch { Write-Verbose 'CPU utilization counter unavailable' }

$disks = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -OperationTimeoutSec 5 |
    Sort-Object DeviceID | ForEach-Object {
        if ($null -ne $_.Size -and $_.Size -gt 0 -and $null -ne $_.FreeSpace -and $_.FreeSpace -le $_.Size) {
            [ordered]@{ drive = $_.DeviceID; total_bytes = [long]$_.Size; free_bytes = [long]$_.FreeSpace }
        }
    })
$gpu = @(Get-NvidiaResources)
$snapshot = [ordered]@{
    schema_version = 1
    generated_at = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    host = $env:COMPUTERNAME
    os = $os.Caption
    cpu = [ordered]@{
        model = ($processors | ForEach-Object { $_.Name.Trim() } | Select-Object -Unique) -join ' / '
        logical_processors = [int](($processors | Measure-Object NumberOfLogicalProcessors -Sum).Sum)
        usage_percent = $cpuUsage
    }
    memory = [ordered]@{
        total_bytes = [long]$os.TotalVisibleMemorySize * 1KB
        available_bytes = [long]$os.FreePhysicalMemory * 1KB
    }
    disks = $disks
    gpus = $gpu
}

# Replace atomically on the same volume so readers see either complete sample.
$fullPath = [System.IO.Path]::GetFullPath($OutputPath)
$temp = Join-Path ([IO.Path]::GetDirectoryName($fullPath)) ('.snapshot-' + [Guid]::NewGuid().ToString('N') + '.tmp')
try {
    [IO.File]::WriteAllText($temp, ($snapshot | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
    if ([IO.File]::Exists($fullPath)) {
        [IO.File]::Replace($temp, $fullPath, [NullString]::Value)
    } else {
        [IO.File]::Move($temp, $fullPath)
    }
} finally {
    if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
}
