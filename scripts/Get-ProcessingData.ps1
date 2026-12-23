[CmdletBinding()]
param(
    [int]$TopCount = 15,
    [ValidateRange(1, 60)]
    [int]$SampleInterval = 1
)

$cores = (Get-CimInstance -ClassName Win32_ComputerSystem).NumberOfLogicalProcessors

Write-Host ("CPU snapshot @ {0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) -ForegroundColor Cyan
Write-Host ("Logical processors: {0}" -f $cores)

try {
    $samples  = Get-Counter '\Processor(_Total)\% Processor Time' `
                    -SampleInterval 1 -MaxSamples 3 -ErrorAction Stop
    $cpuTotal = [math]::Round(
        ($samples.CounterSamples.CookedValue | Measure-Object -Average).Average, 2)
    Write-Host ("Total CPU usage: {0}%" -f $cpuTotal) -ForegroundColor Green
}
catch {
    Write-Warning "Could not read total CPU counter: $_"
}

try {
    $first = @{}
    foreach ($p in Get-Process -ErrorAction Stop) {
        if ($null -ne $p.CPU) { $first[$p.Id] = $p.CPU }
    }

    Start-Sleep -Seconds $SampleInterval

    $report = foreach ($p in Get-Process -ErrorAction Stop) {
        $prior = $first[$p.Id]
        if ($null -eq $prior -or $null -eq $p.CPU) { continue }

        $cpuPercent = ($p.CPU - $prior) / ($SampleInterval * $cores) * 100
        if ($cpuPercent -lt 0) { $cpuPercent = 0 }

        [pscustomobject]@{
            ProcessName = $p.ProcessName
            ID          = $p.Id
            CPU_Percent = [math]::Round($cpuPercent, 2)
            CPU_Seconds = [math]::Round($p.CPU, 2)
            Memory_MB   = [math]::Round($p.WorkingSet64 / 1MB, 2)
        }
    }

    $report |
        Sort-Object CPU_Percent -Descending |
        Select-Object -First $TopCount |
        Format-Table -AutoSize
}
catch {
    Write-Error "Error retrieving process information: $_"
}

try {
    $queueLength = (Get-Counter '\System\Processor Queue Length' -ErrorAction Stop).
                        CounterSamples.CookedValue
    $colour = if ($queueLength -gt (2 * $cores)) { 'Red' } else { 'Green' }
    Write-Host ("Processor Queue Length: {0}" -f $queueLength) -ForegroundColor $colour
}
catch {
    Write-Host "Error retrieving processor queue length: $_" -ForegroundColor Red
}
