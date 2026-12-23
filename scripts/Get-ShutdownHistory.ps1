[CmdletBinding()]
param(
    [string]$ComputerName,
    [int]$Days = 30
)

$start = (Get-Date).AddDays(-$Days)

$filters = @(
    @{ LogName = 'System'; ProviderName = 'User32';                                     Id = 1074 }
    @{ LogName = 'System'; ProviderName = 'EventLog';                                   Id = 6005, 6006, 6008 }
    @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power';             Id = 41, 42, 107, 506, 507 }
    @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WER-SystemErrorReporting'; Id = 1001 }
    @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Power-Troubleshooter';     Id = 1 }
    @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WindowsUpdateClient';      Id = 19, 20 }
)

$gwParams = @{ ErrorAction = 'SilentlyContinue' }
if ($ComputerName) { $gwParams.ComputerName = $ComputerName }

function Get-FirstLine([string]$Text) {
    if ($Text) { ($Text -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1).Trim() }
}

function Get-EventDataMap($Evt) {
    $map = @{}
    foreach ($d in ([xml]$Evt.ToXml()).Event.EventData.Data) { $map[$d.Name] = $d.'#text' }
    $map
}

$events = foreach ($f in $filters) {
    $f.StartTime = $start
    Get-WinEvent @gwParams -FilterHashtable $f
}

$results = foreach ($e in $events) {
    $category = $null; $user = $null; $process = $null
    $detail   = Get-FirstLine $e.Message

    switch ($e.Id) {
        1074 {
            $p        = $e.Properties.Value
            $category = 'Initiated shutdown/restart'
            $process  = $p[0] -replace '\s*\([^)]*\)$', ''
            $user     = $p[6]
            $detail   = '{0} | {1} | Code {2}' -f $p[4], $p[2], $p[3]
            if ($p[5]) { $detail += " | Comment: $($p[5])" }
        }
        6006 { $category = 'Clean shutdown' }
        6005 { $category = 'Boot' }
        6008 { $category = '** DIRTY SHUTDOWN **' }
        41 {
            $d        = Get-EventDataMap $e
            $category = '** DIRTY SHUTDOWN (Kernel-Power 41) **'
            if ($d.BugcheckCode -and $d.BugcheckCode -ne '0') {
                $detail = 'Bugcheck 0x{0:X} - BSOD, pull the minidump' -f [int64]$d.BugcheckCode
            } elseif ($d.PowerButtonTimestamp -and $d.PowerButtonTimestamp -ne '0') {
                $detail = 'Power button held - someone forced it off'
            } else {
                $detail = 'No bugcheck, no button press - power loss, hard hang, or hardware'
            }
            if ($d.SleepInProgress -and $d.SleepInProgress -notin '0', 'false') {
                $detail += ' | died during sleep transition'
            }
        }
        1001 { $category = 'BSOD' }
        42   { $category = 'Sleep' }
        107  { $category = 'Resume' }
        506  { $category = 'Modern Standby enter' }
        507  { $category = 'Modern Standby exit' }
        1 {
            $category = 'Wake'
            $ws = ($e.Message -split "`r?`n") | Where-Object { $_ -match 'Wake Source' } | Select-Object -First 1
            if ($ws) { $detail = $ws.Trim() }
        }
        19 { $category = 'Update installed' }
        20 { $category = 'Update FAILED' }
    }

    [pscustomobject]@{
        Time     = $e.TimeCreated
        Id       = $e.Id
        Category = $category
        User     = $user
        Process  = $process
        Detail   = $detail
    }
}

$results | Sort-Object Time -Descending
