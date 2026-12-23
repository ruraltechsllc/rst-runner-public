[CmdletBinding()]
param(
    [ValidateRange(5, 60)]
    [int]$SampleSeconds = 10,
    [ValidateRange(3, 15)]
    [int]$Top = 5
)

if ($env:PROCESSOR_ARCHITEW6432 -and $PSCommandPath -and
    (Test-Path "$env:WINDIR\sysnative\WindowsPowerShell\v1.0\powershell.exe")) {
    & "$env:WINDIR\sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath -SampleSeconds $SampleSeconds -Top $Top
    exit $LASTEXITCODE
}

$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference    = 'SilentlyContinue'
$Version               = '1.0'

$findings = New-Object System.Collections.Generic.List[object]
function Add-Finding([int]$Weight, [string]$Text) { $findings.Add([pscustomobject]@{ Weight = $Weight; Text = $Text }) }

$facts   = New-Object System.Collections.Generic.List[string]
$notRead = New-Object System.Collections.Generic.List[string]
function Add-Fact([string]$Name, [string]$Text) { $facts.Add(('  {0,-13} {1}' -f $Name, $Text)) }

$plain = @{
    'MsMpEng' = 'Microsoft Defender scanning'; 'TiWorker' = 'Windows Update installing'; 'TrustedInstaller' = 'Windows Update installing'
    'MoUsoCoreWorker' = 'Windows Update checking'; 'SearchIndexer' = 'Windows Search indexing'; 'SearchProtocolHost' = 'Windows Search indexing'
    'CompatTelRunner' = 'Windows compatibility check'; 'WmiPrvSE' = 'a management tool asking Windows questions'; 'dwm' = 'drawing the screen'
    'OneDrive' = 'OneDrive syncing'; 'msedgewebview2' = 'web parts inside Teams, Outlook and others'; 'vmmem' = 'a virtual machine'; 'vmmemWSL' = 'Linux on Windows'
    'Memory Compression' = 'Windows squeezing memory to fit'; 'svchost' = 'Windows services'; 'System' = 'Windows itself and drivers'
}
function Format-Program([string]$Name) { if ($plain[$Name]) { "$Name ($($plain[$Name]))" } else { $Name } }

$cs    = Get-CimInstance Win32_ComputerSystem
$os    = Get-CimInstance Win32_OperatingSystem
$cpu   = Get-CimInstance Win32_Processor | Select-Object -First 1
$cores = [math]::Max(1, [int]$cs.NumberOfLogicalProcessors)

$fields = 'ProcessId', 'Name', 'CreationDate', 'KernelModeTime', 'UserModeTime', 'ReadTransferCount', 'WriteTransferCount', 'WorkingSetSize'
$counters = '\Processor(_Total)\% Processor Time', '\Processor Information(_Total)\% Processor Performance',
            '\System\Processor Queue Length', '\Memory\Available MBytes', '\Memory\Committed Bytes', '\Memory\Pages Input/sec',
            '\PhysicalDisk(*)\% Idle Time', '\PhysicalDisk(*)\Avg. Disk sec/Transfer', '\PhysicalDisk(*)\Disk Bytes/sec'

$watch  = [Diagnostics.Stopwatch]::StartNew()
$before = @{}
foreach ($p in (Get-CimInstance Win32_Process -Property $fields)) { $before["$($p.ProcessId)|$($p.CreationDate)"] = $p }
$startAt = $watch.Elapsed.TotalSeconds
$samples = @(Get-Counter -Counter $counters -SampleInterval 1 -MaxSamples $SampleSeconds)
$left = $SampleSeconds - ($watch.Elapsed.TotalSeconds - $startAt)
if ($left -gt 0) { Start-Sleep -Milliseconds ([int]($left * 1000)) }
$after   = @(Get-CimInstance Win32_Process -Property $fields)
$seconds = $watch.Elapsed.TotalSeconds - $startAt

function Get-Values([string]$Counter, [string]$Instance = '*') {
    @($samples | ForEach-Object { $_.CounterSamples } |
        Where-Object { $_.Path -like "*\$Counter" -and $_.InstanceName -like $Instance -and $_.Status -eq 0 } |
        ForEach-Object { [double]$_.CookedValue })
}
function Get-Average($Values) { [double]($Values | Measure-Object -Average).Average }

