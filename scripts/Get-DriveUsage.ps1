[CmdletBinding()]
param(
    [ValidatePattern('^([A-Za-z]:?)?$')]
    [string]$Drive = '',
    [ValidateRange(5, 50)]
    [int]$Top = 15,
    [ValidateRange(5, 300)]
    [int]$MaxSeconds = 90
)

if ($env:PROCESSOR_ARCHITEW6432 -and $PSCommandPath -and
    (Test-Path "$env:WINDIR\sysnative\WindowsPowerShell\v1.0\powershell.exe")) {
    $relaunch = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Top', $Top, '-MaxSeconds', $MaxSeconds)
    if ($Drive) { $relaunch += @('-Drive', $Drive) }
    & "$env:WINDIR\sysnative\WindowsPowerShell\v1.0\powershell.exe" @relaunch
    exit $LASTEXITCODE
}

$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference    = 'SilentlyContinue'
$Version               = '1.0'
$clock                 = [Diagnostics.Stopwatch]::StartNew()

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1TB) { return '{0:N2} TB' -f ($Bytes / 1TB) }
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    return '{0:N0} MB' -f ($Bytes / 1MB)
}

$synced = @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\SyncRootManager' | ForEach-Object {
    $k = Get-Item "Registry::$($_.Name)\UserSyncRoots"
    if ($k) { foreach ($n in $k.GetValueNames()) { "$($k.GetValue($n))".TrimEnd('\') } }
} | Where-Object { $_ } | Select-Object -Unique)
function Test-Synced([string]$Folder) {
    if ($Folder -match '^[A-Za-z]:\\Users\\[^\\]+\\OneDrive( - [^\\]+)?(\\|$)') { return $true }
    foreach ($s in $synced) { if ("$Folder\".StartsWith("$s\", [StringComparison]::OrdinalIgnoreCase)) { return $true } }
    return $false
}

function Read-Drive([string]$Root, [double]$Until, [int]$Keep) {
    $long = '\\?\' + $Root
    $path = New-Object System.Collections.Generic.List[string]
    $own  = New-Object System.Collections.Generic.List[long]
    $up   = New-Object System.Collections.Generic.List[int]
    $from = New-Object System.Collections.Generic.List[int]
    $big  = New-Object System.Collections.Generic.List[object]
    $denied = New-Object System.Collections.Generic.List[string]
    $r = @{ Files = 0; CloudFiles = 0; CloudBytes = [long]0; Links = 0; Stopped = $false; Denied = $denied
            Path = $path; Total = $null; Up = $up; Big = $big; Unfinished = @(); NotStarted = @() }
    [long]$floor = 0

    $cloud = 0x441000
    $link  = [int][IO.FileAttributes]::ReparsePoint
    $tick  = 0

    $path.Add($long); $own.Add(0); $up.Add(-1); $from.Add(0)
    $stack = New-Object System.Collections.Generic.Stack[int]
    $stack.Push(0)
    $firstLevel = @()

    while ($stack.Count) {
        if ($clock.Elapsed.TotalSeconds -ge $Until) { $r.Stopped = $true; break }
        $at = $stack.Pop()
        [long]$sum = 0
        $kids = New-Object System.Collections.Generic.List[string]
        try {
            foreach ($e in (New-Object IO.DirectoryInfo $path[$at]).EnumerateFileSystemInfos()) {
                $attr = [int]$e.Attributes
                if ($attr -band 16) {
                    if ($attr -band $link) {
                        $plain = $e.FullName.Substring(4)
                        if (-not (Test-Synced $plain) -or (New-Object IO.DirectoryInfo $plain).LinkType) { $r.Links++; continue }
                    }
                    if ($attr -band 0x40000) { $r.CloudFiles++; continue }
                    $kids.Add($e.FullName)
                }
                else {
                    $r.Files++
                    [long]$size = $e.Length
                    if ($attr -band $cloud) { $r.CloudFiles++; $r.CloudBytes += $size; continue }
                    $sum += $size
                    if ($size -gt $floor) {
                        $big.Add([pscustomobject]@{ Size = $size; Path = $e.FullName.Substring(4); Date = $e.LastWriteTime })
                        if ($big.Count -ge $Keep * 4) {
                            $best = @($big | Sort-Object Size -Descending | Select-Object -First $Keep)
                            $big.Clear(); foreach ($b in $best) { $big.Add($b) }
                            $floor = $best[-1].Size
                        }
                    }
                    if ((++$tick -band 1023) -eq 0 -and $clock.Elapsed.TotalSeconds -ge $Until) { $r.Stopped = $true; break }
                }
            }
        } catch { $denied.Add($path[$at].Substring(4)) }
        $own[$at] = $sum
        if ($r.Stopped) { $stack.Push($at); break }

        if ($at -eq 0) {
            $kids = @($kids | Sort-Object @{ e = {
                switch -Regex ([IO.Path]::GetFileName($_)) {
                    '^Users$'                       { 6; break }
                    '^(ProgramData|\$Recycle\.Bin)$' { 5; break }
                    '^Program Files'                { 2; break }
                    '^Windows$'                     { 0; break }
                    default                         { 4 }
                } } }, @{ e = { $_ }; Descending = $true })
        }
        foreach ($k in $kids) {
            $id = $path.Count
            $path.Add($k); $own.Add(0); $up.Add($at)
            if ($at -eq 0) { $from.Add($id); $firstLevel += $id } else { $from.Add($from[$at]) }
            $stack.Push($id)
        }
    }

    if ($r.Stopped) {
        $left = @($stack | ForEach-Object { $from[$_] } | Select-Object -Unique)
        $r.NotStarted = @($left | Where-Object { $stack.Contains($_) } | ForEach-Object { $path[$_].Substring(4) })
        $r.Unfinished = @($left | Where-Object { -not $stack.Contains($_) } | ForEach-Object { $path[$_].Substring(4) })
    }

    $total = $own.ToArray()
    for ($i = $total.Length - 1; $i -gt 0; $i--) { $total[$up[$i]] += $total[$i] }
    $r.Total = $total
    return $r
}

$letter = $Drive.TrimEnd(':').ToUpper()
$disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType = 3' | Sort-Object { $_.DeviceID -ne $env:SystemDrive }, DeviceID)
$found = ($disks | ForEach-Object { $_.DeviceID }) -join ', '
if ($letter) { $disks = @($disks | Where-Object { $_.DeviceID -eq "${letter}:" }) }

$head = "Drive Usage v$Version (read-only) | $env:COMPUTERNAME | $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
if (-not $disks.Count) {
    Write-Output $head
    Write-Output ''
    Write-Output "VERDICT: NOTHING READ. $(if ($letter) { "${letter}: is not a fixed drive on this PC. Fixed drives: $found" } else { 'No fixed drive was found.' })"
    exit 0
}

$verdicts = @(); $summary = @(); $stoppedEarly = $false
$body = New-Object System.Collections.Generic.List[string]
$readable = @($disks | Where-Object { $_.Size })
$toDo = $readable.Count

foreach ($d in $disks) {
    $id = $d.DeviceID
    if (-not $d.Size) {
        $verdicts += "$id CANNOT BE READ (locked by BitLocker, or not formatted)"
        continue
    }
    $pct = [math]::Round($d.FreeSpace / $d.Size * 100)
    $state =
        if ($d.FreeSpace -lt 5GB -or ($pct -lt 5 -and $d.FreeSpace -lt 20GB)) { 'ALMOST FULL' }
        elseif ($pct -lt 15 -and $d.FreeSpace -lt 50GB) { 'LOW' }
        else { 'OK' }
    $summary += '  {0,-4} {1,10} free of {2,10}  ({3}% free)  {4} {5}' -f $id, (Format-Size $d.FreeSpace), (Format-Size $d.Size), $pct, $d.FileSystem, $d.VolumeName
    $verdicts += "$id $state, $(Format-Size $d.FreeSpace) free ($pct%)"

    $now = $clock.Elapsed.TotalSeconds
    $until = $now + [math]::Max(1, ($MaxSeconds - $now) / $toDo)
    $toDo--
    $r = Read-Drive "$id\" $until $Top
    if ($r.Stopped) { $stoppedEarly = $true }
    $atLeast = if ($r.Stopped) { 'at least ' } else { '' }
    $used = $d.Size - $d.FreeSpace

    $body.Add(''); $body.Add("==== $id ====")
    $body.Add(('Read {0:N0} files in {1:N0} folders: {2}{3} of {4} used.' -f $r.Files, $r.Path.Count, $atLeast, (Format-Size $r.Total[0]), (Format-Size $used)))
    if ($r.Stopped) {
        $body.Add("STOPPED EARLY at the time limit. Sizes below are the least they can be.")
        if ($r.Unfinished.Count) { $body.Add('  Partly read: ' + ($r.Unfinished -join ', ')) }
        if ($r.NotStarted.Count) { $body.Add('  Not started: ' + (@($r.NotStarted | Select-Object -Last 8) -join ', ') + $(if ($r.NotStarted.Count -gt 8) { " and $($r.NotStarted.Count - 8) more" })) }
    }

    $total = $r.Total
    $largestKid = New-Object 'long[]' $total.Length
    for ($i = 1; $i -lt $total.Length; $i++) { $p = $r.Up[$i]; if ($total[$i] -gt $largestKid[$p]) { $largestKid[$p] = $total[$i] } }
    $pick = for ($i = 1; $i -lt $total.Length; $i++) {
        if ($total[$i] -ge 100MB -and $largestKid[$i] -lt 0.9 * $total[$i]) { [pscustomobject]@{ Size = $total[$i]; Path = $r.Path[$i].Substring(4) } }
    }
    $body.Add(''); $body.Add('Largest folders (each includes what is inside it, so they overlap)')
    $rows = @($pick | Sort-Object Size -Descending | Select-Object -First $Top)
    foreach ($f in $rows) { $body.Add(('  {0,10}  {1}' -f (Format-Size $f.Size), $f.Path)) }
    if (-not $rows.Count) { $body.Add('  None over 100 MB.') }

    $body.Add(''); $body.Add('Largest files (date last changed)')
    $rows = @($r.Big | Where-Object { $_.Size -ge 50MB } | Sort-Object Size -Descending | Select-Object -First $Top)
    foreach ($f in $rows) { $body.Add(('  {0,10}  {1:yyyy-MM-dd}  {2}' -f (Format-Size $f.Size), $f.Date, $f.Path)) }
    if (-not $rows.Count) { $body.Add('  None over 50 MB.') }

    $e = [regex]::Escape("$id\")
    $places = [ordered]@{
        'Recycle Bin, everyone''s'         = "^$e\`$Recycle\.Bin$"
        'Downloads folders'                = "^${e}Users\\[^\\]+\\Downloads$"
        'Temporary files'                  = "^$e(Windows\\Temp|Temp|Users\\[^\\]+\\AppData\\Local\\Temp)$"
        'Windows Update downloads'         = "^${e}Windows\\SoftwareDistribution\\Download$"
        'Previous Windows and upgrade'     = "^$e(Windows\.old|\`$WINDOWS\.~BT|\`$Windows\.~WS)$"
        'Crash dumps'                      = "^$e(Windows\\(Minidump|LiveKernelReports)|ProgramData\\Microsoft\\Windows\\WER|Users\\[^\\]+\\AppData\\Local\\CrashDumps)$"
        'Outlook data in AppData'          = "^${e}Users\\[^\\]+\\AppData\\Local\\Microsoft\\Outlook$"
    }
    $sums = [ordered]@{}; foreach ($k in $places.Keys) { $sums[$k] = [long]0 }
    for ($i = 1; $i -lt $total.Length; $i++) {
        if ($total[$i] -lt 1MB) { continue }
        $short = $r.Path[$i].Substring(4)
        foreach ($k in $places.Keys) { if ($short -match $places[$k]) { $sums[$k] += $total[$i]; break } }
    }
    $body.Add(''); $body.Add('Usual places to look (100 MB or more)')
    $shown = 0
    foreach ($k in $sums.Keys) { if ($sums[$k] -ge 100MB) { $body.Add(('  {0,10}  {1}' -f (Format-Size $sums[$k]), $k)); $shown++ } }
    foreach ($name in 'hiberfil.sys', 'pagefile.sys', 'swapfile.sys', 'Windows\MEMORY.DMP') {
        $f = New-Object IO.FileInfo "$id\$name"
        if ($f.Exists -and $f.Length -ge 100MB) {
            $what = @{ 'hiberfil.sys' = 'hiberfil.sys (sleep and fast startup)'; 'pagefile.sys' = 'pagefile.sys (Windows sizes it itself)' }[$name]
            $body.Add(('  {0,10}  {1}' -f (Format-Size $f.Length), $(if ($what) { $what } else { $name }))); $shown++
        }
    }
    if (-not $shown) { $body.Add('  None.') }

    $body.Add(''); $body.Add('Left out')
    $body.Add(('  Cloud-only files: {0:N0}, {1} online, taking no space here.' -f $r.CloudFiles, (Format-Size $r.CloudBytes)))
    $body.Add(('  Links not followed: {0:N0}' -f $r.Links))
    $body.Add(('  Folders it could not read: {0:N0}' -f $r.Denied.Count))
    foreach ($x in ($r.Denied | Select-Object -First 5)) { $body.Add("    $x") }
    if ($r.Denied.Count -gt 5) { $body.Add("    and $($r.Denied.Count - 5) more") }
    $gap = $used - $total[0]
    if (-not $r.Stopped -and $gap -gt 5GB) {
        $body.Add("  $(Format-Size $gap) is used but not in any file it could see: restore points, folders it could not read, or the file system itself.")
    }
}

Write-Output $head
Write-Output ''
Write-Output ('VERDICT: ' + ($verdicts -join '; ') + '.')
if ($stoppedEarly) { Write-Output "         Stopped early at the $MaxSeconds-second limit, so the sizes are not complete." }
Write-Output ''
Write-Output 'DRIVES'
$summary | Write-Output
$body | Write-Output
Write-Output ''
Write-Output 'CANNOT SEE'
if ([Security.Principal.WindowsIdentity]::GetCurrent().Name -notmatch '\\SYSTEM$' -and
    -not (New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Output '  This ran as a normal user, so other people''s folders and some of Windows are missing.'
}
Write-Output '  Space used by restore points. Network drives, and drives mapped by a user.'
Write-Output '  The Windows folder reads larger than it is: Windows lists some files in two places.'
Write-Output '  Compressed files count at full size.'
Write-Output ''
Write-Output ("End of Drive Usage, {0:N0} seconds. Nothing was changed or deleted." -f $clock.Elapsed.TotalSeconds)
exit 0
