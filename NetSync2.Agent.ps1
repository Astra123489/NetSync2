# NetSync2.Agent.ps1 - background agent (runs as SYSTEM via scheduled task)
# Serves the local UI API on 127.0.0.1 and talks to the peer over IPv6 link-local
# multicast on the Ethernet adapter. All offline; no static IP is added to Ethernet.

param([string]$BaseDir = (Join-Path $env:ProgramData 'NetSync2'))

$ErrorActionPreference = 'Stop'
$script:NSBaseDir = $BaseDir
. (Join-Path $BaseDir 'NetSync2.Core.ps1')

$config = Get-NSConfig
$script:NSConfig = $config
$script:SwitchInProgress = $false
$script:LastRenewAt = [datetime]::MinValue
$script:LastHostApplyAttempt = [datetime]::MinValue
$script:LastAutoActionAt = [datetime]::MinValue
$script:LastPeerRefresh = [datetime]::MinValue
$script:PeerStatus = $null
$script:PeerStatusAt = [datetime]::MinValue

# Peer transport: IPv6 link-local multicast. This works on the Ethernet link
# regardless of IPv4 state (APIPA, DHCP lease, or ICS host address).
$script:UdpPort = 19385
if ($null -ne $config.UdpPort) { $script:UdpPort = [int]$config.UdpPort }
$script:UdpGroupText = 'ff02::137:1938'
$script:UdpSocket = $null
$script:UdpIfIndex = 0
$script:LastTransportAttempt = [datetime]::MinValue
$script:TransportWarned = $false
$script:PeerReplyCache = @{}

function Send-NSResponse {
    param($Context, [int]$StatusCode, $Payload)
    $json = ($Payload | ConvertTo-Json -Compress -Depth 8)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $resp = $Context.Response
    $resp.StatusCode = $StatusCode
    $resp.ContentType = 'application/json; charset=utf-8'
    $resp.ContentLength64 = $bytes.Length
    $resp.OutputStream.Write($bytes, 0, $bytes.Length)
    $resp.OutputStream.Close()
}

# ---------------- UDP multicast transport ----------------

function Send-NSUdpJson {
    param([string]$Json)
    if (-not $script:UdpSocket) { return $false }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Json)
    if ($bytes.Length -gt 60000) { throw 'Peer message is too large.' }
    $dest = [System.Net.IPAddress]::Parse($script:UdpGroupText)
    $dest.ScopeId = [long]$script:UdpIfIndex
    $ep = New-Object System.Net.IPEndPoint($dest, $script:UdpPort)
    [void]$script:UdpSocket.SendTo($bytes, $ep)
    return $true
}

function Receive-NSUdpDatagram {
    param([int]$WaitMs = 0)
    if (-not $script:UdpSocket) { return $null }
    $pollUs = 0
    if ($WaitMs -gt 0) { $pollUs = [int]($WaitMs * 1000) }
    if (-not $script:UdpSocket.Poll($pollUs, [System.Net.Sockets.SelectMode]::SelectRead)) { return $null }
    $remote = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::IPv6Any, 0)
    $buf = New-Object byte[] 65535
    try {
        $n = $script:UdpSocket.ReceiveFrom($buf, [ref]$remote)
    } catch {
        return $null
    }
    if ($n -le 0) { return $null }
    try {
        $txt = [System.Text.Encoding]::UTF8.GetString($buf, 0, $n)
        $obj = $txt | ConvertFrom-Json
    } catch {
        return $null
    }
    return [pscustomobject]@{ Data = $obj; Remote = $remote }
}

