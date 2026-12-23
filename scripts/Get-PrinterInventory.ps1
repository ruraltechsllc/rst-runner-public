[CmdletBinding()]
param(
    [string]$PrinterFilter = '',
    [ValidateRange(1, 90)]
    [int]$EventDays = 3,
    [switch]$IncludeJobLog,
    [switch]$AllSettings
)

if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and $PSCommandPath -and
    (Test-Path "$env:WINDIR\sysnative\WindowsPowerShell\v1.0\powershell.exe")) {
    $relaunch = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    if ($PrinterFilter) { $relaunch += @('-PrinterFilter', $PrinterFilter) }
    $relaunch += @('-EventDays', $EventDays)
    if ($IncludeJobLog) { $relaunch += '-IncludeJobLog' }
    if ($AllSettings) { $relaunch += '-AllSettings' }
    & "$env:WINDIR\sysnative\WindowsPowerShell\v1.0\powershell.exe" @relaunch
    exit $LASTEXITCODE
}

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
$Version               = '1.1'

$filter = $PrinterFilter
if ("$env:PrinterFilter".Trim()) { $filter = "$env:PrinterFilter".Trim() }
$filter = $filter.Trim()
$eventDays = $EventDays
if ("$env:EventDays" -match '^\d+$' -and [int]$env:EventDays -gt 0) { $eventDays = [int]$env:EventDays }
$includeJobs = [bool]$IncludeJobLog
if ("$env:IncludeJobLog" -eq 'true') { $includeJobs = $true }
$showAll = [bool]$AllSettings
if ("$env:AllSettings" -eq 'true') { $showAll = $true }
$since = (Get-Date).AddDays(-$eventDays)

$flags = New-Object System.Collections.Generic.List[string]

function Write-Section([string]$Title) {
    Write-Output ''
    Write-Output ('=== ' + $Title + ' ' + ('=' * [Math]::Max(3, 72 - $Title.Length)))
}

function Out-Tbl {
    param([Parameter(ValueFromPipeline = $true)]$InputObject)
    begin   { $rows = @() }
    process { if ($null -ne $InputObject) { $rows += $InputObject } }
    end {
        if ($rows.Count -gt 0) { ($rows | Format-Table -AutoSize -Wrap | Out-String -Width 250).TrimEnd() }
        else { '(none)' }
    }
}

function Format-DriverVersion($v) {
    try {
        $n = [uint64]$v
        '{0}.{1}.{2}.{3}' -f (($n -shr 48) -band 0xffff), (($n -shr 32) -band 0xffff), (($n -shr 16) -band 0xffff), ($n -band 0xffff)
    } catch { "$v" }
}

function Get-PortKind($port, [string]$name) {
    if ($name -match '_pix$' -or $name -match 'localhost:21343') { return 'Printix' }
    if ($port -and $port.PrinterHostAddress) { return 'TCP/IP' }
    if ($name -match '^WSD' -or ($port -and "$($port.Description)" -match 'WSD')) { return 'WSD' }
    if ($name -match '^USB')            { return 'USB' }
    if ($name -match '^(LPT|COM)\d')    { return 'Local' }
    if ($name -match '^(PORTPROMPT|FILE|nul|SHRFAX|Microsoft\.PointAndPrint)') { return 'Virtual' }
    if ($name -match '^(https?|ipp)')   { return 'IPP' }
    if ($name -match '^\\\\')           { return 'Share' }
    if ($port -and $port.Description)   { return "$($port.Description)" }
    return 'Other'
}

function Invoke-Timed([scriptblock]$Block, [object[]]$ArgList, [int]$Seconds = 25) {
    $job = Start-Job -ScriptBlock $Block -ArgumentList $ArgList
    if (Wait-Job -Job $job -Timeout $Seconds) {
        $result = Receive-Job -Job $job -ErrorAction SilentlyContinue
        Remove-Job -Job $job -Force
        return $result
    }
    Stop-Job -Job $job
    Remove-Job -Job $job -Force
    return $null
}

