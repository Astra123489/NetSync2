# NetSync2.Core.ps1 - shared functions for NetSync2 (offline, no external dependencies)
# Dot-source this file. Set $script:NSBaseDir before calling config/state/log functions.

if (-not $script:NSBaseDir) { $script:NSBaseDir = Join-Path $env:ProgramData 'NetSync2' }
$script:NSVirtualPattern = 'Loopback|vEthernet|Tailscale|VMware|VMnet|VirtualBox|ZeroTier|WireGuard|OpenVPN|Wintun|Bluetooth|Npcap|Hyper-V|Virtual Adapter'

function Get-NSConfig {
    $path = Join-Path $script:NSBaseDir 'config.json'
    if (-not (Test-Path -Path $path)) { throw "NetSync2 config not found: $path" }
    return (Get-Content -Path $path -Raw | ConvertFrom-Json)
}

function Get-NSState {
    $path = Join-Path $script:NSBaseDir 'state.json'
    if (Test-Path -Path $path) {
        try {
            $st = Get-Content -Path $path -Raw | ConvertFrom-Json
            if ($st.Role -notin @('host', 'client')) { $st.Role = 'client' }
            if ($st.Mode -notin @('auto', 'manual')) { $st.Mode = 'auto' }
            return $st
        } catch { }
    }
    return [pscustomobject]@{ Role = 'client'; Mode = 'auto'; Updated = (Get-Date).ToString('o') }
}

function Save-NSState {
    param($State)
    $State | Add-Member -NotePropertyName Updated -NotePropertyValue ((Get-Date).ToString('o')) -Force
    $path = Join-Path $script:NSBaseDir 'state.json'
    ($State | ConvertTo-Json) | Set-Content -Path $path -Encoding UTF8
}

function Write-NSLog {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    try {
        $logPath = Join-Path $script:NSBaseDir 'netsync2.log'
        if ((Test-Path -Path $logPath) -and ((Get-Item -Path $logPath).Length -gt 1048576)) {
            Move-Item -Path $logPath -Destination (Join-Path $script:NSBaseDir 'netsync2.old.log') -Force -ErrorAction SilentlyContinue
        }
        $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
        Add-Content -Path $logPath -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch { }
}

function Get-NSWiredAdapterCandidates {
    # Physical wired Ethernet adapters only. Excludes Wi-Fi, USB tethering (RNDIS),
    # VPNs/virtual adapters, and Bluetooth - so the cable link never resolves to
    # the laptop's Wi-Fi or the PC's Tablet tether by accident.
    Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.Virtual -ne $true -and
        $_.PhysicalMediaType -eq '802.3' -and
        $_.Name -notmatch $script:NSVirtualPattern -and
        $_.InterfaceDescription -notmatch $script:NSVirtualPattern -and
        $_.Name -notmatch 'Wi-?Fi|Wireless|WLAN|Bluetooth|Tether' -and
        $_.InterfaceDescription -notmatch 'RNDIS|Remote NDIS|Wi-?Fi|Wireless|WLAN|802\.11|Bluetooth|Tether'
    } | Sort-Object @{ Expression = { if ($_.Status -eq 'Up') { 0 } else { 1 } } }, @{ Expression = { if ($_.Name -match '^Ethernet') { 0 } else { 1 } } }, ifIndex
}

function Get-NSPrivateAdapter {
    param($Config)
    $name = [string]$Config.PrivateAdapter
    if ($name) {
        $a = Get-NetAdapter -Name $name -ErrorAction SilentlyContinue
        if ($a) { return $a }
    }
    # Configured name does not exist on this PC (for example a different adapter
    # name than was recorded). Fall back only to a real wired Ethernet adapter.
    return Get-NSWiredAdapterCandidates | Select-Object -First 1
}

function Get-NSPublicAdapter {
    param($Config)
    $privAdapter = Get-NSPrivateAdapter -Config $Config
    $privName = if ($privAdapter) { $privAdapter.Name } else { '' }
    $upAdapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' } | Select-Object -ExpandProperty Name)
    $routes = @(
        Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object {
                $_.InterfaceAlias -ne $privName -and
                $_.InterfaceAlias -notmatch $script:NSVirtualPattern -and
                $_.NextHop -ne '0.0.0.0' -and
                ($upAdapters -contains $_.InterfaceAlias)
            } |
            Sort-Object RouteMetric, InterfaceMetric
    )
    if ($routes.Count -eq 0) { return $null }
    $preferred = $routes | Where-Object { $_.InterfaceAlias -eq $Config.PreferredPublicAdapter } | Select-Object -First 1
    if ($preferred) { return $preferred.InterfaceAlias }
    return $routes[0].InterfaceAlias
}