$programs = @($after | Where-Object { $_.ProcessId -ne 0 -and $_.ProcessId -ne $PID } | ForEach-Object {
    $b = $before["$($_.ProcessId)|$($_.CreationDate)"]
    $busy = 0; $io = 0
    if ($b) {
        $busy = ([double]$_.KernelModeTime + $_.UserModeTime - $b.KernelModeTime - $b.UserModeTime) / 1e7
        $io   = [double]$_.ReadTransferCount + $_.WriteTransferCount - $b.ReadTransferCount - $b.WriteTransferCount
    }
    [pscustomobject]@{ Name = ($_.Name -replace '\.exe$'); Cpu = [math]::Max(0, $busy) / $seconds / $cores * 100; Io = [math]::Max(0, $io) / $seconds; Mem = [double]$_.WorkingSetSize }
} | Group-Object Name | ForEach-Object {
    [pscustomobject]@{
        Name  = $_.Name
        Count = $_.Count
        Cpu   = ($_.Group | Measure-Object Cpu -Sum).Sum
        Io    = ($_.Group | Measure-Object Io -Sum).Sum
        Mem   = ($_.Group | Measure-Object Mem -Sum).Sum
    }
})
$topCpu = @($programs | Where-Object { $_.Cpu -ge 0.5 }  | Sort-Object Cpu -Descending | Select-Object -First $Top)
$topMem = @($programs | Sort-Object Mem -Descending | Select-Object -First $Top)
$topIo  = @($programs | Where-Object { $_.Io -ge 100KB } | Sort-Object Io -Descending | Select-Object -First $Top)

$load = Get-Values 'Processor(_Total)\% Processor Time'
if ($load.Count) {
    $cpuNow = Get-Average $load
    $peak   = ($load | Measure-Object -Maximum).Maximum
    $queue  = Get-Average (Get-Values 'System\Processor Queue Length')
    $speed  = Get-Average (Get-Values 'Processor Information(_Total)\% Processor Performance')
    Add-Fact 'Processor' ('{0:N0}% busy, peak {1:N0}% | {2}, {3} threads' -f $cpuNow, $peak, ("$($cpu.Name)".Trim() -replace '\s+', ' '), $cores)
    $who = if ($topCpu.Count) { " Top program: $(Format-Program $topCpu[0].Name), $([math]::Round($topCpu[0].Cpu))%." } else { '' }
    if     ($cpuNow -ge 85) { Add-Finding 95 ('The processor is maxed out: {0:N0}% busy.{1}' -f $cpuNow, $who) }
    elseif ($cpuNow -ge 60) { Add-Finding 70 ('The processor is busy: {0:N0}%.{1}' -f $cpuNow, $who) }
    elseif ($queue -gt 2 * $cores) { Add-Finding 60 ('Work is waiting for the processor ({0:N0} in line).{1}' -f $queue, $who) }
    $stuck = $topCpu | Where-Object { $_.Name -ne 'System' -and $_.Cpu * $cores / 100 -ge 0.9 -and $_.Cpu * $cores / 100 -le 1.1 } | Select-Object -First 1
    if ($stuck -and $cpuNow -lt 60) { Add-Finding 45 "$(Format-Program $stuck.Name) is using one whole processor core. If that lasts, it may be stuck." }
    if ($speed -gt 0 -and $speed -lt 70 -and $cpuNow -ge 50) { Add-Finding 85 ('The processor is busy but held to {0:N0}% of its rated speed. Heat, a weak charger or a power-saving mode does that.' -f $speed) }
}
else {
    $one = [double]$cpu.LoadPercentage
    Add-Fact 'Processor' ('{0:N0}% busy (one reading)' -f $one)
    if ($one -ge 85) { Add-Finding 80 ('The processor looks maxed out: {0:N0}% in one reading.' -f $one) }
    $notRead.Add('Performance counters did not answer, so disk activity is missing. "lodctr /R" as an administrator rebuilds them.')
}