Write-Output "RST Printer Inventory v$Version (read-only)"
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
$cs = Get-CimInstance Win32_ComputerSystem  -ErrorAction SilentlyContinue
$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue

Write-Section 'COMPUTER'
Write-Output ("Computer : {0} ({1} {2})" -f $env:COMPUTERNAME, $cs.Manufacturer, $cs.Model)
Write-Output ("Windows  : {0} {1}, build {2}.{3}" -f $os.Caption, $cv.DisplayVersion, $os.BuildNumber, $cv.UBR)
if ($os.LastBootUpTime) {
    $up = (Get-Date) - $os.LastBootUpTime
    Write-Output ("Up since : {0:ddd MM/dd h:mm tt} ({1:N1} days)" -f $os.LastBootUpTime, $up.TotalDays)
}
Write-Output ("Run at   : {0:ddd MM/dd/yyyy h:mm tt} (computer's local time)" -f (Get-Date))

$pending = @()
if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $pending += 'Windows servicing' }
if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $pending += 'Windows Update' }
$pfro = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
if ($pfro) { $pending += 'file renames (often harmless)' }
if ($pending.Count) {
    Write-Output ("Reboot   : PENDING ({0})" -f ($pending -join ', '))
    if ($pending -contains 'Windows servicing' -or $pending -contains 'Windows Update') { $flags.Add('Reboot pending (Windows servicing or Update).') }
} else {
    Write-Output 'Reboot   : none pending'
}

$signedIn = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction SilentlyContinue | ForEach-Object {
    $o = Invoke-CimMethod -InputObject $_ -MethodName GetOwner -ErrorAction SilentlyContinue
    if ($o -and $o.User) { "$($o.Domain)\$($o.User)" }
} | Sort-Object -Unique)
Write-Output ("Signed in: {0}" -f $(if ($signedIn.Count) { $signedIn -join ', ' } else { 'nobody' }))

Write-Section 'SPOOLER AND LOGS'
$sp = Get-Service -Name Spooler -ErrorAction SilentlyContinue
if (-not $sp) {
    Write-Output 'Print spooler service not found.'
    exit 1
}
$spProc = Get-CimInstance Win32_Process -Filter "Name='spoolsv.exe'" -ErrorAction SilentlyContinue | Select-Object -First 1
$spSince = if ($spProc) { '{0:ddd MM/dd h:mm tt}' -f $spProc.CreationDate } else { '-' }
Write-Output ("Spooler  : {0}, start {1}, running since {2}" -f $sp.Status, $sp.StartType, $spSince)
if ($sp.Status -ne 'Running') { $flags.Add("Print spooler is $($sp.Status).") }

foreach ($logName in 'Microsoft-Windows-PrintService/Admin', 'Microsoft-Windows-PrintService/Operational') {
    $l = Get-WinEvent -ListLog $logName -ErrorAction SilentlyContinue
    if ($l) { Write-Output ("{0}: enabled={1}, records={2}" -f $logName, $l.IsEnabled, $l.RecordCount) }
}
$opLog = Get-WinEvent -ListLog 'Microsoft-Windows-PrintService/Operational' -ErrorAction SilentlyContinue
if ($opLog -and -not $opLog.IsEnabled) { $flags.Add('PrintService Operational log is off: the next bad print leaves no record of printer or job.') }

$allPrinters = @(Get-Printer -ErrorAction SilentlyContinue)
$printers = $allPrinters
if ($filter) { $printers = @($allPrinters | Where-Object { $_.Name -like "*$filter*" }) }

$ports = @{}
Get-PrinterPort -ErrorAction SilentlyContinue | ForEach-Object { $ports[$_.Name] = $_ }

$drivers = @{}
Get-PrinterDriver -ErrorAction SilentlyContinue | ForEach-Object { if (-not $drivers.ContainsKey($_.Name)) { $drivers[$_.Name] = $_ } }

$wmiPrinters = @{}
Get-CimInstance Win32_Printer -ErrorAction SilentlyContinue | ForEach-Object { $wmiPrinters[$_.Name] = $_ }