function Initialize-NSPeerTransport {
    param($Config)
    $script:LastTransportAttempt = Get-Date
    try {
        $privAdapter = Get-NSPrivateAdapter -Config $Config
        if (-not $privAdapter) { throw 'No wired Ethernet adapter found.' }
        $ifIndex = [int]$privAdapter.ifIndex
        if ($ifIndex -le 0) { throw "Adapter '$($privAdapter.Name)' has no interface index." }

        $udp = New-Object System.Net.Sockets.Socket([System.Net.Sockets.AddressFamily]::InterNetworkV6, [System.Net.Sockets.SocketType]::Dgram, [System.Net.Sockets.ProtocolType]::Udp)
        try {
            $udp.SetSocketOption([System.Net.Sockets.SocketOptionLevel]::Socket, [System.Net.Sockets.SocketOptionName]::ReuseAddress, $true)
            $udp.Bind((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::IPv6Any, $script:UdpPort)))
            $group = [System.Net.IPAddress]::Parse($script:UdpGroupText)
            $mcastOpt = New-Object System.Net.Sockets.IPv6MulticastOption($group, [long]$ifIndex)
            $udp.SetSocketOption([System.Net.Sockets.SocketOptionLevel]::IPv6, [System.Net.Sockets.SocketOptionName]::AddMembership, $mcastOpt)
        } catch {
            try { $udp.Close() } catch { }
            throw
        }

        $script:UdpIfIndex = $ifIndex
        $script:UdpSocket = $udp
        $script:TransportWarned = $false
        Write-NSLog "NetSync2 peer transport listening on [$($script:UdpGroupText)]:$($script:UdpPort) via '$($privAdapter.Name)' (ifIndex $ifIndex)."
        return $true
    } catch {
        if (-not $script:TransportWarned) {
            Write-NSLog "Peer transport not ready: $($_.Exception.Message) (will keep retrying; local UI stays available)." 'WARN'
            $script:TransportWarned = $true
        }
        return $false
    }
}

function Invoke-NSPeer {
    param(
        $Config,
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$Method = 'GET',
        [int]$TimeoutMs = 3000
    )
    $id = [guid]::NewGuid().ToString('N')
    $req = [ordered]@{
        ns     = 'NetSync2'
        type   = 'req'
        id     = $id
        from   = [string]$Config.Side
        key    = [string]$Config.PairKey
        path   = $Path
        method = $Method
    }
    $json = $req | ConvertTo-Json -Compress
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    $maxAttempts = 1
    if ($TimeoutMs -lt 5000) { $maxAttempts = 3 }
    elseif ($TimeoutMs -lt 15000) { $maxAttempts = 2 }
    $interval = [Math]::Max(300, [int]($TimeoutMs / ($maxAttempts + 1)))
    $nextSend = [datetime]::MinValue
    $sent = 0

    while ((Get-Date) -lt $deadline) {
        $now = Get-Date
        if ($sent -lt $maxAttempts -and $now -ge $nextSend) {
            $sent++
            try { [void](Send-NSUdpJson -Json $json) }
            catch { Write-NSLog "Peer send failed: $($_.Exception.Message)" 'WARN' }
            $nextSend = $now.AddMilliseconds($interval)
        }

        $remainingMs = [int][Math]::Max(1, ($deadline - (Get-Date)).TotalMilliseconds)
        $waitMs = [Math]::Min(150, $remainingMs)
        $dg = Receive-NSUdpDatagram -WaitMs $waitMs
        if (-not $dg) { continue }
        $d = $dg.Data

        if ($d.ns -ne 'NetSync2') { continue }

        if ($d.type -eq 'res') {
            if ($d.id -eq $id -and $d.from -eq [string]$Config.PeerSide -and $d.key -eq [string]$Config.PairKey) {
                $status = 200
                if ($null -ne $d.status) { $status = [int]$d.status }
                if ($status -lt 200 -or $status -ge 300) {
                    $msg = 'Request failed'
                    if ($d.payload -and $d.payload.error) { $msg = [string]$d.payload.error }
                    throw $msg
                }
                if ($null -ne $d.payload) { return $d.payload }
                return [pscustomobject]@{ ok = $true }
            }
            continue
        }

        if ($d.type -eq 'req' -and $d.from -ne [string]$Config.Side) {
            # Answer peer requests while we are waiting for our own reply, so two
            # agents polling each other at the same time cannot deadlock.
            try { Handle-NSUdpDatagram -Config $Config -Data $d -Remote $dg.Remote }
            catch { Write-NSLog "UDP handling error: $($_.Exception.Message)" 'ERROR' }
        }
    }

    throw "No response from the other PC ($($Config.PeerSide)) over Ethernet. Check the cable, that it is powered on, and that NetSync2 is installed and running there."
}