function Test-NSHostActive {
    param($Config)
    $adapter = Get-NSPrivateAdapter -Config $Config
    if (-not $adapter) { return $false }
    $ip = Get-NetIPAddress -InterfaceAlias $adapter.Name -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
        $_.IPAddress -eq '192.168.137.1' -and $_.AddressState -notin @('Duplicate', 'Tentative')
    } | Select-Object -First 1
    if (-not $ip) { return $false }
    $svc = Get-Service SharedAccess -ErrorAction SilentlyContinue
    if (-not $svc -or $svc.Status -ne 'Running') { return $false }
    return $true
}

function Get-NSLeaseIp {
    param($Config)
    $adapter = Get-NSPrivateAdapter -Config $Config
    if (-not $adapter) { return $null }
    $exclude = @('192.168.137.1')
    $ip = Get-NetIPAddress -InterfaceAlias $adapter.Name -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
        $_.PrefixOrigin -eq 'Dhcp' -and
        $_.IPAddress -notlike '169.254.*' -and
        $exclude -notcontains $_.IPAddress -and
        $_.AddressState -notin @('Duplicate', 'Tentative')
    } | Select-Object -First 1
    if ($ip) { return $ip.IPAddress }
    return $null
}

function Get-NSAdapterIps {
    param($Config)
    $adapter = Get-NSPrivateAdapter -Config $Config
    if (-not $adapter) { return @() }
    return @(Get-NetIPAddress -InterfaceAlias $adapter.Name -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.AddressState -notin @('Duplicate', 'Tentative') } |
        Select-Object -ExpandProperty IPAddress)
}

function Disable-NSAllSharing {
    try {
        $m = New-Object -ComObject HNetCfg.HNetShare
        foreach ($c in @($m.EnumEveryConnection)) {
            try {
                $p = $m.NetConnectionProps($c)
                if (-not $p) { continue }
                $cfg = $m.INetSharingConfigurationForINetConnection($c)
                if ($cfg.SharingEnabled) { $cfg.DisableSharing() }
            } catch {
                Write-NSLog "DisableSharing warning: $($_.Exception.Message)" 'WARN'
            }
        }
    } catch {
        Write-NSLog "HNetCfg unavailable while disabling sharing: $($_.Exception.Message)" 'WARN'
    }
}

function Get-NSSharingList {
    $result = @()
    try {
        $m = New-Object -ComObject HNetCfg.HNetShare
        foreach ($c in @($m.EnumEveryConnection)) {
            try {
                $p = $m.NetConnectionProps($c)
                if (-not $p) { continue }
                $cfg = $m.INetSharingConfigurationForINetConnection($c)
                $result += [pscustomobject]@{ Name = $p.Name; SharingEnabled = [bool]$cfg.SharingEnabled; Type = [int]$cfg.SharingConnectionType }
            } catch { }
        }
    } catch { }
    return $result
}

function Set-NSClientRole {
    param($Config)
    $adapter = Get-NSPrivateAdapter -Config $Config
    if (-not $adapter) { throw 'Private Ethernet adapter not found.' }
    $priv = $adapter.Name

    Disable-NSAllSharing

    $svc = Get-Service SharedAccess -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Stopped') {
        try {
            Stop-Service SharedAccess -Force -ErrorAction Stop
            $svc.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(10))
        } catch {
            Write-NSLog "Stopping SharedAccess warning: $($_.Exception.Message)" 'WARN'
        }
    }
    if ($svc) { Set-Service SharedAccess -StartupType Manual -ErrorAction SilentlyContinue }

    # Remove a leftover ICS address if one remains
    try {
        Get-NetIPAddress -InterfaceAlias $priv -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -eq '192.168.137.1' } |
            ForEach-Object { Remove-NetIPAddress -InterfaceAlias $priv -IPAddress '192.168.137.1' -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue }
    } catch { }

    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $null = netsh interface ipv4 set address name="$priv" source=dhcp 2>&1
        $null = netsh interface ipv4 set dnsservers name="$priv" source=dhcp 2>&1
    } finally { $ErrorActionPreference = $prev }

    try { Set-NetIPInterface -InterfaceAlias $priv -AddressFamily IPv4 -Dhcp Enabled -ErrorAction SilentlyContinue } catch { }

    try {
        $nicCfg = Get-CimInstance Win32_NetworkAdapterConfiguration -Filter "SettingID='$($adapter.InterfaceGuid)'" -ErrorAction SilentlyContinue
        if ($nicCfg) {
            $res = Invoke-CimMethod -InputObject $nicCfg -MethodName EnableDHCP -ErrorAction SilentlyContinue
            if ($res -and $res.ReturnValue -notin @(0, 1)) {
                Write-NSLog "EnableDHCP returned $($res.ReturnValue) on '$priv'" 'WARN'
            }
        }
    } catch { }

    $iface = Get-NetIPInterface -InterfaceAlias $priv -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $iface -or $iface.Dhcp -ne 'Enabled') { throw "Could not enable DHCP on '$priv'." }
    return $true
}