$totalGB = [double]$os.TotalVisibleMemorySize / 1MB
$free    = Get-Values 'Memory\Available MBytes'
$freeGB  = if ($free.Count) { (Get-Average $free) / 1024 } else { [double]$os.FreePhysicalMemory / 1MB }
$freePct = if ($totalGB) { $freeGB / $totalGB * 100 } else { 100 }
$commitGB = ([double]$os.TotalVirtualMemorySize - $os.FreeVirtualMemory) / 1MB
$paging  = Get-Average (Get-Values 'Memory\Pages Input/sec')
Add-Fact 'Memory' ('{0:N1} GB free of {1:N1} GB | programs have asked for {2:N1} GB' -f $freeGB, $totalGB, $commitGB)
$who = if ($topMem.Count) { " Biggest: $(Format-Program $topMem[0].Name), $([math]::Round($topMem[0].Mem / 1GB, 1)) GB." } else { '' }
if     ($freePct -lt 5 -or $freeGB -lt 0.4) { Add-Finding 92 ('Memory is nearly gone: {0:N1} GB free of {1:N1}.{2}' -f $freeGB, $totalGB, $who) }
elseif ($freePct -lt 12) { Add-Finding 72 ('Memory is tight: {0:N1} GB free of {1:N1}.{2}' -f $freeGB, $totalGB, $who) }
if ($paging -gt 1000 -and $freePct -lt 20) { Add-Finding 88 ('Windows keeps swapping memory to the disk ({0:N0} pages a second). Closing programs helps now; more memory fixes it.' -f $paging) }
elseif ($commitGB -gt $totalGB) { Add-Finding 55 ('Programs have asked for {0:N1} GB and the PC has {1:N1}. It has outgrown its memory at this workload.' -f $commitGB, $totalGB) }
if ($totalGB -lt 7) { Add-Finding 65 ('Only {0:N0} GB of memory is installed. Windows 11 with Office and a browser wants 16.' -f [math]::Ceiling($totalGB)) }

$sys = "$env:SystemDrive"
$sysDisk = $null; $sysPhysical = $null
$part = Get-Partition -DriveLetter $sys.Substring(0, 1) -ErrorAction SilentlyContinue
if ($part) {
    $sysDisk = $part.DiskNumber
    $sysPhysical = Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { "$($_.DeviceId)" -eq "$sysDisk" } | Select-Object -First 1
}
$isHdd = "$($sysPhysical.MediaType)" -eq 'HDD'

$diskNames = @($samples | Select-Object -First 1 | ForEach-Object { $_.CounterSamples } |
    Where-Object { $_.Path -like '*% Idle Time' -and $_.InstanceName -ne '_total' } | ForEach-Object { $_.InstanceName })
foreach ($name in $diskNames) {
    $like   = [Management.Automation.WildcardPattern]::Escape($name)
    $active = [math]::Min(100, [math]::Max(0, 100 - (Get-Average (Get-Values '% Idle Time' $like))))
    $wait   = (Get-Average (Get-Values 'Avg. Disk sec/Transfer' $like)) * 1000
    $rate   = (Get-Average (Get-Values 'Disk Bytes/sec' $like)) / 1MB
    $label  = $name -replace '^\d+\s*', ''
    if (-not $label) { $label = "disk $name" }
    Add-Fact 'Disk activity' ('{0} {1:N0}% busy, {2:N1} ms per request, {3:N1} MB/s' -f $label.ToUpper(), $active, $wait, $rate)
    $isSys = $label -like "*$sys*"
    $who = if ($topIo.Count) { " Reading and writing the most: $(Format-Program $topIo[0].Name)." } else { '' }
    if     ($active -ge 85) { Add-Finding $(if ($isSys) { 93 } else { 60 }) ('Drive {0} is maxed out: {1:N0}% busy.{2}' -f $label.ToUpper(), $active, $who) }
    elseif ($active -ge 50) { Add-Finding $(if ($isSys) { 68 } else { 40 }) ('Drive {0} is busy: {1:N0}%.{2}' -f $label.ToUpper(), $active, $who) }
    if ($wait -ge 50 -and $active -ge 10) { Add-Finding $(if ($isSys) { 82 } else { 50 }) ('Drive {0} answers slowly: {1:N0} ms per request (a healthy SSD is under 5).' -f $label.ToUpper(), $wait) }
}

if ($sysPhysical) {
    $rel  = $sysPhysical | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
    $wear = if ($null -ne $rel.Wear) { ", wear $($rel.Wear)%" } else { '' }
    Add-Fact 'Windows drive' ('{0}, {1}, health {2}{3}' -f "$($sysPhysical.FriendlyName)".Trim(), $sysPhysical.MediaType, $sysPhysical.HealthStatus, $wear)
    if (-not $rel) { $notRead.Add('Drive wear: needs an administrator or SYSTEM, or the drive does not report it.') }
    if ("$($sysPhysical.HealthStatus)" -notin 'Healthy', '', 'Unknown') { Add-Finding 98 "Windows says its own drive is $($sysPhysical.HealthStatus). Check the backup first, then replace the drive." }
    if ($rel.Wear -ge 90) { Add-Finding 75 "The Windows drive is $($rel.Wear)% worn. Plan a replacement." }
    if ($isHdd) { Add-Finding 78 'Windows runs from a spinning hard disk, not an SSD. That alone makes a PC feel slow.' }
} else { $notRead.Add('Drive type and health: Windows did not say which disk it runs from.') }