function Invoke-NSPeerAction {
    param($Config, [string]$Path, [string]$Method)

    $query = ''
    $idx = $Path.IndexOf('?')
    if ($idx -ge 0) {
        $query = $Path.Substring($idx + 1)
        $Path = $Path.Substring(0, $idx)
    }
    $Path = $Path.TrimEnd('/')
    if (-not $Path) { $Path = '/' }
    if (-not $Method) { $Method = 'GET' }

    if ($Method -eq 'GET' -and $Path -eq '/peer-status') {
        return (Get-NSLocalStatus -Config $Config)
    }

    if ($Method -eq 'POST' -and $Path -eq '/do-become-client') {
        try {
            Set-NSClientRole -Config $Config | Out-Null
            $state = Get-NSState
            $state.Role = 'client'
            Save-NSState -State $state
            Start-NSDhcpRenew -Config $Config
            $script:LastRenewAt = Get-Date
            Write-NSLog 'Peer requested client role; local sharing released.'
            return [ordered]@{ ok = $true; newRole = 'client' }
        } catch {
            Write-NSLog "Peer /do-become-client failed: $($_.Exception.Message)" 'ERROR'
            return [ordered]@{ ok = $false; error = $_.Exception.Message }
        }
    }

    if ($Method -eq 'POST' -and $Path -eq '/do-prepare-host') {
        $pub = Get-NSPublicAdapter -Config $Config
        if (-not $pub) {
            return [ordered]@{ ok = $false; error = "The other PC ($($Config.Side)) has no internet source to share (check its network connection)." }
        }
        return [ordered]@{ ok = $true; publicAdapter = $pub }
    }

    if ($Method -eq 'POST' -and $Path -eq '/do-activate-host') {
        try {
            $info = Set-NSHostRole -Config $Config
            $state = Get-NSState
            $state.Role = 'host'
            Save-NSState -State $state
            Write-NSLog "Peer requested host role; sharing '$($info.PublicAdapter)' -> '$($info.PrivateAdapter)'."
            return [ordered]@{ ok = $true; publicAdapter = $info.PublicAdapter }
        } catch {
            Write-NSLog "Peer /do-activate-host failed: $($_.Exception.Message)" 'ERROR'
            return [ordered]@{ ok = $false; error = $_.Exception.Message }
        }
    }

    if ($Method -eq 'POST' -and $Path -eq '/do-notify') {
        $state = Get-NSState
        if ($state.Role -eq 'client') {
            Start-NSDhcpRenew -Config $Config
            $script:LastRenewAt = Get-Date
        }
        return [ordered]@{ ok = $true }
    }

    if ($Method -eq 'POST' -and $Path -eq '/do-set-mode') {
        $mode = ''
        if ($query -match '(?:^|&)mode=([^&]+)') {
            $mode = [System.Uri]::UnescapeDataString($Matches[1])
        }
        if ($mode -in @('auto', 'manual')) {
            $state = Get-NSState
            $state.Mode = $mode
            Save-NSState -State $state
            if ($mode -eq 'auto') { $script:LastAutoActionAt = [datetime]::MinValue }
        }
        return [ordered]@{ ok = $true; mode = $mode }
    }

    return [ordered]@{ ok = $false; error = 'Not found' }
}

