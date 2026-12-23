[CmdletBinding()]
param(
    [ValidateRange(4, 30)]
    [int]$PingCount = 10
)

if ($env:PROCESSOR_ARCHITEW6432 -and $PSCommandPath -and
    (Test-Path "$env:WINDIR\sysnative\WindowsPowerShell\v1.0\powershell.exe")) {
    & "$env:WINDIR\sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath -PingCount $PingCount
    exit $LASTEXITCODE
}

$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference    = 'SilentlyContinue'
$Version               = '1.0'
$publicDns             = '1.1.1.1', '1.0.0.1', '8.8.8.8', '8.8.4.4', '9.9.9.9', '149.112.112.112', '208.67.222.222', '208.67.220.220'

$problems = New-Object System.Collections.Generic.List[string]
$notes    = New-Object System.Collections.Generic.List[string]
$tests    = New-Object System.Collections.Generic.List[string]
$details  = New-Object System.Collections.Generic.List[string]

function Add-Test([string]$Result, [string]$What, [string]$Found) {
    $tests.Add(('  {0,-5} {1,-34} {2}' -f $Result, $What, $Found))
}

function Test-Ping([string[]]$Address, [int]$Count) {
    $state = [ordered]@{}
    foreach ($a in $Address) { $state[$a] = @{ Ping = New-Object System.Net.NetworkInformation.Ping; Sent = 0; Times = @() } }
    for ($i = 0; $i -lt $Count; $i++) {
        $round = @{}
        foreach ($a in $Address) {
            if ($state[$a].Sent -ge 4 -and $state[$a].Times.Count -eq 0) { continue }
            $state[$a].Sent++
            try { $round[$a] = $state[$a].Ping.SendPingAsync($a, 1000) } catch { }
        }
        if (-not $round.Count) { break }
        try { [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($round.Values), 3000) } catch { }
        foreach ($a in $round.Keys) {
            if ("$($round[$a].Status)" -eq 'RanToCompletion' -and "$($round[$a].Result.Status)" -eq 'Success') {
                $state[$a].Times += [double]$round[$a].Result.RoundtripTime
            }
        }
        Start-Sleep -Milliseconds 150
    }
    $out = @{}
    foreach ($a in $Address) {
        $t = $state[$a].Times; $sent = $state[$a].Sent
        $m = $t | Measure-Object -Average -Maximum
        $out[$a] = [pscustomobject]@{
            Ok   = $t.Count -gt 0
            Sent = $sent
            Lost = $sent - $t.Count
            Avg  = [math]::Round([double]$m.Average)
            Text = if ($t.Count) { '{0} of {1} answered, average {2:N0} ms, worst {3:N0} ms' -f $t.Count, $sent, $m.Average, $m.Maximum } else { "no answer to $sent pings" }
        }
    }
    return $out
}

