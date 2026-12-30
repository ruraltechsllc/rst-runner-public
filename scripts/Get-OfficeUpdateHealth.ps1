[CmdletBinding()]
param()

if ($env:PROCESSOR_ARCHITEW6432 -and $PSCommandPath -and
    (Test-Path "$env:WINDIR\sysnative\WindowsPowerShell\v1.0\powershell.exe")) {
    & "$env:WINDIR\sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
$Version   = '1.0'
$now       = Get-Date
$quietDays = 14
$staleDays = 60

$stops  = New-Object System.Collections.Generic.List[string]
$checks = New-Object System.Collections.Generic.List[string]
$notes  = New-Object System.Collections.Generic.List[string]
$facts  = New-Object System.Collections.Generic.List[string]
function Add-Fact([string]$Name, [string]$Text) { $facts.Add(('  {0,-16} {1}' -f $Name, $Text)) }

function Read-Key([string]$Path) {
    try   { return @{ State = 'read'; Values = (Get-ItemProperty -Path $Path -ErrorAction Stop) } }
    catch [Management.Automation.ItemNotFoundException] { return @{ State = 'missing'; Values = $null } }
    catch { return @{ State = 'unreadable'; Values = $null } }
}

function ConvertFrom-OfficeTime($Raw) {
    if ("$Raw" -notmatch '^\d{1,15}$') { return $null }
    $when = (New-Object DateTime 1601, 1, 1, 0, 0, 0, ([DateTimeKind]::Utc)).AddMilliseconds([double]"$Raw").ToLocalTime()
    if ($when.Year -lt 2015 -or $when -gt $now.AddDays(1)) { return $null }
    return $when
}
function Format-When($When) {
    if (-not $When) { return 'unknown' }
    return '{0:yyyy-MM-dd HH:mm}, {1:N0} days ago' -f $When, [math]::Max(0, [math]::Floor(($now - $When).TotalDays))
}

function Get-Switch($Value) {
    $v = "$Value".Trim()
    if ($v -eq '') { return '' }
    if ($v -in '1', 'True')  { return 'on' }
    if ($v -in '0', 'False') { return 'off' }
    return 'odd'
}
function Test-MicrosoftAddress([string]$Address) { $Address.Trim() -match '^https?://officecdn\.microsoft\.com(\.edgesuite\.net)?/' }
function Test-Pinned([string]$Target) { $Target.Trim() -and $Target.Trim() -ne 'latest' }

$channelIds = @{
    '492350f6-3a01-4f97-b9c0-c7c6ddf67d60' = 'Current Channel'
    '55336b82-a18d-4dd6-b5f6-9e5095c314a6' = 'Monthly Enterprise Channel'
    '7ffbc6bf-bc32-4f92-8982-f9dd17fd3114' = 'Semi-Annual Enterprise Channel'
    '64256afe-f5d9-4f86-8936-8840a6a4f5be' = 'Current Channel (Preview)'
    'b8f9b850-328d-4355-9145-c59439a0c4cf' = 'Semi-Annual Enterprise Channel (Preview)'
    '5440fd1f-7ecb-4221-8110-145efaa6372f' = 'Beta Channel'
}
function Get-ChannelFromAddress([string]$Address) {
    if (-not $Address.Trim()) { return 'not set' }
    if (-not (Test-MicrosoftAddress $Address)) { return 'NOT Microsoft''s update address' }
    $name = $channelIds[($Address.Trim().TrimEnd('/') -split '/')[-1]]
    if ($name) { $name } else { 'an unknown channel' }
}

$base   = 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun'
$config = Read-Key "$base\Configuration"
if ($config.State -eq 'missing') {
    $other = Read-Key 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Office\ClickToRun\Configuration'
    if ($other.State -ne 'missing') { $base = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Office\ClickToRun'; $config = $other }
}
$c    = $config.Values
$ids  = "$($c.ProductReleaseIds)".Trim()
$apps = @($ids -split ',' | Where-Object { $_.Trim() -match '^O365(ProPlus|Business)' })

$channel = switch -Wildcard ("$($c.AudienceData)") {
    'Insiders::CC' { 'Current Channel (Preview)'; break }
    '*::CC'        { 'Current Channel'; break }
    '*::MEC'       { 'Monthly Enterprise Channel'; break }
    '*::DC'        { 'Semi-Annual Enterprise Channel'; break }
    '*SAC'         { 'Semi-Annual Enterprise Channel'; break }
    '*FRDC'        { 'Semi-Annual Enterprise Channel (Preview)'; break }
    '*SACT'        { 'Semi-Annual Enterprise Channel (Preview)'; break }
    '*DCEXT'       { 'Semi-Annual Enterprise Channel (Extended)'; break }
    '*BETA'        { 'Beta Channel'; break }
    default {
        $id = "$($c.AudienceId)".Trim()
        if (-not $id -and $c.CDNBaseUrl) { $id = ($c.CDNBaseUrl -split '/')[-1] }
        if ($channelIds[$id]) { $channelIds[$id] } else { 'unknown' }
    }
}

$cloud  = Read-Key 'HKLM:\SOFTWARE\Policies\Microsoft\cloud\office\16.0\common\officeupdate'
$policy = Read-Key 'HKLM:\SOFTWARE\Policies\Microsoft\office\16.0\common\officeupdate'
$inCharge = (Get-Switch $cloud.Values.ignoregpo) -eq 'on'

function Add-Stop([string]$Text, [bool]$Sure) {
    if ($Sure) { $stops.Add($Text) }
    elseif ($inCharge) { $checks.Add("$Text Cloud Update is in charge here, and Microsoft doesn't say which one wins.") }
    else { $checks.Add("$Text A stronger policy couldn't be read, so this isn't certain.") }
}
$sureOfPolicy = -not $inCharge -and $cloud.State -ne 'unreadable'
$sureOfOffice = $sureOfPolicy -and $policy.State -ne 'unreadable'

$byPolicy = Get-Switch $policy.Values.enableautomaticupdates
$byOffice = Get-Switch $c.UpdatesEnabled
if     ($byPolicy -eq 'off') { Add-Stop 'A policy turns Office updates off.' $sureOfPolicy }
elseif ($byPolicy -eq 'odd') { $checks.Add('The policy that turns Office updates on or off holds a value that makes no sense.') }
elseif ($byPolicy -eq '' -and $byOffice -eq 'off') { Add-Stop "Office's own setting for updates is off." $sureOfOffice }
elseif ($byPolicy -eq '' -and $byOffice -eq 'odd') { $checks.Add("Office's own setting for updates holds a value that makes no sense.") }
if ((Get-Switch $cloud.Values.enableautomaticupdates) -in 'off', 'odd') { $checks.Add('The Cloud Update settings seem to turn updates off.') }

$comPolicy = Get-Switch $policy.Values.officemgmtcom
$comOffice = Get-Switch $c.OfficeMgmtCOM
$handed = 'Office is set to get updates only from Configuration Manager. That is fine only if this PC really has it.'
if     ($comPolicy -eq 'on') { Add-Stop $handed $sureOfPolicy }
elseif ($comPolicy -eq '' -and $comOffice -eq 'on') { Add-Stop $handed $sureOfOffice }
elseif ($comPolicy -eq 'odd' -or ($comPolicy -eq '' -and $comOffice -eq 'odd')) { $checks.Add('The Configuration Manager setting holds a value that makes no sense.') }
if ((Get-Switch $cloud.Values.officemgmtcom) -in 'on', 'odd') { $checks.Add('The Cloud Update settings seem to hand updates to another tool.') }

$pin = "$($policy.Values.updatetargetversion)"
if (Test-Pinned $pin) { Add-Stop "A policy holds Office at version $($pin.Trim() -replace '[^\w.]', '?')." $sureOfPolicy }
$cloudPin = @($cloud.Values.updatetargetversion, $cloud.Values.targetversion | Where-Object { Test-Pinned "$_" })
if ($cloudPin.Count) { $checks.Add("Cloud Update aims Office at version $("$($cloudPin[0])".Trim() -replace '[^\w.]', '?'). That is normal if someone runs Cloud Update for this client. Look in the Microsoft 365 Apps admin center.") }

$sources = @(
    @{ Name = 'Cloud Update';           Value = "$($cloud.Values.updatepath)" }
    @{ Name = 'A policy';               Value = "$($policy.Values.updatepath)" }
    @{ Name = "Office's own setting";   Value = "$($c.UpdateUrl)" }
    @{ Name = "Office's own setting";   Value = "$($c.UpdatePath)" }
)
$path = $sources | Where-Object { $_.Value.Trim() } | Select-Object -First 1
if ($path -and -not (Test-MicrosoftAddress $path.Value)) {
    $kind = if ($path.Value -match '^\s*\\\\') { 'a network share' } elseif ($path.Value -match '^\s*https?:') { 'a web address that is not Microsoft''s' } else { 'a folder' }
    $checks.Add("$($path.Name) makes Office look for updates in $kind. It only gets what someone puts there.")
}

$branches = 'Current', 'MonthlyEnterprise', 'SemiAnnual', 'SemiAnnualPreview', 'CurrentPreview', 'BetaChannel',
            'Monthly', 'Broad', 'Targeted', 'Deferred', 'FirstReleaseCurrent', 'FirstReleaseDeferred', 'InsiderFast', 'Insiders'
$asked = @($cloud.Values.updatebranch, $policy.Values.updatebranch | Where-Object { "$_".Trim() }) | Select-Object -First 1
if ($asked -and "$asked".Trim() -notin $branches) { $checks.Add('The policy asks for an update channel this script does not know.') }

$delay = "$($policy.Values.deferupdatedays)".Trim()
if ($delay -and $delay -ne '0') {
    if ($delay -match '^\d{1,2}$' -and [int]$delay -le 30) { $notes.Add("A policy delays updates by $delay days.") }
    else { $checks.Add('A policy delays Office updates by more than a month, or by a value that makes no sense.') }
}
foreach ($k in $cloud, $policy) {
    if ("$($k.Values.pauseupdates)".Trim() -notin '', '0', 'False') { $checks.Add('A policy value called PauseUpdates is set. Microsoft does not document it.') }
}
if ($inCharge) { $notes.Add('Cloud Update is in charge of Office updates here. It beats the policies on the PC.') }
if ($cloud.State -eq 'unreadable')  { $checks.Add("The Cloud Update settings couldn't be read.") }
if ($policy.State -eq 'unreadable') { $checks.Add("The update policy couldn't be read.") }

$hiveErrors = @()
$people = @()
try {
    $people = @(Get-ChildItem 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue -ErrorVariable hiveErrors |
        Where-Object { $_.PSChildName -match '^S-1-(5-21|12-1)-[\d-]+$' } | ForEach-Object { $_.PSChildName })
} catch { $hiveErrors = @($_) }
$limited   = $hiveErrors.Count -gt 0
$unread    = @($hiveErrors | Where-Object { "$($_.TargetObject)" -notmatch 'S-1-5-(18|19|20)$' }).Count
$personal  = 0
foreach ($p in $people) {
    foreach ($branch in 'office', 'cloud\office') {
        $k = Read-Key "Registry::HKEY_USERS\$p\Software\Policies\Microsoft\$branch\16.0\common\officeupdate"
        if ($k.State -eq 'unreadable') { $unread++ }
        $v = $k.Values
        $path1 = "$($v.updatepath)".Trim()
        if ((Get-Switch $v.enableautomaticupdates) -in 'off', 'odd' -or (Get-Switch $v.officemgmtcom) -in 'on', 'odd' -or
            (Test-Pinned "$($v.updatetargetversion)") -or ($path1 -and -not (Test-MicrosoftAddress $path1))) { $personal++ }
    }
}
if ($personal) { $checks.Add("A signed-in person's own policy would block or redirect updates. Microsoft documents these for the whole PC only, so it may do nothing.") }
if ($unread)   { $checks.Add("A signed-in person's settings couldn't be read. Run this as SYSTEM.") }

$updates  = Read-Key "$base\Updates"
$u        = $updates.Values
$looked   = ConvertFrom-OfficeTime $u.UpdateDetectionLastRunTime
$applied  = ConvertFrom-OfficeTime $u.UpdatesAppliedTime
if ($updates.State -eq 'unreadable') { $checks.Add("Office's update history couldn't be read.") }
else {
    if (-not $looked) { $checks.Add('No believable date for when Office last looked for updates.') }
    elseif (($now - $looked).TotalDays -gt $quietDays) { $checks.Add("Office last looked for updates $([int][math]::Floor(($now - $looked).TotalDays)) days ago.") }
    if (-not $applied) { $checks.Add('No believable date for when Office last installed an update. That is normal on a new install; run this again later.') }
    elseif (($now - $applied).TotalDays -gt $staleDays) { $checks.Add("Office last installed an update $([int][math]::Floor(($now - $applied).TotalDays)) days ago. Updates come every month.") }
}
$ready = "$($u.UpdatesReadyToApply)".Trim()
$next  = "$($u.UpdateToVersion)".Trim()
$waiting =
    if ($updates.State -ne 'read') { 'unknown' }
    elseif ($ready -notin '', '0', 'False') { 'yes, downloaded. It installs when the Office programs are closed' }
    elseif ($next -and $next -ne '0' -and $next -ne "$($c.VersionToReport)") { "an update to $($next -replace '[^\w.]', '?') has started" }
    else { 'nothing' }

$taskText = 'unknown'
try {
    $task = Get-ScheduledTask -TaskPath '\Microsoft\Office\' -TaskName 'Office Automatic Updates 2.0' -ErrorAction Stop
    $info = $task | Get-ScheduledTaskInfo -ErrorAction Stop
    $enabled = "$($task.State)" -ne 'Disabled' -and "$($task.Settings.Enabled)" -ne 'False'
    $ran     = $info.LastRunTime
    $never   = -not $ran -or $ran.Year -lt 2015 -or $info.LastTaskResult -eq 267011
    $result  = [long]$info.LastTaskResult
    $taskText = '{0}, last run {1}, result {2}' -f $(if ($enabled) { 'enabled' } else { 'DISABLED' }), $(if ($never) { 'never' } else { Format-When $ran }), $result
    if (-not $enabled) { $stops.Add('The scheduled task that looks for Office updates is disabled.') }
    elseif ($never) { $checks.Add('The scheduled task that looks for Office updates has never run.') }
    else {
        if (($now - $ran).TotalDays -gt $quietDays) { $checks.Add("The scheduled task that looks for Office updates last ran $([int][math]::Floor(($now - $ran).TotalDays)) days ago.") }
        if ($result -notin 0, 267009) { $checks.Add("The scheduled task that looks for Office updates ended with code $result (0x$('{0:X8}' -f ($result -band 0xFFFFFFFFL))).") }
    }
} catch {
    if ("$($_.CategoryInfo.Category)" -eq 'ObjectNotFound' -and -not $limited) {
        $taskText = 'MISSING'
        $stops.Add('The scheduled task that looks for Office updates is missing.')
    }
    else { $checks.Add("The scheduled task that looks for Office updates couldn't be read. Run this as SYSTEM.") }
}

if ($channel -eq 'unknown') { $checks.Add("Office's update channel isn't one this script knows.") }

$verdict =
    if ($config.State -eq 'unreadable') { "CHECK. Office's settings couldn't be read." }
    elseif ($config.State -eq 'missing') { 'NO OFFICE. No Click-to-Run Office on this PC.' }
    elseif (-not $ids) { 'CHECK. Office left settings here, but they name no product.' }
    elseif (-not $apps.Count) { "NOT M365 APPS. $(if ($ids -match 'O365HomePrem') { 'This is a home plan' } else { 'This is other Office' }), so it was not judged." }
    elseif ($stops.Count)  { "WILL STOP UPDATING. $($stops[0])" }
    elseif ($checks.Count) { "CHECK. $($checks[0])" }
    else { 'OK. Office looks for its own updates, and nothing found here stops it.' }
$judged = $apps.Count -and $config.State -eq 'read'

Write-Output "VERDICT: $verdict"
Write-Output "Office Update Health v$Version (read-only) | $env:COMPUTERNAME | $($now.ToString('yyyy-MM-dd HH:mm'))"
if ($config.State -eq 'missing') { Write-Output 'Office installed the older way (MSI) or from the Store is not looked for.'; Write-Output 'Nothing was changed.'; exit 0 }

if ($judged) {
    Write-Output ''
    Write-Output 'WHY'
    foreach ($x in $stops)  { Write-Output "  STOPS  $x" }
    foreach ($x in $checks) { Write-Output "  CHECK  $x" }
    foreach ($x in $notes)  { Write-Output "  note   $x" }
    if (-not ($stops.Count + $checks.Count)) { Write-Output '  Updates are on, the task runs, and Office looked and updated recently.' }
}

function Format-Setting([string]$State, $Value, [string]$IfBlank) {
    if ($State -eq 'unreadable') { return 'unknown' }
    switch (Get-Switch $Value) { 'on' { 'on' } 'off' { 'OFF' } 'odd' { 'makes no sense' } default { $IfBlank } }
}
function Format-Policy($Key) {
    if ($Key.State -eq 'unreadable') { return 'unknown' }
    $names = @($Key.Values.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object { $_.Name } | Sort-Object)
    if ($names.Count) { "sets $($names -join ', ')" } else { 'none' }
}
Add-Fact 'Products'         $(if ($ids) { $ids } else { 'unknown' })
Add-Fact 'Version'          $(if ($c.VersionToReport) { "$($c.VersionToReport)" } else { 'unknown' })
Add-Fact 'Channel'          $channel
Add-Fact 'Update address'   "$(Get-ChannelFromAddress "$($c.UpdateChannel)") (installed from: $(Get-ChannelFromAddress "$($c.CDNBaseUrl)"))"
Add-Fact 'Policy asks for'  $(if ($asked) { "$asked" -replace '[^\w]', '?' } else { 'no channel' })
Add-Fact 'Updates'          "Office's setting: $(Format-Setting $config.State $c.UpdatesEnabled 'not set, which means on') | policy: $(Format-Setting $policy.State $policy.Values.enableautomaticupdates 'not set')"
Add-Fact 'Update waiting'   $waiting
Add-Fact 'Last looked'      (Format-When $looked)
Add-Fact 'Last updated'     (Format-When $applied)
Add-Fact 'Update task'      $taskText
Add-Fact 'Policy'           (Format-Policy $policy)
Add-Fact 'Cloud Update'     "$(Format-Policy $cloud)$(if ($inCharge) { ' (in charge)' })"
Add-Fact 'Signed in'        "$($people.Count) signed-in user(s) looked at, $personal with a policy that blocks updates"

Write-Output ''
Write-Output "FACTS (this PC's own time)"
$facts | Write-Output
Write-Output ''
Write-Output 'CANNOT SEE'
Write-Output '  Policies of people who are not signed in.'
Write-Output '  Whether the last update came from Office itself or was pushed by another tool.'
Write-Output "  A firewall that blocks Microsoft's update servers. Old dates above are the clue."
Write-Output ''
Write-Output 'End of Office Update Health. Nothing was changed.'
exit 0