function Handle-NSUdpDatagram {
    param($Config, $Data, $Remote)
    if ($null -eq $Data -or $Data.ns -ne 'NetSync2' -or $Data.type -ne 'req') { return }
    if ($Data.from -eq [string]$Config.Side) { return }
    if ($Data.from -ne [string]$Config.PeerSide) { return }
    if ([string]$Data.key -ne [string]$Config.PairKey) { return }

    # Peer control is only accepted from IPv6 link-local addresses on the link.
    $remoteAddr = $null
    try { $remoteAddr = $Remote.Address.ToString() } catch { }
    if (-not $remoteAddr -or $remoteAddr -notmatch '^fe80:') { return }

    $id = [string]$Data.id
    if (-not $id) { return }
    $path = [string]$Data.path
    $method = [string]$Data.method
    if (-not $method) { $method = 'GET' }

    $now = Get-Date
    $replyJson = $null
    if ($script:PeerReplyCache.ContainsKey($id)) {
        $entry = $script:PeerReplyCache[$id]
        if (($now - $entry.At).TotalSeconds -lt 120) { $replyJson = $entry.Json }
        else { [void]$script:PeerReplyCache.Remove($id) }
    }

    if (-not $replyJson) {
        try { $payload = Invoke-NSPeerAction -Config $Config -Path $path -Method $method }
        catch { $payload = [ordered]@{ ok = $false; error = $_.Exception.Message } }
        $reply = [ordered]@{
            ns      = 'NetSync2'
            type    = 'res'
            id      = $id
            from    = [string]$Config.Side
            to      = [string]$Data.from
            key     = [string]$Config.PairKey
            status  = 200
            payload = $payload
        }
        $replyJson = $reply | ConvertTo-Json -Compress -Depth 8
        $script:PeerReplyCache[$id] = @{ At = $now; Json = $replyJson }

        if ($script:PeerReplyCache.Count -gt 64) {
            foreach ($k in @($script:PeerReplyCache.Keys)) {
                if (((Get-Date) - $script:PeerReplyCache[$k].At).TotalSeconds -gt 120) {
                    [void]$script:PeerReplyCache.Remove($k)
                }
            }
            if ($script:PeerReplyCache.Count -gt 64) {
                $oldest = $script:PeerReplyCache.Keys | Sort-Object { $script:PeerReplyCache[$_].At } | Select-Object -First 1
                if ($oldest) { [void]$script:PeerReplyCache.Remove($oldest) }
            }
        }
    }

    try { [void](Send-NSUdpJson -Json $replyJson) }
    catch { Write-NSLog "Could not send peer reply: $($_.Exception.Message)" 'WARN' }
}

function Get-NSFreshPeer {
    param($Config)
    try {
        $ps = Invoke-NSPeer -Config $Config -Path '/peer-status' -Method 'GET' -TimeoutMs 900
        if ($ps -and $ps.ok -and $ps.side -ne $Config.Side) {
            $script:PeerStatus = $ps
            $script:PeerStatusAt = Get-Date
            return $ps
        }
    } catch { }
    return $null
}

function Get-NSPeerSummary {
    param($Peer)
    if (-not $Peer) { return @{ reachable = $false } }
    return @{
        reachable     = $true
        side          = $Peer.side
        role          = $Peer.role
        mode          = $Peer.mode
        isHost        = [bool]$Peer.isHost
        hasInternet   = [bool]$Peer.hasInternet
        publicAdapter = $Peer.publicAdapter
        ethIp         = $Peer.ethIp
        leaseIp       = $Peer.leaseIp
        hostPriority  = $Peer.hostPriority
    }
}

# ---------------- role switching ----------------

function Switch-NSToHost {
    param($Config, [switch]$Explicit)
    if ($script:SwitchInProgress) { return [pscustomobject]@{ ok = $false; error = 'A switch is already in progress. Please wait.' } }
    $script:SwitchInProgress = $true
    try {
        $state = Get-NSState
        $pub = Get-NSPublicAdapter -Config $Config
        if (-not $pub) {
            if ((Test-NSHostActive -Config $Config) -eq $false) {
                return [pscustomobject]@{ ok = $false; error = "This $($Config.Side) has no internet source to share (check '$($Config.PreferredPublicAdapter)' / network connection)." }
            }
        }

        # If the peer is currently hosting, ask it to release first.
        $peer = Get-NSFreshPeer -Config $Config
        if ($peer -and $peer.isHost) {
            Write-NSLog "Peer '$($peer.side)' is hosting; asking it to switch to client first."
            try {
                $r = Invoke-NSPeer -Config $Config -Path '/do-become-client' -Method 'POST' -TimeoutMs 30000
                if (-not $r.ok) { return [pscustomobject]@{ ok = $false; error = [string]$r.error } }
            } catch {
                return [pscustomobject]@{ ok = $false; error = "Could not ask the other PC to stop sharing: $($_.Exception.Message)" }
            }
            # Give Windows a moment to drop the peer's 192.168.137.1 address.
            Start-Sleep -Milliseconds 1500
        }

        try {
            $info = Set-NSHostRole -Config $Config
        } catch {
            return [pscustomobject]@{ ok = $false; error = $_.Exception.Message }
        }

        $state = Get-NSState
        $state.Role = 'host'
        if ($Explicit) { $state.Mode = 'manual' }
        Save-NSState -State $state

        Write-NSLog "Switched to HOST: '$($info.PublicAdapter)' -> '$($info.PrivateAdapter)' (192.168.137.1)"
        try { $null = Invoke-NSPeer -Config $Config -Path '/do-notify' -Method 'POST' -TimeoutMs 1500 } catch { }
        $script:LastAutoActionAt = Get-Date
        return [pscustomobject]@{
            ok      = $true
            newRole = 'host'
            message = "This $($Config.Side) is now sharing '$($info.PublicAdapter)' internet over '$($info.PrivateAdapter)' (192.168.137.1)."
        }
    } finally {
        $script:SwitchInProgress = $false
    }
}