$diskErrors = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = (Get-Date).AddDays(-7); Level = 1, 2, 3
        ProviderName = 'disk', 'Ntfs', 'Microsoft-Windows-Ntfs', 'storahci', 'stornvme' } -MaxEvents 200)
if ($diskErrors.Count) {
    $newest = $diskErrors[0]
    Add-Fact 'Disk errors' ('{0} in 7 days, newest {1:MM/dd HH:mm} ({2} {3})' -f $diskErrors.Count, $newest.TimeCreated, $newest.ProviderName, $newest.Id)
    Add-Finding $(if ($diskErrors.Count -ge 5) { 83 } else { 48 }) "$($diskErrors.Count) disk error(s) or warning(s) in 7 days. A failing drive or cable makes everything wait. It may be a USB drive; check which one."
} else { Add-Fact 'Disk errors' 'none in 7 days' }

$c = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID = '$sys'"
if ($c.Size) {
    $pct = [math]::Round($c.FreeSpace / $c.Size * 100)
    Add-Fact 'Free space' ('{0} {1:N0} GB free of {2:N0} GB ({3}%)' -f $sys, ($c.FreeSpace / 1GB), ($c.Size / 1GB), $pct)
    if ($c.FreeSpace -lt 5GB -or ($pct -lt 5 -and $c.FreeSpace -lt 20GB)) { Add-Finding 90 ('Drive {0} is almost full: {1:N1} GB free. Run Get-DriveUsage to see what fills it.' -f $sys, ($c.FreeSpace / 1GB)) }
    elseif ($pct -lt 15 -and $c.FreeSpace -lt 50GB) { Add-Finding 52 ('Drive {0} is low: {1:N0} GB free ({2}%).' -f $sys, ($c.FreeSpace / 1GB), $pct) }
}

$days = ((Get-Date) - $os.LastBootUpTime).TotalDays
Add-Fact 'Last restart' ('{0:yyyy-MM-dd HH:mm}, {1:N1} days ago' -f $os.LastBootUpTime, $days)
if ($days -ge 14) { Add-Finding $(if ($days -ge 30) { 58 } else { 46 }) ('No restart in {0:N0} days. Shut down does not count when fast startup is on; choose Restart.' -f $days) }

$why = @()
if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $why += 'Windows Update' }
if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $why += 'Windows parts' }
$nameNow  = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName').ComputerName
$nameNext = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName').ComputerName
if ($nameNow -and $nameNext -and $nameNow -ne $nameNext) { $why += 'a new computer name' }
Add-Fact 'Restart due' $(if ($why.Count) { "yes, for $($why -join ', ')" } else { 'no' })
if ($why.Count) { Add-Finding 50 "A restart is waiting to finish ($($why -join ', ')). Do it before digging further." }

$battery = Get-CimInstance Win32_Battery | Select-Object -First 1
if ($battery) {
    $onBattery = $battery.BatteryStatus -eq 1
    Add-Fact 'Power' ('{0}, {1}% charged' -f $(if ($onBattery) { 'on battery' } else { 'plugged in' }), $battery.EstimatedChargeRemaining)
    if ($onBattery) { Add-Finding 35 'It is running on battery, which slows many laptops. Plug it in and compare.' }
}

$startup = New-Object System.Collections.Generic.List[string]
$hives = @(Get-ChildItem 'Registry::HKEY_USERS' | Where-Object { $_.PSChildName -match '^S-1-(5-21|12-1)-[\d-]+$' } | ForEach-Object { "Registry::HKEY_USERS\$($_.PSChildName)" })