$errState = @{ 0 = 'Unknown'; 1 = 'Other'; 2 = 'OK'; 3 = 'Low paper'; 4 = 'No paper'; 5 = 'Low toner'; 6 = 'No toner'
               7 = 'Door open'; 8 = 'Jammed'; 9 = 'Offline'; 10 = 'Service requested'; 11 = 'Output bin full' }

Write-Section ("PRINTERS ({0}{1})" -f $printers.Count, $(if ($filter) { ", name contains '$filter'" } else { '' }))
$printers | ForEach-Object {
    $p     = $_
    $port  = $ports[$p.PortName]
    $kind  = Get-PortKind $port $p.PortName
    $w     = $wmiPrinters[$p.Name]
    $target = switch ($kind) {
        'TCP/IP' { '{0}:{1} SNMP={2}' -f $port.PrinterHostAddress, $port.PortNumber, $(if ($port.SNMPEnabled) { 'on' } else { 'off' }) }
        default  { '' }
    }
    $state = if ($w) { $errState[[int]$w.DetectedErrorState] } else { '' }
    if ($w -and $w.WorkOffline) { $state = "$state, set to work offline" }
    [pscustomobject]@{
        Name   = $p.Name
        Type   = $p.Type
        Share  = $(if ($p.Shared) { $p.ShareName } else { '' })
        Driver = $p.DriverName
        Port   = $p.PortName
        Kind   = $kind
        Target = $target
        Status = $state
        Jobs   = $p.JobCount
    }
} | Out-Tbl

foreach ($p in $printers) {
    $kind = Get-PortKind $ports[$p.PortName] $p.PortName
    if ($kind -eq 'WSD')     { $flags.Add("'$($p.Name)' is on a WSD port (unreliable; a direct TCP/IP port is our standard).") }
    if ($kind -eq 'Printix') { $flags.Add("'$($p.Name)' is on a Printix port.") }
    $w = $wmiPrinters[$p.Name]
    if ($w -and [int]$w.DetectedErrorState -notin 0, 2) {
        $flags.Add("'$($p.Name)' reports '$($errState[[int]$w.DetectedErrorState])' (with SNMP off this can be cosmetic; check before acting).")
    }
}

$byHost = $allPrinters | ForEach-Object {
    $port = $ports[$_.PortName]
    if ($port -and $port.PrinterHostAddress) { [pscustomobject]@{ Host = $port.PrinterHostAddress; Name = $_.Name } }
} | Group-Object Host | Where-Object Count -gt 1
foreach ($g in $byHost) { $flags.Add(("Several queues print to {0}: {1}." -f $g.Name, (($g.Group | ForEach-Object Name) -join ', '))) }

Write-Section 'PRINTER DEFAULTS AND INSTALLED OPTIONS (local printers)'
$perPrinter = {
    param($name, $showAll)
    $ticket = ''
    $props  = ''
    $all    = ''
    $left   = @()
    try {
        $cfg = Get-PrintConfiguration -PrinterName $name -ErrorAction Stop
        [xml]$x = $cfg.PrintTicketXML
        $ns = New-Object System.Xml.XmlNamespaceManager($x.NameTable)
        $ns.AddNamespace('psf', 'http://schemas.microsoft.com/windows/2003/08/printing/printschemaframework')
        $pairs = @(foreach ($f in $x.SelectNodes('/psf:PrintTicket/psf:Feature', $ns)) {
            $o = $f.SelectSingleNode('psf:Option', $ns)
            if ($o) { '{0}={1}' -f $f.GetAttribute('name'), $o.GetAttribute('name') }
        })
        $all = ($pairs -join '; ')
        $kept = @($pairs | Where-Object { $showAll -or $_ -match '^psk' -or
            ($_ -match '^[^=]*(InputBin|Tray|Duplex|Separator|Banner|Cover)' -and $_ -notmatch '[=:](None|Off|NotInstalled)$') })
        $ticket = ($kept -join '; ')
        $more = $pairs.Count - $kept.Count
        if ($more) { $left += "driver-private defaults: $more" }
    } catch { $ticket = 'could not read: ' + $_.Exception.Message }
    try {
        $pp = Get-PrinterProperty -PrinterName $name -ErrorAction Stop
        $blank = 0; $off = 0; $long = @()
        $props = @(foreach ($o in $pp) {
            $v = "$($o.Value)"
            if ($showAll) { }
            elseif (-not $v.Trim()) { $blank++; continue }
            elseif ($v -match '^(NotInstalled|NotAvailable|NotSupported|AutoConfig|disable|none)$') { $off++; continue }
            elseif ($v.Length -gt 200) { $long += $o.PropertyName; continue }
            '{0}={1}' -f $o.PropertyName, $v
        }) -join '; '
        if ($off)   { $left += "options off, automatic or not installed: $off" }
        if ($blank) { $left += "blank options: $blank" }
        if ($long)  { $left += "long values: $($long -join ', ')" }
    } catch { $props = 'could not read: ' + $_.Exception.Message }
    [pscustomobject]@{ Ticket = $ticket; Props = $props; All = $all; Left = ($left -join '; ') }
}