function Switch-NSToClient {
    param($Config, [switch]$Explicit)
    if ($script:SwitchInProgress) { return [pscustomobject]@{ ok = $false; error = 'A switch is already in progress. Please wait.' } }
    $script:SwitchInProgress = $true
    try {
        $peer = $null
        try { $peer = Get-NSFreshPeer -Config $Config } catch { $peer = $null }
        if (-not $peer) {
            return [pscustomobject]@{ ok = $false; error = "Can't reach the other PC ($($Config.PeerSide)) over Ethernet. Check the cable, that it is powered on, and that NetSync2 is installed there." }
        }

        if (-not $peer.isHost) {
            if (-not $peer.hasInternet) {
                return [pscustomobject]@{ ok = $false; error = "The other PC ($($peer.side)) has no internet source to share (check its network connection)." }
            }
            try {
                $r = Invoke-NSPeer -Config $Config -Path '/do-prepare-host' -Method 'POST' -TimeoutMs 4000
                if (-not $r.ok) { return [pscustomobject]@{ ok = $false; error = [string]$r.error } }
            } catch {
                return [pscustomobject]@{ ok = $false; error = "The other PC did not accept the host role: $($_.Exception.Message)" }
            }
        }

        # Release local sharing first so the peer can take 192.168.137.1 cleanly.
        try {
            Set-NSClientRole -Config $Config | Out-Null
        } catch {
            return [pscustomobject]@{ ok = $false; error = "Failed to switch this PC to DHCP: $($_.Exception.Message)" }
        }

        if (-not $peer.isHost) {
            try {
                $r = Invoke-NSPeer -Config $Config -Path '/do-activate-host' -Method 'POST' -TimeoutMs 30000
                if (-not $r.ok) { throw ([string]$r.error) }
            } catch {
                $actErr = $_.Exception.Message
                if (Get-NSPublicAdapter -Config $Config) {
                    try {
                        Set-NSHostRole -Config $Config | Out-Null
                        $st = Get-NSState; $st.Role = 'host'; $st.Mode = 'manual'; Save-NSState -State $st
                    } catch { Write-NSLog "Rollback to host failed: $($_.Exception.Message)" 'ERROR' }
                }
                return [pscustomobject]@{ ok = $false; error = "The other PC could not start sharing: $actErr" }
            }
        }

        # Wait for the DHCP lease from the peer.
        $lease = $null
        $deadline = (Get-Date).AddSeconds(25)
        $lastKick = [datetime]::MinValue
        while ((Get-Date) -lt $deadline) {
            $lease = Get-NSLeaseIp -Config $Config
            if ($lease) { break }
            if (((Get-Date) - $lastKick).TotalSeconds -ge 6) {
                Start-NSDhcpRenew -Config $Config
                $script:LastRenewAt = Get-Date
                $lastKick = Get-Date
            }
            Start-Sleep -Milliseconds 500
        }

        if (-not $lease) {
            # Roll back to hosting if this PC has an internet source.
            if (Get-NSPublicAdapter -Config $Config) {
                try { $null = Invoke-NSPeer -Config $Config -Path '/do-become-client' -Method 'POST' -TimeoutMs 30000 } catch { }
                Start-Sleep -Milliseconds 1200
                try {
                    Set-NSHostRole -Config $Config | Out-Null
                    $st = Get-NSState; $st.Role = 'host'; $st.Mode = 'manual'; Save-NSState -State $st
                    try { $null = Invoke-NSPeer -Config $Config -Path '/do-notify' -Method 'POST' -TimeoutMs 1500 } catch { }
                } catch { Write-NSLog "Rollback to host failed: $($_.Exception.Message)" 'ERROR' }
            }
            return [pscustomobject]@{ ok = $false; error = 'Switched, but no DHCP lease was received from the other PC within 25s; restored sharing where possible.' }
        }

        $state = Get-NSState
        $state.Role = 'client'
        if ($Explicit) { $state.Mode = 'manual' }
        Save-NSState -State $state
        Write-NSLog "Switched to CLIENT: lease $lease from peer."
        $script:LastAutoActionAt = Get-Date
        return [pscustomobject]@{
            ok      = $true
            newRole = 'client'
            ip      = $lease
            message = "This $($Config.Side) is now receiving internet from the other PC (Ethernet IP: $lease)."
        }
    } finally {
        $script:SwitchInProgress = $false
    }
}

