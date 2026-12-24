[CmdletBinding()]
param(
    [ValidateSet('Hardware', 'Windows', 'Security', 'Accounts', 'Memory', 'Dell', 'Errors')]
    [string[]]$Section = @('Hardware', 'Windows', 'Security', 'Accounts', 'Memory', 'Dell', 'Errors'),
    [ValidateRange(1, 365)]
    [int]$ErrorDays = 30,
    [string]$Agents = ''
)

$ErrorActionPreference = 'Continue'

$agentNames = @($Agents -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($Agents.Trim() -and ($Agents.Length -gt 300 -or -not $agentNames.Count -or $agentNames.Count -gt 20 -or
    @($agentNames -notmatch '^[A-Za-z0-9][A-Za-z0-9 ._-]{2,59}!?\z').Count)) {
    Write-Output 'REFUSED: the agent names are not usable. Give up to 20 with a comma between, each 3 to 60 letters, numbers, spaces and . _ - with an optional ! at the end, 300 characters in all.'
    Write-Output 'Nothing was checked.'
    exit 2
}

function New-WorkFolder ([string]$In = (Join-Path ([Environment]::GetFolderPath('Windows')) 'Temp')) {
    $rules = New-Object System.Security.AccessControl.DirectorySecurity
    $rules.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544', [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value) | Select-Object -Unique) {
        $rules.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object System.Security.Principal.SecurityIdentifier $sid), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
    }
    $made = Join-Path $In ('rst-health-' + [guid]::NewGuid().ToString('N'))
    if ($PSVersionTable.PSVersion.Major -ge 6) { [void][System.IO.FileSystemAclExtensions]::CreateDirectory($rules, $made) }
    else { [void][System.IO.Directory]::CreateDirectory($made, $rules) }
    return $made
}
function Get-DellFolder {
    $dir = Join-Path $env:ProgramData 'Dell'
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { throw "$dir isn't there" }
    if ((Get-Item -LiteralPath $dir -Force -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) { throw "$dir is a link, so it isn't safe to use" }
    $sid = [System.Security.Principal.SecurityIdentifier]
    $trusted = 'S-1-5-18', 'S-1-5-32-544', [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $acl = Get-Acl -LiteralPath $dir -ErrorAction Stop
    $swap = 0x10000 -bor 0x40 -bor 0x40000 -bor 0x80000 -bor 0x10000000
    $others = @($acl.GetAccessRules($true, $true, $sid) | Where-Object {
        $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -notin $trusted -and
        -not ($_.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) -and ([int]$_.FileSystemRights -band $swap) })
    if ($acl.GetOwner($sid).Value -notin $trusted -or $others.Count) { throw "$dir can be changed by a user, so it isn't safe to use" }
    return $dir
}
function Remove-WorkFolder ([string]$Folder, [string]$File) {
    try { [System.IO.File]::Delete($File); [System.IO.Directory]::Delete($Folder) }
    catch { Write-Output "Note: couldn't delete $Folder" }
}

function Write-Head ($text) { Write-Output ''; Write-Output "==== $text ====" }
function Write-Verdict ([string[]]$issues) {
    if ($issues.Count -eq 0) { Write-Output 'Verdict: OK' }
    else { Write-Output ('Verdict: CHECK - ' + ($issues -join '; ')) }
}

$cs = Get-CimInstance Win32_ComputerSystem
$os = Get-CimInstance Win32_OperatingSystem
Write-Output ("{0} | {1} {2} | {3}" -f $env:COMPUTERNAME, $cs.Manufacturer, $cs.Model, (Get-Date -Format 'yyyy-MM-dd HH:mm'))

if ($Section -contains 'Hardware') {
    Write-Head 'Hardware'
    $issues = @()
    $bios = Get-CimInstance Win32_BIOS
    Write-Output ("RAM {0:N0} GB | BIOS {1} ({2:yyyy-MM-dd}) | Serial {3}" -f ($cs.TotalPhysicalMemory / 1GB), $bios.SMBIOSBIOSVersion, $bios.ReleaseDate, $bios.SerialNumber)

    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    Write-Output ("CPU {0} | {1} cores | clock {2} of {3} MHz | load {4}%" -f $cpu.Name.Trim(), $cpu.NumberOfCores, $cpu.CurrentClockSpeed, $cpu.MaxClockSpeed, $cpu.LoadPercentage)

    $disks = Get-PhysicalDisk
    $disks | Select-Object FriendlyName, MediaType, HealthStatus, OperationalStatus, @{n = 'GB'; e = { [int]($_.Size / 1GB) } } | Format-Table -AutoSize | Out-String -Width 200 | Write-Output
    $rel = $disks | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
    $rel | Select-Object Temperature, TemperatureMax, Wear, ReadErrorsTotal, WriteErrorsTotal | Format-Table -AutoSize | Out-String -Width 200 | Write-Output
    if ($disks | Where-Object HealthStatus -ne 'Healthy') { $issues += 'a disk is not Healthy' }
    if ($rel | Where-Object { $_.Wear -ge 20 }) { $issues += 'SSD wear 20% or more' }
    if ($rel | Where-Object { $_.ReadErrorsTotal -gt 0 -or $_.WriteErrorsTotal -gt 0 }) { $issues += 'disk read/write errors' }

    $c = Get-Volume -DriveLetter C
    $freePct = [math]::Round($c.SizeRemaining / $c.Size * 100)
    Write-Output ("C: {0:N0} GB free of {1:N0} GB ({2}%)" -f ($c.SizeRemaining / 1GB), ($c.Size / 1GB), $freePct)
    if ($freePct -lt 15) { $issues += 'C: under 15% free' }

    $battery = $null
    try {
        $work = New-WorkFolder
        $battFile = Join-Path $work 'batt.xml'
        try {
            powercfg /batteryreport /xml /output $battFile | Out-Null
            if (Test-Path -LiteralPath $battFile) { $battery = [xml](Get-Content -LiteralPath $battFile) }
        } finally { Remove-WorkFolder $work $battFile }
    } catch { Write-Output "Battery: could not read ($($_.Exception.Message))" }
    if ($battery) {
        $batts = $battery.BatteryReport.Batteries.Battery
        foreach ($b in $batts) {
            $design = [double]$b.DesignCapacity; $full = [double]$b.FullChargeCapacity
            if ($design -gt 0) {
                $health = [math]::Round($full / $design * 100)
                Write-Output ("Battery: {0:N0} of {1:N0} mWh = {2}% health | cycles {3}" -f $full, $design, $health, $b.CycleCount)
                if ($health -lt 80) { $issues += "battery at $health% health" }
            }
        }
        if (-not $batts) { Write-Output 'Battery: none (desktop)' }
    }

    $bad = Get-PnpDevice -PresentOnly | Where-Object { $_.Status -ne 'OK' -and $_.Status -ne 'Unknown' }
    if ($bad) {
        $bad | Select-Object Class, FriendlyName, Status, Problem | Format-Table -AutoSize | Out-String -Width 200 | Write-Output
        $issues += "$(@($bad).Count) device(s) not OK"
    } else { Write-Output 'Devices: all OK' }
    Write-Verdict $issues
}

if ($Section -contains 'Windows') {
    Write-Head 'Windows'
    $issues = @()
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    Write-Output ("{0} {1} build {2}.{3} | last boot {4} | up {5:N1} days" -f $os.Caption, $cv.DisplayVersion, $os.BuildNumber, $cv.UBR, $os.LastBootUpTime, ((Get-Date) - $os.LastBootUpTime).TotalDays)

    $lic = Get-CimInstance SoftwareLicensingProduct -Filter "Name like 'Windows%' and PartialProductKey is not null" | Select-Object -First 1
    $licRead = $null -ne $lic -and $null -ne $lic.LicenseStatus
    $licText = if (-not $licRead) { 'could not be read (Windows gave no answer). Run this again to know' } else { @{0 = 'Unlicensed'; 1 = 'Licensed'; 2 = 'OOB grace'; 3 = 'OOT grace'; 4 = 'Non-genuine grace'; 5 = 'Notification'; 6 = 'Extended grace' }[[int]$lic.LicenseStatus] }
    Write-Output "Activation: $licText"
    if ($licRead -and $lic.LicenseStatus -ne 1) { $issues += 'Windows not activated' }

    $reboot = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
              (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')
    Write-Output "Reboot pending: $reboot"
    if ($reboot) { $issues += 'reboot pending' }

    $hf = Get-HotFix | Sort-Object InstalledOn -Descending | Select-Object -First 3
    $hf | Select-Object HotFixID, InstalledOn | Format-Table -AutoSize | Out-String | Write-Output
    if ($hf -and $hf[0].InstalledOn -lt (Get-Date).AddDays(-45)) { $issues += 'no update in 45 days' }
    if (-not $licRead -and $issues.Count -eq 0) { Write-Output 'Verdict: OK, but activation could not be read' }
    else { Write-Verdict $issues }
}

if ($Section -contains 'Security') {
    Write-Head 'Security'
    $issues = @()
    $bl = Get-BitLockerVolume -MountPoint C: -ErrorAction SilentlyContinue
    if ($bl) {
        Write-Output ("BitLocker C: {0} | protection {1} | {2}%" -f $bl.VolumeStatus, $bl.ProtectionStatus, $bl.EncryptionPercentage)
        if ($bl.ProtectionStatus -ne 'On') { $issues += 'BitLocker protection not On' }
    } else { Write-Output 'BitLocker: not available'; $issues += 'BitLocker not available' }

    $mp = Get-MpComputerStatus -ErrorAction SilentlyContinue
    if ($mp) { Write-Output ("Defender: {0} | real-time {1} | signatures {2:yyyy-MM-dd}" -f $mp.AMRunningMode, $mp.RealTimeProtectionEnabled, $mp.AntivirusSignatureLastUpdated) }

    if ($agentNames.Count) {
        $all = @(Get-Service)
        $svc = @()
        foreach ($n in $agentNames) {
            $plain = $n.TrimEnd('!')
            $hit = @($all | Where-Object { $_.Name -eq $plain -or (' ' + ($_.DisplayName -replace '[^A-Za-z0-9._-]+', ' ') + ' ').IndexOf(" $plain ", [StringComparison]::OrdinalIgnoreCase) -ge 0 })
            if ($n.EndsWith('!') -and -not @($hit | Where-Object { $_.Status -eq 'Running' }).Count) { $issues += "agent not running: $plain" }
            $svc += $hit
        }
        $svc = @($svc | Sort-Object Name -Unique)
        if ($svc.Count) { $svc | Select-Object DisplayName, Status, StartType | Format-Table -AutoSize | Out-String -Width 200 | Write-Output }
        else { Write-Output 'Agents: none of the named ones is on this PC'; $issues += 'no agent found' }
        $stopped = $svc | Where-Object { $_.Status -ne 'Running' -and $_.StartType -ne 'Disabled' }
        if ($stopped) { $issues += ('stopped: ' + (($stopped.DisplayName) -join ', ')) }
    } else { Write-Output 'Agents: NOT CHECKED (no names were given)' }

    $sb = try { Confirm-SecureBootUEFI -ErrorAction Stop } catch { 'n/a' }
    $tpm = Get-Tpm -ErrorAction SilentlyContinue
    Write-Output ("Secure Boot: {0} | TPM present {1}, ready {2}" -f $sb, $tpm.TpmPresent, $tpm.TpmReady)
    if ($sb -ne $true) { $issues += 'Secure Boot off' }
    if (-not $tpm.TpmReady) { $issues += 'TPM not ready' }
    if ($agentNames.Count) { Write-Verdict $issues }
    elseif ($issues.Count) { Write-Verdict $issues; Write-Output '  The agents were not checked.' }
    else { Write-Output 'Verdict: OK for the rest, but the agents were not checked' }
}

if ($Section -contains 'Accounts') {
    Write-Head "Who's on it"
    $ds = dsregcmd /status
    $ds | Select-String 'AzureAdJoined|DomainJoined|WorkplaceJoined|TenantName' | ForEach-Object { Write-Output $_.Line.Trim() }

    $profiles = Get-CimInstance Win32_UserProfile | Where-Object { -not $_.Special -and $_.LocalPath -like 'C:\Users\*' }
    $profiles | Select-Object LocalPath, LastUseTime, Loaded | Sort-Object LastUseTime -Descending | Format-Table -AutoSize | Out-String -Width 200 | Write-Output

    Write-Output 'Local Administrators:'
    try {
        Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | ForEach-Object { Write-Output ("  {0} ({1}, {2})" -f $_.Name, $_.ObjectClass, $_.PrincipalSource) }
    } catch { Write-Output '  (could not list: group has an orphaned member)' }

    $od = Get-ChildItem 'C:\Users\*\AppData\Local\Microsoft\OneDrive\settings\Business*' -Directory -ErrorAction SilentlyContinue
    if ($od) {
        Write-Output 'OneDrive work accounts found under:'
        $od | ForEach-Object { Write-Output ('  ' + ($_.FullName -replace '\\AppData.*', '')) }
    } else { Write-Output 'OneDrive work accounts: none' }

    $people = $profiles | Where-Object { $_.LocalPath -notmatch '\\(defaultuser\d*|Public)$' }
    if ($people) {
        Write-Output ('Profiles on this PC: ' + (($people.LocalPath | ForEach-Object { Split-Path $_ -Leaf }) -join ', '))
        Write-Output 'Verdict: nothing to fix here. Profiles are normal, and support accounts are in the list too.'
        Write-Output '  Only if this PC is going to someone new: check that no former user is in the list, and reset it if one is.'
    } else { Write-Output 'Verdict: OK - no user profiles' }
}

if ($Section -contains 'Memory') {
    Write-Head 'Memory pressure'
    $issues = @()
    $totalGB = $os.TotalVisibleMemorySize / 1MB
    $usedGB = ($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1MB
    $commitGB = (Get-Counter '\Memory\Committed Bytes').CounterSamples.CookedValue / 1GB
    Write-Output ("Used {0:N1} of {1:N1} GB | committed {2:N1} GB" -f $usedGB, $totalGB, $commitGB)
    Get-Process | Sort-Object WS -Descending | Select-Object -First 8 ProcessName, @{n = 'MB'; e = { [int]($_.WS / 1MB) } } | Format-Table -AutoSize | Out-String | Write-Output
    if ($commitGB -gt $totalGB) { $issues += ("committed {0:N1} GB is more than {1:N1} GB installed: this PC has outgrown its RAM" -f $commitGB, $totalGB) }
    elseif ($usedGB / $totalGB -gt 0.9) { $issues += 'over 90% of RAM in use' }
    Write-Output 'Read this with the user working normally; an idle PC under-reports.'
    Write-Verdict $issues
}

if ($Section -contains 'Dell') {
    Write-Head 'Dell updates'
    if ($cs.Manufacturer -notmatch 'Dell') { Write-Output 'Not a Dell: skipped' }
    else {
        $dcu = @("$env:ProgramFiles\Dell\CommandUpdate\dcu-cli.exe", "${env:ProgramFiles(x86)}\Dell\CommandUpdate\dcu-cli.exe") |
               Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $dcu) { Write-Output 'Verdict: CHECK - Dell Command | Update not installed' }
        else {
            $exit = $null; $logText = $null
            $upMinutes = [int]((Get-Date) - $os.LastBootUpTime).TotalMinutes
            $justStarted = $upMinutes -lt 15
            try {
                $work = New-WorkFolder (Get-DellFolder)
                $log = Join-Path $work 'dcu-scan.log'
                try {
                    & $dcu /scan "-outputLog=$log" | Out-Null
                    $exit = $LASTEXITCODE
                    if ($exit -eq 3005 -and $justStarted) {
                        Write-Output "Dell's updater is busy (exit 3005) and this PC started $upMinutes minutes ago. Trying once more in 2 minutes."
                        Start-Sleep -Seconds 120
                        & $dcu /scan "-outputLog=$log" | Out-Null
                        $exit = $LASTEXITCODE
                    }
                    if (Test-Path -LiteralPath $log) { $logText = @(Get-Content -LiteralPath $log -Tail 15) }
                } finally { Remove-WorkFolder $work $log }
            } catch { Write-Output "Scan: could not run ($($_.Exception.Message))" }
            Write-Output "dcu-cli: $dcu | exit $exit"
            if ($logText) { $logText | Write-Output }
            elseif ($exit -eq 3005) { Write-Output 'No scan was made, so this does not mean "nothing to install".' }
            else { Write-Output 'No scan log written: treat this scan as failed, not as "nothing to install".' }
            if ($exit -eq 500) { Write-Output 'Verdict: OK - no Dell updates applicable' }
            elseif ($exit -eq 3005 -and $justStarted) { Write-Output "Verdict: CHECK - too soon after startup: Dell's updater is still installing updates. Run this again later" }
            elseif ($exit -eq 3005) { Write-Output "Verdict: CHECK - Dell's updater is busy installing updates. Run this again later" }
            elseif (-not $logText) { Write-Output 'Verdict: CHECK - scan left no log' }
            else { Write-Output 'Verdict: CHECK - read the log above for updates to apply' }
        }
    }
}

if ($Section -contains 'Errors') {
    Write-Head "Hardware errors, last $ErrorDays days"
    $ev = Get-WinEvent -FilterHashtable @{
        LogName      = 'System'
        StartTime    = (Get-Date).AddDays(-$ErrorDays)
        ProviderName = 'Microsoft-Windows-WHEA-Logger', 'disk', 'Ntfs', 'storahci', 'stornvme'
        Level        = 1, 2, 3
    } -ErrorAction SilentlyContinue
    if ($ev) {
        $ev | Group-Object ProviderName, Id | Sort-Object Count -Descending |
            Select-Object Count, Name, @{n = 'Latest'; e = { ($_.Group | Sort-Object TimeCreated -Descending)[0].TimeCreated } } |
            Format-Table -AutoSize | Out-String -Width 200 | Write-Output
        Write-Output ("Verdict: CHECK - {0} hardware event(s)" -f @($ev).Count)
    } else { Write-Output 'Verdict: OK - none' }
}