$localPrinters = @($printers | Where-Object { $_.Type -eq 'Local' })
if (-not $localPrinters.Count) { Write-Output '(none)' }
$leftOut = $false
foreach ($p in $localPrinters) {
    $r = Invoke-Timed -Block $perPrinter -ArgList @($p.Name, $showAll) -Seconds 25
    Write-Output ''
    Write-Output ("[{0}]" -f $p.Name)
    if (-not $r) {
        Write-Output '  Timed out after 25 seconds (printer or driver not answering).'
        $flags.Add("'$($p.Name)': settings read timed out.")
        continue
    }
    Write-Output ("  Defaults : {0}" -f $(if ($r.Ticket) { $r.Ticket } else { '(empty)' }))
    Write-Output ("  Options  : {0}" -f $(if ($r.Props)  { $r.Props }  else { '(none reported)' }))
    if ($r.Left) { Write-Output ("  Left out : {0}" -f $r.Left); $leftOut = $true }
    if ($r.All -match 'JobInputBin=(ns\d+:[^;]+)') {
        $flags.Add("'$($p.Name)': default tray uses a driver-private option ($($Matches[1])); psk:AutoSelect is the standard keyword.")
    }
}
if ($leftOut) { Write-Output ''; Write-Output 'To see what was left out, run again with AllSettings=true.' }

Write-Section 'DRIVERS'
$drivers.Values | Sort-Object Name | ForEach-Object {
    $dn = $_.Name
    [pscustomobject]@{
        Driver       = $dn
        Model        = $(if ($_.MajorVersion -eq 4) { 'v4' } elseif ($_.MajorVersion -eq 3) { 'v3' } else { "$($_.MajorVersion)" })
        Maker        = $_.Manufacturer
        Version      = Format-DriverVersion $_.DriverVersion
        Environment  = $_.PrinterEnvironment
        UsedBy       = (($allPrinters | Where-Object DriverName -eq $dn | ForEach-Object Name) -join ', ')
    }
} | Out-Tbl

Write-Section 'PORTS (real ports only)'
$ports.Values | Where-Object { (Get-PortKind $_ $_.Name) -notin 'Virtual', 'Local' } | Sort-Object Name | ForEach-Object {
    $pn   = $_.Name
    $kind = Get-PortKind $_ $pn
    $used = (($allPrinters | Where-Object PortName -eq $pn | ForEach-Object Name) -join ', ')
    if ($kind -eq 'TCP/IP' -and -not $used) { $flags.Add("TCP/IP port '$pn' ($($_.PrinterHostAddress)) has no printer on it (orphan).") }
    if ($kind -eq 'Printix' -and -not $used) { $flags.Add("Printix port '$pn' is left over with no printer.") }
    [pscustomobject]@{
        Port     = $pn
        Kind     = $kind
        Host     = $_.PrinterHostAddress
        Number   = $(if ($_.PortNumber) { $_.PortNumber } else { '' })
        Protocol = $(switch ($_.Protocol) { 1 { 'RAW' } 2 { 'LPR' } default { '' } })
        SNMP     = $(if ($kind -eq 'TCP/IP') { if ($_.SNMPEnabled) { 'on' } else { 'off' } } else { '' })
        UsedBy   = $used
    }
} | Out-Tbl