function Invoke-NSWatchdog {
    param($Config)
    if ($script:SwitchInProgress) { return }
    $now = Get-Date

    $state = Get-NSState
    $myHost = Test-NSHostActive -Config $Config
    $lease = Get-NSLeaseIp -Config $Config
    $pub = Get-NSPublicAdapter -Config $Config

    # Reconcile state file with reality.
    if ($state.Role -eq 'host' -and -not $myHost) {
        if ($pub -and (($now - $script:LastHostApplyAttempt).TotalSeconds -ge 12)) {
            $script:LastHostApplyAttempt = $now
            try {
                Set-NSHostRole -Config $Config | Out-Null
                Write-NSLog 'Watchdog: re-established host sharing.'
                $myHost = $true
            } catch {
                Write-NSLog "Watchdog: host re-apply failed: $($_.Exception.Message)" 'WARN'
            }
        }
    } elseif ($state.Role -eq 'client' -and $myHost) {
        try {
            Set-NSClientRole -Config $Config | Out-Null
            Write-NSLog 'Watchdog: cleaned up leftover host configuration in client role.'
            $myHost = $false
        } catch {
            Write-NSLog "Watchdog: client cleanup failed: $($_.Exception.Message)" 'WARN'
        }
    }

    # Keep trying to get a lease while in client role without an address.
    if ($state.Role -eq 'client' -and -not $lease) {
        if (($now - $script:LastRenewAt).TotalSeconds -ge 15) {
            $script:LastRenewAt = $now
            Start-NSDhcpRenew -Config $Config
        }
    }

    # Refresh peer status (every 3 seconds).
    if (($now - $script:LastPeerRefresh).TotalSeconds -ge 3) {
        $script:LastPeerRefresh = $now
        try {
            $ps = Invoke-NSPeer -Config $Config -Path '/peer-status' -Method 'GET' -TimeoutMs 800
            if ($ps -and $ps.ok -and $ps.side -ne $Config.Side) {
                $script:PeerStatus = $ps
                $script:PeerStatusAt = $now
            } else {
                $script:PeerStatus = $null
            }
        } catch {
            $script:PeerStatus = $null
        }
    }

    # Automatic role management.
    if ($state.Mode -eq 'auto' -and (($now - $script:LastAutoActionAt).TotalSeconds -ge 6)) {
        $peer = $script:PeerStatus
        $peerOk = [bool]($peer -and $peer.ok -and $peer.side -ne $Config.Side)
        $peerHost = [bool]($peerOk -and $peer.isHost)
        $peerInet = [bool]($peerOk -and $peer.hasInternet)
        $peerManual = [bool]($peerOk -and $peer.mode -eq 'manual')
        $localInet = [bool]$pub
        $myPriority = [int]$Config.HostPriority
        $peerPriority = 999
        if ($peerOk -and ($null -ne $peer.hostPriority)) { $peerPriority = [int]$peer.hostPriority }

        $action = $null
        $reason = $null
        if ($myHost -and $peerHost) {
            if ($peerManual) {
                $action = 'client'; $reason = 'peer was manually set to host; deferring to it'
            } elseif ($peerInet -and -not $localInet) {
                $action = 'client'; $reason = 'both sides are hosting and the peer has internet while this side does not'
            } elseif ($myPriority -gt $peerPriority) {
                $action = 'client'; $reason = "both sides are hosting; deferring to peer (priority $myPriority > $peerPriority)"
            }
        } elseif ($myHost -and -not $peerHost) {
            if ($peerOk -and $peerInet -and -not $peerManual -and ((-not $localInet) -or ($peerPriority -lt $myPriority))) {
                $action = 'client'
                if (-not $localInet) { $reason = 'local internet source lost and peer has internet' }
                else { $reason = "peer has internet and is preferred to host (priority $peerPriority < $myPriority)" }
            }
        } elseif (-not $myHost -and $peerHost) {
            if ($localInet -and -not $peerManual -and ((-not $peerInet) -or ($myPriority -lt $peerPriority))) {
                $action = 'host'
                if (-not $peerInet) { $reason = 'peer is hosting but has no internet while this side does' }
                else { $reason = "this side has internet and is preferred to host (priority $myPriority < $peerPriority)" }
            }
        } elseif (-not $myHost -and -not $peerHost) {
            if ($localInet -and -not ($peerOk -and $peerInet -and -not $peerManual -and ($peerPriority -lt $myPriority))) {
                $action = 'host'; $reason = 'local internet source available and peer is not hosting'
            }
        }

        if ($action) {
            $script:LastAutoActionAt = $now
            if ($action -eq 'client') {
                Write-NSLog "Auto: switching to client - $reason."
                $r = Switch-NSToClient -Config $Config
                if (-not $r.ok) { Write-NSLog "Auto switch to client failed: $($r.error)" 'WARN' }
            } else {
                Write-NSLog "Auto: switching to host - $reason."
                $r = Switch-NSToHost -Config $Config
                if (-not $r.ok) { Write-NSLog "Auto switch to host failed: $($r.error)" 'WARN' }
            }
        }
    }
}