$getPage = {
    param([string]$Url)
    $r = [ordered]@{ Ok = $false; Code = 0; Ms = 0; Body = ''; Date = $null; Error = '' }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $resp = $null
    try {
        $req = [Net.HttpWebRequest]::Create($Url)
        $req.Timeout = 8000; $req.ReadWriteTimeout = 8000
        $req.AllowAutoRedirect = $false; $req.KeepAlive = $false
        $req.UserAgent = 'NetworkCheck'
        $resp = $req.GetResponse()
    } catch {
        $web = $_.Exception
        while ($web -and $web -isnot [Net.WebException]) { $web = $web.InnerException }
        if ($web -and $web.Response) { $resp = $web.Response }
        elseif ($web) { $r.Error = "$($web.Status): $($web.Message)" }
        else { $r.Error = $_.Exception.Message }
    }
    if ($resp) {
        $r.Code = [int]$resp.StatusCode
        $r.Ok = $true
        try { $r.Date = [datetime]::Parse($resp.Headers['Date'], [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime() } catch { }
        try {
            $reader = New-Object IO.StreamReader($resp.GetResponseStream())
            $buffer = New-Object char[] 2000
            $n = $reader.ReadBlock($buffer, 0, 2000)
            $r.Body = -join $buffer[0..([math]::Max(0, $n - 1))]
            $reader.Dispose()
        } catch { }
        $resp.Close()
    }
    $r.Ms = [math]::Round($clock.Elapsed.TotalMilliseconds)
    [pscustomobject]$r
}

$testDns = {
    param([string]$Name, [string]$Server)
    [void](Import-Module DnsClient -ErrorAction SilentlyContinue)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $ask = @{ Name = $Name; Type = 'A'; DnsOnly = $true; NoHostsFile = $true; QuickTimeout = $true; ErrorAction = 'Stop' }
    if ($Server) { $ask.Server = $Server }
    $why = ''; $got = @()
    try { $got = @(Resolve-DnsName @ask | Where-Object { $_.IPAddress }) } catch { $why = ($_.Exception.Message -replace '^.*? : ', '') }
    [pscustomobject]@{ Ok = $got.Count -gt 0; Ms = [math]::Round($clock.Elapsed.TotalMilliseconds); Why = $why }
}

function Start-Side([scriptblock]$Block, [object[]]$With) {
    $shell = [powershell]::Create()
    [void]$shell.AddScript($Block.ToString())
    foreach ($w in $With) { [void]$shell.AddArgument($w) }
    @{ Shell = $shell; Handle = $shell.BeginInvoke() }
}
function Receive-Side($Side, $IfNothing) {
    $got = $null
    if ($Side.Handle.AsyncWaitHandle.WaitOne(30000)) {
        try { $got = $Side.Shell.EndInvoke($Side.Handle) | Select-Object -Last 1 } catch { }
        $Side.Shell.Dispose()
    }
    if ($got) { $got } else { $IfNothing }
}
$noPage = [pscustomobject]@{ Ok = $false; Code = 0; Ms = 0; Body = ''; Date = $null; Error = 'no answer in 30 seconds' }
$noDns  = [pscustomobject]@{ Ok = $false; Ms = 0; Why = 'no answer in 30 seconds' }

function Get-Kind($Adapter) {
    if ("$($Adapter.InterfaceDescription) $($Adapter.Name)" -match 'VPN|WireGuard|Wintun|TAP-|PANGP|AnyConnect|Fortinet|SonicWall|Tailscale|ZeroTier|Cloudflare WARP') { return 'VPN' }
    if ("$($Adapter.PhysicalMediaType) $($Adapter.MediaType)" -match '802\.11|Wireless LAN') { return 'Wi-Fi' }
    if ("$($Adapter.PhysicalMediaType) $($Adapter.MediaType)" -match 'Wireless WAN') { return 'Cellular' }
    if ("$($Adapter.InterfaceDescription)" -match 'Bluetooth') { return 'Bluetooth' }
    if ($Adapter.Virtual -or -not $Adapter.HardwareInterface) { return 'Virtual' }
    return 'Wired'
}

$cs       = Get-CimInstance Win32_ComputerSystem
$adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue)
$up       = @($adapters | Where-Object { "$($_.Status)" -eq 'Up' })
$configs  = @(Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled = TRUE')
$realUp   = @($up | Where-Object { (Get-Kind $_) -in 'Wired', 'Wi-Fi', 'Cellular' })

$routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
    Sort-Object { [int]$_.RouteMetric + [int]$_.InterfaceMetric })
$gateways = @($routes | Where-Object { $_.NextHop -and $_.NextHop -ne '0.0.0.0' })
$gateway  = if ($gateways.Count) { "$($gateways[0].NextHop)" } else { '' }

$badAddress = $false; $goodAddress = $false; $vpn = $false
$dnsServers = @()

foreach ($a in $up) {
    $kind = Get-Kind $a
    $c = $configs | Where-Object { $_.InterfaceIndex -eq $a.ifIndex } | Select-Object -First 1
    if (-not $c -and $kind -eq 'Virtual') { continue }
    $details.Add('')
    $details.Add(('{0} ({1}): {2}, link speed {3}' -f $a.Name, $kind, $a.InterfaceDescription, $a.LinkSpeed))
    if (-not $c) { $details.Add('  No IP settings on it.'); continue }

    $v4 = @($c.IPAddress | Where-Object { $_ -match '^\d+\.' })
    $v6 = @($c.IPAddress | Where-Object { $_ -match ':' -and $_ -notmatch '^fe80' })
    $self = @($v4 | Where-Object { $_ -like '169.254.*' })
    if ($kind -in 'Wired', 'Wi-Fi', 'Cellular') {
        if ($self.Count) { $badAddress = $true }
        if ($v4.Count -gt $self.Count -or $v6.Count) { $goodAddress = $true }
    }
    $mask = @($c.IPSubnet | Where-Object { $_ -match '^\d+\.' }) | Select-Object -First 1
    $details.Add(('  Address      {0}{1}' -f $(if ($v4.Count) { $v4 -join ', ' } else { 'none (IPv4)' }), $(if ($mask) { " mask $mask" })))
    if ($v6.Count) { $details.Add(('  IPv6         {0} address(es)' -f $v6.Count)) }
    $details.Add(('  Router       {0}' -f $(if ($c.DefaultIPGateway) { $c.DefaultIPGateway -join ', ' } else { 'none' })))

    $dns = @((Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue).ServerAddresses | Where-Object { $_ -and $_ -notmatch '^fec0:' } | Select-Object -Unique)
    $details.Add(('  DNS servers  {0}' -f $(if ($dns.Count) { $dns -join ', ' } else { 'none' })))
    $dnsServers += $dns

    if ($c.DHCPEnabled) {
        $lease = if ($c.DHCPLeaseExpires) { ', lease ends {0:yyyy-MM-dd HH:mm}' -f $c.DHCPLeaseExpires } else { '' }
        $details.Add(('  DHCP         on, from {0}{1}' -f $(if ($c.DHCPServer) { $c.DHCPServer } else { 'no server found' }), $lease))
    } else { $details.Add('  DHCP         off: the address was typed in by hand') }
    if ($a.MacAddress) { $details.Add(('  MAC          {0}' -f $a.MacAddress)) }

    if ($self.Count -and $kind -in 'Wired', 'Wi-Fi') { $problems.Add("$($a.Name) has a 169.254 address: it asked the network for an address and got none. Check the cable, the Wi-Fi or the DHCP server.") }
    if ($kind -eq 'Wired' -and [double]$a.Speed -gt 0 -and [double]$a.Speed -le 100000000) { $notes.Add("$($a.Name) is linked at only $($a.LinkSpeed). A bad cable or an old switch port does that.") }
    if ($cs.PartOfDomain -and $kind -in 'Wired', 'Wi-Fi') {
        $wrong = @($dns | Where-Object { $publicDns -contains $_ })
        if ($wrong.Count) { $problems.Add("$($a.Name) uses public DNS ($($wrong -join ', ')) on a PC that is joined to a domain. Sign-in, drives and printers can fail. It should use the domain's DNS servers.") }
    }
    if ($kind -eq 'VPN') { $vpn = $true; $notes.Add("A VPN looks connected ($($a.InterfaceDescription)). It can change where traffic goes.") }
}
if (-not $up.Count) { $details.Add(''); $details.Add('No adapter is connected.') }

$down = @($adapters | Where-Object { "$($_.Status)" -ne 'Up' } | ForEach-Object { '{0} ({1})' -f $_.Name, $_.Status })
if ($down.Count) { $details.Add(''); $details.Add('Not connected: ' + ($down -join ', ')) }

$realGateways = @($gateways | Where-Object { $i = $_.ifIndex; $realUp | Where-Object { $_.ifIndex -eq $i } } | ForEach-Object { $_.NextHop } | Select-Object -Unique)
if ($realGateways.Count -gt 1) { $notes.Add("Two routers are in use at once ($($realGateways -join ', ')). Wired and Wi-Fi may be on different networks.") }

$wifiLines = New-Object System.Collections.Generic.List[string]
$wlan = @(netsh wlan show interfaces 2>&1 | ForEach-Object { "$_" })
$wifiAdapter = @($adapters | Where-Object { (Get-Kind $_) -eq 'Wi-Fi' })
$wifi = [ordered]@{}
foreach ($line in $wlan) {
    if ($line -match '^\s+(.+?)\s+:\s(.*)$' -and -not $wifi.Contains($Matches[1])) { $wifi[$Matches[1]] = $Matches[2].Trim() }
}
if ($wifi['Signal']) {
    $wifiLines.Add(('  Network {0}, signal {1}, {2}, channel {3}' -f $wifi['SSID'], $wifi['Signal'], $(if ($wifi['Band']) { $wifi['Band'] } else { $wifi['Radio type'] }), $wifi['Channel']))
    $wifiLines.Add(('  Speed down {0} / up {1} Mbps, security {2}' -f $wifi['Receive rate (Mbps)'], $wifi['Transmit rate (Mbps)'], $wifi['Authentication']))
    $signal = [int]($wifi['Signal'] -replace '\D')
    if     ($signal -lt 40) { $problems.Add("Wi-Fi signal is weak ($signal%). Move closer to the access point, or use a cable.") }
    elseif ($signal -lt 60) { $notes.Add("Wi-Fi signal is fair ($signal%). Calls and video may break up.") }
    if ($wifi['Band'] -match '^2\.4') { $notes.Add('Wi-Fi is on the 2.4 GHz band, which is slower and more crowded than 5 GHz.') }
}
elseif (-not $wifiAdapter.Count) { $wifiLines.Add('  No Wi-Fi adapter in this PC, or it is turned off in Device Manager.') }
elseif (@($wifiAdapter | Where-Object { "$($_.Status)" -eq 'Up' }).Count) {
    $wifiLines.Add('  Connected, but Windows would not show the signal. Recent Windows 11 needs an administrator or location access for it.')
}
else { $wifiLines.Add(('  Not connected ({0}).' -f (@($wifiAdapter | ForEach-Object { $_.Status }) -join ', '))) }

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$internet   = '1.1.1.1', '8.8.8.8'
$names      = 'www.msftconnecttest.com', 'outlook.office365.com'
$dnsServers = @($dnsServers | Select-Object -Unique -First 6)
$side = @{
    Trace  = Start-Side $getPage @('https://1.1.1.1/cdn-cgi/trace')
    Plain  = Start-Side $getPage @('http://www.msftconnecttest.com/connecttest.txt')
    Secure = Start-Side $getPage @('https://login.microsoftonline.com/')
}
foreach ($s in $dnsServers) { $side["at $s"] = Start-Side $testDns @($names[0], $s) }
foreach ($n in $names)      { $side["name $n"] = Start-Side $testDns @($n, '') }
$pings = Test-Ping (@($gateway) + $internet | Where-Object { $_ }) $PingCount

$gwOk = $false
if ($gateway) {
    $gw = $pings[$gateway]
    $gwOk = $gw.Ok
    if ($gw.Ok) {
        Add-Test 'OK' "Router $gateway" $gw.Text
        if ($gw.Lost / $gw.Sent -ge 0.2) { $problems.Add("The router missed $($gw.Lost) of $($gw.Sent) pings. The trouble is inside the building: Wi-Fi, cable or switch.") }
        elseif ($gw.Avg -gt 30) { $notes.Add("The router is slow to answer ($($gw.Avg) ms; under 10 is normal). Often weak or busy Wi-Fi.") }
    } else {
        $seen = @(Get-NetNeighbor -IPAddress $gateway -ErrorAction SilentlyContinue | Where-Object { "$($_.State)" -in 'Reachable', 'Stale', 'Delay', 'Probe', 'Permanent' -and $_.LinkLayerAddress -notmatch '^(00-){5}00$' })
        $gwOk = $seen.Count -gt 0
        if ($gwOk) { Add-Test 'NOTE' "Router $gateway" 'ignores pings, but it is there' }
        else { Add-Test 'FAIL' "Router $gateway" $gw.Text }
    }
} else { Add-Test 'FAIL' 'Router' 'this PC has no router address' }

$netOk = $false; $best = $null
foreach ($target in $internet) {
    $p = $pings[$target]
    if ($p.Ok) { $netOk = $true; if (-not $best -or $p.Lost -lt $best.Lost) { $best = $p } }
    Add-Test $(if ($p.Ok) { 'OK' } else { 'FAIL' }) "Internet $target" $p.Text
}
$trace = Receive-Side $side.Trace $noPage
$publicIp = if ($trace.Body -match '(?m)^ip=([0-9a-fA-F.:]+)') { $Matches[1] } else { '' }
if ($publicIp) { $netOk = $true; Add-Test 'OK' 'Secure page, no DNS needed' "$($trace.Ms) ms, public address $publicIp" }
else { Add-Test $(if ($netOk) { 'NOTE' } else { 'FAIL' }) 'Secure page, no DNS needed' $(if ($trace.Ok) { "unexpected answer (code $($trace.Code)); a filter may block 1.1.1.1" } else { $trace.Error }) }
if ($best) {
    if ($best.Lost / $best.Sent -ge 0.2) { $problems.Add("The internet missed $($best.Lost) of $($best.Sent) pings. If the router answered them all, the trouble is the modem or the provider.") }
    elseif ($best.Avg -gt 150) { $notes.Add("The internet is slow to answer ($($best.Avg) ms). Satellite and cellular lines do that; on cable or fiber it means a busy or failing line.") }
}

$dnsBad = @()
foreach ($s in $dnsServers) {
    $d = Receive-Side $side["at $s"] $noDns
    if ($d.Ok) {
        Add-Test 'OK' "DNS server $s" "$($d.Ms) ms"
        if ($d.Ms -gt 500) { $notes.Add("DNS server $s is slow ($($d.Ms) ms). Pages start late.") }
    } else { $dnsBad += $s; Add-Test 'FAIL' "DNS server $s" $d.Why }
}
$dnsOk = $false
foreach ($n in $names) {
    $d = Receive-Side $side["name $n"] $noDns
    if ($d.Ok) { $dnsOk = $true }
    Add-Test $(if ($d.Ok) { 'OK' } else { 'FAIL' }) "Look up $n" $(if ($d.Ok) { "$($d.Ms) ms" } else { $d.Why })
}
if ($dnsBad.Count -and $dnsOk) {
    if ($vpn) { $notes.Add("DNS server $($dnsBad -join ', ') does not answer. Some VPNs block it on purpose while they are connected.") }
    else { $problems.Add("DNS server $($dnsBad -join ', ') does not answer. Names still get looked up, but pages can open after a pause.") }
}
$publicDnsOk = $false
if (-not $dnsOk -and $netOk) {
    $d = Receive-Side (Start-Side $testDns @($names[0], '1.1.1.1')) $noDns
    $publicDnsOk = $d.Ok
    Add-Test $(if ($d.Ok) { 'OK' } else { 'FAIL' }) 'Public DNS 1.1.1.1, to compare' $(if ($d.Ok) { "$($d.Ms) ms" } else { $d.Why })
}

$plain = Receive-Side $side.Plain $noPage
$plainOk = $plain.Body -match 'Microsoft Connect Test'
$portal = $plain.Ok -and -not $plainOk
Add-Test $(if ($plainOk) { 'OK' } else { 'FAIL' }) 'Microsoft test page' $(
    if ($plainOk) { "$($plain.Ms) ms" } elseif ($portal) { "something else answered (code $($plain.Code))" } else { $plain.Error })
$secure = Receive-Side $side.Secure $noPage
Add-Test $(if ($secure.Ok) { 'OK' } else { 'FAIL' }) 'Microsoft 365 sign-in site' $(if ($secure.Ok) { "$($secure.Ms) ms" } else { $secure.Error })
$webOk = $plainOk -and $secure.Ok

$clockDate = @($secure.Date, $trace.Date) | Where-Object { $_ } | Select-Object -First 1
if ($clockDate) {
    $off = [math]::Round(([datetime]::UtcNow - $clockDate).TotalMinutes, 1)
    if ([math]::Abs($off) -ge 4) { $problems.Add("This PC's clock is off by $([math]::Abs($off)) minutes. Sign-in and secure pages fail when it is wrong.") }
}

$proxy = New-Object System.Collections.Generic.List[string]
$hives = @(Get-ChildItem 'Registry::HKEY_USERS' | Where-Object { $_.PSChildName -match '^S-1-(5-21|12-1)-[\d-]+$' })
foreach ($h in $hives) {
    $key = Get-ItemProperty "Registry::HKEY_USERS\$($h.PSChildName)\Software\Microsoft\Windows\CurrentVersion\Internet Settings"
    if ($key.ProxyEnable -eq 1) { $proxy.Add("  A signed-in user has a proxy set: $($key.ProxyServer)") }
    if ($key.AutoConfigURL)     { $proxy.Add('  A signed-in user has a proxy script set.') }
}
if ($proxy.Count) { $notes.Add('A proxy is set for a signed-in user. If the browser fails but this check passes, look there first.') }
$proxy.Add("  Signed-in users checked: $($hives.Count)")

$drops = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-NetworkProfile/Operational'; Id = 10001; StartTime = (Get-Date).AddHours(-24) } -MaxEvents 200)
if ($drops.Count) {
    $when = @($drops | Select-Object -First 5 | ForEach-Object { '{0:MM/dd HH:mm}' -f $_.TimeCreated }) -join ', '
    $dropText = "  Left a network $($drops.Count) time(s). Newest: $when. Sleep, restarts and VPNs count too."
    if ($drops.Count -ge 6) { $notes.Add("The PC left a network $($drops.Count) times in 24 hours. See the times below.") }
} else { $dropText = '  None found.' }

$verdict =
    if ($netOk -and $dnsOk -and $webOk) {
        if ($problems.Count) { 'ONLINE, WITH A PROBLEM. See 1 below.' }
        elseif ($notes.Count) { 'ONLINE. All tests passed, with something to look at below.' }
        else { 'OK. The router, the internet, DNS and web pages all work.' }
    }
    elseif (-not $netOk -and -not $realUp.Count) { 'NOT CONNECTED. No cable and no Wi-Fi is connected.' }
    elseif (-not $netOk -and $badAddress -and -not $goodAddress) { 'NO ADDRESS. It is connected, but the network gave it no address (DHCP).' }
    elseif (-not $netOk -and -not $gateway) { 'NO ROUTER ADDRESS. It is connected, but has no way out of the local network.' }
    elseif (-not $netOk -and -not $gwOk) { 'CANNOT REACH THE ROUTER. Look at the Wi-Fi, the cable, the switch or the router itself.' }
    elseif (-not $netOk) { 'ROUTER OK, INTERNET DOWN. Look at the modem, the firewall or the provider.' }
    elseif (-not $dnsOk -and $publicDnsOk) { 'DNS PROBLEM. The internet works, but this PC''s DNS servers do not answer.' }
    elseif (-not $dnsOk) { 'DNS PROBLEM. The internet answers, but names cannot be looked up.' }
    elseif ($portal) { 'WEB PAGES ARE CAUGHT. A sign-in page (guest Wi-Fi) or a filter is answering instead.' }
    else { 'WEB PAGES FAIL. The internet and DNS work, so look at a firewall, a filter, a proxy or the clock.' }

Write-Output "Network Check v$Version (read-only) | $env:COMPUTERNAME | $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
Write-Output ''
Write-Output "VERDICT: $verdict"
Write-Output ''
Write-Output 'FLAGS, worst first'
$n = 1
foreach ($f in @($problems) + @($notes)) { Write-Output "  $n. $f"; $n++ }
if ($n -eq 1) { Write-Output $(if ($verdict -like 'OK*') { '  Nothing flagged.' } else { '  Nothing more. The failed tests below show where it stops.' }) }
Write-Output ''
Write-Output 'TESTS, from this PC outwards'
$tests | Write-Output
Write-Output ''
Write-Output 'WI-FI'
$wifiLines | Write-Output
Write-Output ''
Write-Output 'CONNECTED ADAPTERS'
$details | Select-Object -Skip 1 | Write-Output
Write-Output ''
Write-Output 'PROXY'
$proxy | Write-Output
Write-Output ''
Write-Output 'DROPPED CONNECTIONS, last 24 hours'
Write-Output $dropText
Write-Output ''
Write-Output 'CANNOT SEE'
Write-Output '  This is a few seconds, not the whole day. A fault that comes and goes can be missed.'
Write-Output '  Not a speed test. As SYSTEM it uses no user proxy, browser add-on or mapped drive.'
Write-Output '  If a remote tool brought you this, the PC was online by then.'
Write-Output ''
Write-Output 'End of Network Check. Nothing was changed.'
exit 0