function Set-NSHostRole {
    param($Config)
    $adapter = Get-NSPrivateAdapter -Config $Config
    if (-not $adapter) { throw 'Private Ethernet adapter not found.' }
    $priv = $adapter.Name
    $pub = Get-NSPublicAdapter -Config $Config
    if (-not $pub) { throw "No internet source adapter is connected on this $($Config.Side)." }

    Set-Service SharedAccess -StartupType Automatic -ErrorAction SilentlyContinue
    Disable-NSAllSharing
    Start-Sleep -Milliseconds 400

    $m = New-Object -ComObject HNetCfg.HNetShare
    $pubConn = $null; $privConn = $null
    foreach ($c in @($m.EnumEveryConnection)) {
        try {
            $p = $m.NetConnectionProps($c)
            if (-not $p) { continue }
            if ($p.Name -eq $pub) { $pubConn = $c }
            elseif ($p.Name -eq $priv) { $privConn = $c }
        } catch { }
    }
    if (-not $pubConn -or -not $privConn) { throw "Could not resolve ICS connections for public='$pub' / private='$priv'." }

    $pubCfg = $m.INetSharingConfigurationForINetConnection($pubConn)
    $privCfg = $m.INetSharingConfigurationForINetConnection($privConn)
    $pubCfg.EnableSharing(0)
    $privCfg.EnableSharing(1)
    if ((Get-Service SharedAccess).Status -ne 'Running') { Start-Service SharedAccess -ErrorAction SilentlyContinue }

    $deadline = (Get-Date).AddSeconds(25)
    $active = $false
    while ((Get-Date) -lt $deadline) {
        if (Test-NSHostActive -Config $Config) { $active = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if (-not $active) {
        $dup = Get-NetIPAddress -InterfaceAlias $priv -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -eq '192.168.137.1' -and $_.AddressState -eq 'Duplicate' }
        if ($dup) { throw "IP conflict: 192.168.137.1 is already in use on '$priv' (the other PC may still be sharing)." }
        throw "Timed out waiting for ICS to become active on '$priv'."
    }

    return [pscustomobject]@{ PublicAdapter = $pub; PrivateAdapter = $priv }
}

function Start-NSDhcpRenew {
    param($Config)
    $adapter = Get-NSPrivateAdapter -Config $Config
    if (-not $adapter) { return }
    # Don't pile up ipconfig processes when no DHCP server answers for a while.
    if (Get-Process -Name 'ipconfig' -ErrorAction SilentlyContinue) { return }
    try {
        Start-Process -FilePath 'ipconfig.exe' -ArgumentList '/renew', "`"$($adapter.Name)`"" -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
    } catch {
        Write-NSLog "Could not start DHCP renew: $($_.Exception.Message)" 'WARN'
    }
}

function Invoke-NSHttp {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [string]$Method = 'GET',
        [int]$TimeoutMs = 3000,
        [string]$PairKey = ''
    )
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = $Method
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    $req.Proxy = $null
    $req.KeepAlive = $false
    if ($PairKey) { $req.Headers.Add('X-NetSync-Key', $PairKey) }
    if ($Method -eq 'POST') { $req.ContentLength = 0 }
    $resp = $req.GetResponse()
    try {
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $raw = $reader.ReadToEnd()
        if (-not $raw) { return [pscustomobject]@{ ok = $true } }
        return ($raw | ConvertFrom-Json)
    } finally {
        $resp.Close()
    }
}

function Get-NSLocalStatus {
    param($Config)
    $state = Get-NSState
    $adapter = Get-NSPrivateAdapter -Config $Config
    $priv = if ($adapter) { $adapter.Name } else { $null }
    $pub = Get-NSPublicAdapter -Config $Config
    $lease = Get-NSLeaseIp -Config $Config
    $ethIp = $null
    if ($priv) {
        if ($lease) { $ethIp = $lease }
        else {
            $ips = @(Get-NSAdapterIps -Config $Config)
            if ($ips.Count -gt 0) { $ethIp = $ips[0] }
        }
    }
    return [ordered]@{
        ok               = $true
        side             = [string]$Config.Side
        role             = [string]$state.Role
        mode             = [string]$state.Mode
        isHost           = [bool](Test-NSHostActive -Config $Config)
        hasInternet      = [bool]$pub
        publicAdapter    = $pub
        preferredPublic  = [string]$Config.PreferredPublicAdapter
        privateAdapter   = $priv
        ethIp            = $ethIp
        leaseIp          = $lease
        peerSide         = [string]$Config.PeerSide
        hostPriority     = [int]$Config.HostPriority
        timestamp        = (Get-Date).ToString('o')
    }
}