# ---------------- local HTTP API (127.0.0.1 only) ----------------

function Handle-NSHttpRequest {
    param($Context, $Config)
    $remote = $Context.Request.RemoteEndPoint.Address.ToString()
    if ($remote -notin @('127.0.0.1', '::1', '::ffff:127.0.0.1')) {
        Send-NSResponse -Context $Context -StatusCode 403 -Payload @{ ok = $false; error = 'Forbidden' }
        return
    }

    $req = $Context.Request
    $path = $req.Url.AbsolutePath.TrimEnd('/')
    if (-not $path) { $path = '/' }

    if ($req.HttpMethod -eq 'GET' -and ($path -eq '/status' -or $path -eq '/')) {
        $peer = Get-NSFreshPeer -Config $Config
        $status = Get-NSLocalStatus -Config $Config
        $status.peer = Get-NSPeerSummary -Peer $peer
        $status.switching = [bool]$script:SwitchInProgress
        Send-NSResponse -Context $Context -StatusCode 200 -Payload $status
        return
    }
    if ($path -eq '/ping') {
        Send-NSResponse -Context $Context -StatusCode 200 -Payload @{ ok = $true; side = $Config.Side }
        return
    }
    if ($req.HttpMethod -eq 'POST' -and $path -eq '/toggle') {
        $isHost = Test-NSHostActive -Config $Config
        if ($isHost) { $result = Switch-NSToClient -Config $Config -Explicit }
        else { $result = Switch-NSToHost -Config $Config -Explicit }
        Send-NSResponse -Context $Context -StatusCode 200 -Payload $result
        return
    }
    if ($req.HttpMethod -eq 'POST' -and $path -eq '/host') {
        $result = Switch-NSToHost -Config $Config -Explicit
        Send-NSResponse -Context $Context -StatusCode 200 -Payload $result
        return
    }
    if ($req.HttpMethod -eq 'POST' -and $path -eq '/client') {
        $result = Switch-NSToClient -Config $Config -Explicit
        Send-NSResponse -Context $Context -StatusCode 200 -Payload $result
        return
    }
    if ($req.HttpMethod -eq 'POST' -and $path -eq '/auto') {
        $state = Get-NSState
        $state.Mode = 'auto'
        Save-NSState -State $state
        try { $null = Invoke-NSPeer -Config $Config -Path '/do-set-mode?mode=auto' -Method 'POST' -TimeoutMs 2000 } catch { }
        $script:LastAutoActionAt = [datetime]::MinValue
        Write-NSLog 'Mode set to auto.'
        Send-NSResponse -Context $Context -StatusCode 200 -Payload @{ ok = $true; mode = 'auto'; message = 'Automatic mode enabled. Whichever PC has internet will share it.' }
        return
    }
    if ($req.HttpMethod -eq 'POST' -and $path -eq '/mode') {
        $mode = [string]$req.QueryString['mode']
        if ($mode -notin @('auto', 'manual')) {
            Send-NSResponse -Context $Context -StatusCode 200 -Payload @{ ok = $false; error = "Invalid mode '$mode'." }
            return
        }
        $state = Get-NSState
        $state.Mode = $mode
        Save-NSState -State $state
        if ($mode -eq 'auto') { $script:LastAutoActionAt = [datetime]::MinValue }
        Send-NSResponse -Context $Context -StatusCode 200 -Payload @{ ok = $true; mode = $mode }
        return
    }
    Send-NSResponse -Context $Context -StatusCode 404 -Payload @{ ok = $false; error = 'Not found' }
}