Write-Section 'PER-USER PRINTERS (users with a loaded profile)'
$profileNames = @{}
Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' -ErrorAction SilentlyContinue | ForEach-Object {
    $pp = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
    if ($pp.ProfileImagePath) { $profileNames[$_.PSChildName] = Split-Path $pp.ProfileImagePath -Leaf }
}
if (-not (Get-PSDrive -Name HKU -ErrorAction SilentlyContinue)) {
    New-PSDrive -Name HKU -PSProvider Registry -Root HKEY_USERS -ErrorAction SilentlyContinue | Out-Null
}
$allNames = @($allPrinters | ForEach-Object Name)
$userRows = foreach ($k in Get-ChildItem 'HKU:\' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^S-1-(5-21|12-1)-[\d-]+$' }) {
    $sid  = $k.PSChildName
    $who  = if ($profileNames[$sid]) { $profileNames[$sid] } else { $sid }
    $winKey = "HKU:\$sid\Software\Microsoft\Windows NT\CurrentVersion\Windows"
    $device = (Get-ItemProperty $winKey -Name Device -ErrorAction SilentlyContinue).Device
    $legacy = (Get-ItemProperty $winKey -Name LegacyDefaultPrinterMode -ErrorAction SilentlyContinue).LegacyDefaultPrinterMode
    $default = if ($device) { ($device -split ',')[0] } else { '' }
    $conns  = @(Get-ChildItem "HKU:\$sid\Printers\Connections" -ErrorAction SilentlyContinue | ForEach-Object { $_.PSChildName -replace ',', '\' })
    $dmUser = @((Get-Item "HKU:\$sid\Printers\DevModePerUser" -ErrorAction SilentlyContinue).Property)
    $dm2    = @((Get-Item "HKU:\$sid\Printers\DevModes2" -ErrorAction SilentlyContinue).Property)
    if ($default -and ($allNames -notcontains $default) -and ($conns -notcontains $default)) {
        $flags.Add("$who's default printer '$default' doesn't exist on this computer.")
    }
    [pscustomobject]@{
        User              = $who
        Default           = $default
        WindowsManagesDef = $(if ($legacy -eq 1) { 'no' } elseif ($null -eq $legacy) { '' } else { 'yes' })
        Connections       = ($conns -join ', ')
        SavedPerUser      = ((@($dmUser + $dm2) | Where-Object { $_ } | Sort-Object -Unique) -join ', ')
    }
}
$userRows | Out-Tbl
Write-Output '(Users who are not signed in are not shown: their profiles are not loaded.)'

Write-Section 'PRINT SOFTWARE AND DISCOVERY'
$svcPattern = 'Printix|PaperCut|PrinterLogic|ezeep|Uniprint|Print.*Deploy'
$svcs = @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $svcPattern -or $_.DisplayName -match $svcPattern })
Write-Output 'Services:'
$svcs | Select-Object Name, DisplayName, Status, StartType | Out-Tbl

$appPattern = 'Printix|PaperCut|PrinterLogic|ezeep|Universal Print|HP Smart|HP Easy|HP Universal|Canon|Brother|Epson|Kyocera|Xerox|Ricoh|Lexmark|Konica|Sharp|Zebra|Dymo'
$apps = foreach ($key in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                         'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') {
    Get-ItemProperty $key -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -match $appPattern } |
        Select-Object @{ n = 'Program'; e = { $_.DisplayName } }, @{ n = 'Version'; e = { $_.DisplayVersion } }, Publisher
}
Write-Output ''
Write-Output 'Installed print software:'
$apps | Sort-Object Program -Unique | Out-Tbl
if (($svcs | Where-Object { $_.Name -match 'Printix' }) -or ($apps | Where-Object { $_.Program -match 'Printix' })) {
    $flags.Add('Printix is installed or its service is present.')
}