function Test-TurnedOff([string]$Key, [string]$Name) {
    $item = Get-Item $Key
    $v = if ($item) { $item.GetValue($Name) }
    return ($v -is [byte[]] -and $v.Length -and ($v[0] -band 1))
}
$approved = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
$runKeys = @(
    @{ Key = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run';             Off = "HKLM:\$approved\Run" }
    @{ Key = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Off = "HKLM:\$approved\Run32" }
)
foreach ($h in $hives) { $runKeys += @{ Key = "$h\Software\Microsoft\Windows\CurrentVersion\Run"; Off = "$h\$approved\Run" } }
foreach ($k in $runKeys) {
    $item = Get-Item $k.Key
    if (-not $item) { continue }
    foreach ($n in $item.GetValueNames()) { if ($n -and -not (Test-TurnedOff $k.Off $n)) { $startup.Add($n) } }
}
$folders = @(@{ Path = "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp"; Off = "HKLM:\$approved\StartupFolder" })
foreach ($h in $hives) {
    $sid = Split-Path $h -Leaf
    $home1 = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid").ProfileImagePath
    if ($home1) { $folders += @{ Path = "$home1\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup"; Off = "$h\$approved\StartupFolder" } }
}
foreach ($f in $folders) {
    foreach ($file in (Get-ChildItem -LiteralPath $f.Path -File | Where-Object { $_.Name -ne 'desktop.ini' })) {
        if (-not (Test-TurnedOff $f.Off $file.Name)) { $startup.Add($file.BaseName) }
    }
}
$startup = @($startup | ForEach-Object { $_ -replace '_[0-9A-Fa-f]{16,}$' } | Sort-Object -Unique)
if ($startup.Count -ge 12) { Add-Finding 42 "$($startup.Count) programs start with Windows. Turning off the ones not needed makes sign-in faster." }

$ranked = @($findings | Sort-Object Weight -Descending)
$verdict =
    if (-not $ranked.Count) { "NOTHING SLOW RIGHT NOW. Run it again while it is slow, with a longer sample." }
    elseif ($ranked[0].Weight -ge 80) { "LIKELY CAUSE FOUND. $($ranked[0].Text)" }
    elseif ($ranked[0].Weight -ge 50) { "SOMETHING TO FIX. $($ranked[0].Text)" }
    else { 'NOTHING BIG RIGHT NOW. Small things are listed below.' }

Write-Output "Slow PC v$Version (read-only) | $env:COMPUTERNAME | $($cs.Manufacturer) $($cs.Model) | $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
Write-Output ''
Write-Output "VERDICT: $verdict"
Write-Output ''
Write-Output 'FLAGS, worst first'
$n = 1
foreach ($f in $ranked) { Write-Output "  $n. $($f.Text)"; $n++ }
if ($n -eq 1) { Write-Output '  Nothing flagged.' }
Write-Output ''
Write-Output ('NUMBERS, watched for {0:N0} seconds' -f $seconds)
$facts | Write-Output
Write-Output ''
Write-Output 'TOP PROGRAMS (all copies of a program added together)'
Write-Output '  Processor'
if ($topCpu.Count) { foreach ($p in $topCpu) { Write-Output ('    {0,6:N1}%    {1}{2}' -f $p.Cpu, (Format-Program $p.Name), $(if ($p.Count -gt 1) { " x$($p.Count)" })) } } else { Write-Output '    Nothing worth listing.' }
Write-Output '  Memory'
foreach ($p in $topMem) { Write-Output ('    {0,6:N1} GB  {1}{2}' -f ($p.Mem / 1GB), (Format-Program $p.Name), $(if ($p.Count -gt 1) { " x$($p.Count)" })) }
Write-Output '  Reading and writing (drives, network and between programs)'
if ($topIo.Count) { foreach ($p in $topIo) { Write-Output ('    {0,6:N1} MB/s {1}{2}' -f ($p.Io / 1MB), (Format-Program $p.Name), $(if ($p.Count -gt 1) { " x$($p.Count)" })) } } else { Write-Output '    Nothing worth listing.' }
Write-Output ''
Write-Output "STARTUP PROGRAMS turned on ($($startup.Count))"
if (-not $startup.Count) { Write-Output '  None found.' }
for ($i = 0; $i -lt $startup.Count; $i += 5) { Write-Output ('  ' + ($startup[$i..([math]::Min($i + 4, $startup.Count - 1))] -join ', ')) }
Write-Output ''
Write-Output 'CANNOT SEE'
foreach ($x in $notRead) { Write-Output "  $x" }
Write-Output "  Startup items of people who are not signed in (signed in now: $($hives.Count)), Store app startup, and scheduled tasks."
Write-Output '  Which window is frozen, browser tabs and add-ons, or a slow website or server.'
Write-Output ''
Write-Output 'End of Slow PC. Nothing was changed.'
exit 0