# ---------------- startup ----------------
Write-NSLog "NetSync2 agent starting on side='$($config.Side)' pid=$PID"

$state = Get-NSState
$actualHost = Test-NSHostActive -Config $config
if ($state.Role -eq 'host' -and -not $actualHost) {
    if (Get-NSPublicAdapter -Config $config) {
        try { Set-NSHostRole -Config $config | Out-Null; Write-NSLog 'Startup: re-established host role.' }
        catch { Write-NSLog "Startup host re-apply failed: $($_.Exception.Message)" 'WARN'; $state.Role = 'client'; Save-NSState -State $state }
    } else {
        $state.Role = 'client'; Save-NSState -State $state
    }
} elseif ($state.Role -eq 'client' -and $actualHost) {
    try { Set-NSClientRole -Config $config | Out-Null; Write-NSLog 'Startup: cleared leftover host configuration.' }
    catch { Write-NSLog "Startup client cleanup failed: $($_.Exception.Message)" 'WARN' }
}

# Local UI API
$listener = New-Object System.Net.HttpListener
$port = [int]$config.AgentPort
$listener.Prefixes.Add("http://127.0.0.1:$port/")
try {
    $listener.Start()
    Write-NSLog "NetSync2 local API listening on: http://127.0.0.1:$port/"
} catch {
    Write-NSLog "Agent failed to start local API listener: $($_.Exception.Message)" 'ERROR'
    exit 1
}

# UDP multicast peer transport (retried in the background if not ready yet;
# a missing/disconnected cable must never take down the local UI API)
[void](Initialize-NSPeerTransport -Config $config)

$httpTask = $listener.GetContextAsync()
$lastWatchdog = [datetime]::MinValue
while ($listener.IsListening) {
    try {
        if ($httpTask.Wait(50)) {
            if ($httpTask.IsFaulted -or $httpTask.IsCanceled) { break }
            $ctx = $httpTask.Result
            try {
                Handle-NSHttpRequest -Context $ctx -Config $config
            } catch {
                Write-NSLog "Request handling error: $($_.Exception.Message)" 'ERROR'
                try { Send-NSResponse -Context $ctx -StatusCode 500 -Payload @{ ok = $false; error = $_.Exception.Message } } catch { }
            }
            $httpTask = $listener.GetContextAsync()
        }
    } catch {
        Write-NSLog "Listener loop error: $($_.Exception.Message)" 'ERROR'
        Start-Sleep -Milliseconds 400
        try { $httpTask = $listener.GetContextAsync() } catch { break }
        continue
    }

    # Handle peer datagrams (up to a small batch per loop).
    for ($i = 0; $i -lt 8; $i++) {
        $dg = Receive-NSUdpDatagram -WaitMs 0
        if (-not $dg) { break }
        try { Handle-NSUdpDatagram -Config $config -Data $dg.Data -Remote $dg.Remote }
        catch { Write-NSLog "UDP handling error: $($_.Exception.Message)" 'ERROR' }
    }

    $now = Get-Date
    if (($now - $lastWatchdog).TotalMilliseconds -ge 250) {
        $lastWatchdog = $now
        if (-not $script:UdpSocket -and ($now - $script:LastTransportAttempt).TotalSeconds -ge 5) {
            [void](Initialize-NSPeerTransport -Config $config)
        }
        try { Invoke-NSWatchdog -Config $config }
        catch { Write-NSLog "Watchdog error: $($_.Exception.Message)" 'ERROR' }
    }
}