$ncd = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\NcdAutoSetup\Private' -Name AutoSetup -ErrorAction SilentlyContinue).AutoSetup
Write-Output ''
Write-Output ("Network printer auto-setup (NcdAutoSetup\Private AutoSetup): {0}" -f $(if ($null -eq $ncd) { 'not set (on by default)' } else { $ncd }))
if ($ncd -ne 0) { $flags.Add('Windows can still add network printers on its own (NcdAutoSetup\Private AutoSetup is not 0).') }
foreach ($s in 'fdPHost', 'FDResPub') {
    $fs = Get-Service -Name $s -ErrorAction SilentlyContinue
    if ($fs) { Write-Output ("{0} ({1}): {2}, start {3}" -f $fs.DisplayName, $s, $fs.Status, $fs.StartType) }
}

Write-Section ("PRINT ERRORS AND CRASHES (last {0} days)" -f $eventDays)
$adminEvents = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-PrintService/Admin'; StartTime = $since; Level = 1, 2, 3 } -MaxEvents 25 -ErrorAction SilentlyContinue)
Write-Output 'PrintService/Admin (errors and warnings, newest 25):'
$adminEvents | ForEach-Object {
    $msg = ("$($_.Message)" -split "`r?`n")[0]
    if ($msg.Length -gt 170) { $msg = $msg.Substring(0, 170) + '...' }
    [pscustomobject]@{ Time = '{0:MM/dd h:mm tt}' -f $_.TimeCreated; Id = $_.Id; Level = $_.LevelDisplayName; Message = $msg }
} | Out-Tbl

$crashes = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; StartTime = $since; Id = 1000 } -MaxEvents 200 -ErrorAction SilentlyContinue |
    Where-Object { "$($_.Message)" -match 'spoolsv|PrintIsolationHost|printfilterpipeline|splwow64|Printix' })
Write-Output ''
Write-Output 'Crashes of the spooler, print host, splwow64 (32-bit app printing) or Printix:'
$crashes | ForEach-Object {
    $app = if ("$($_.Message)" -match 'Faulting application name:\s*([^,\r\n]+)') { $Matches[1] } else { '?' }
    $mod = if ("$($_.Message)" -match 'Faulting module name:\s*([^,\r\n]+)') { $Matches[1] } else { '?' }
    [pscustomobject]@{ Time = '{0:MM/dd h:mm tt}' -f $_.TimeCreated; Application = $app; Module = $mod }
} | Out-Tbl
if ($crashes.Count) { $flags.Add("$($crashes.Count) print-related crash(es) in the last $eventDays days.") }

if ($includeJobs) {
    Write-Section ("RECENT PRINT JOBS (last {0} days, newest 40; no document names)" -f $eventDays)
    if ($opLog -and $opLog.IsEnabled) {
        Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-PrintService/Operational'; Id = 307; StartTime = $since } -MaxEvents 40 -ErrorAction SilentlyContinue |
            ForEach-Object {
                $pr = $_.Properties
                [pscustomobject]@{
                    Time    = '{0:MM/dd h:mm tt}' -f $_.TimeCreated
                    Printer = $pr[4].Value
                    Port    = $pr[5].Value
                    Owner   = $pr[2].Value
                    Pages   = $pr[7].Value
                    KB      = [math]::Round(([double]$pr[6].Value) / 1KB, 0)
                }
            } | Out-Tbl
    } else {
        Write-Output 'The PrintService Operational log is off, so there is no job history.'
    }
}

Write-Section 'FLAGS'
if ($flags.Count) { $i = 1; foreach ($f in $flags) { Write-Output ("{0}. {1}" -f $i, $f); $i++ } }
else { Write-Output 'Nothing flagged.' }
Write-Output ''
Write-Output "End of RST Printer Inventory v$Version on $env:COMPUTERNAME. Nothing was changed."
exit 0
