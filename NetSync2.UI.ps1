# NetSync2.UI.ps1 - small desktop control panel for NetSync2 (no admin needed, offline)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:AgentBase = 'http://127.0.0.1:19384'
$script:Busy = $false
$script:ColorBg = [System.Drawing.Color]::FromArgb(241, 245, 249)
$script:ColorCard = [System.Drawing.Color]::White
$script:ColorText = [System.Drawing.Color]::FromArgb(15, 23, 42)
$script:ColorMuted = [System.Drawing.Color]::FromArgb(100, 116, 139)
$script:ColorGreen = [System.Drawing.Color]::FromArgb(22, 163, 74)
$script:ColorBlue = [System.Drawing.Color]::FromArgb(37, 99, 235)
$script:ColorOrange = [System.Drawing.Color]::FromArgb(217, 119, 6)
$script:ColorGray = [System.Drawing.Color]::FromArgb(100, 116, 139)

function Invoke-UiAgent {
    param([string]$Path, [string]$Method = 'GET', [int]$TimeoutMs = 90000)
    $url = $script:AgentBase + $Path
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = $Method
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    $req.Proxy = $null
    $req.KeepAlive = $false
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

# ---------------- form ----------------
$form = New-Object System.Windows.Forms.Form
$form.Text = 'NetSync'
$form.ClientSize = New-Object System.Drawing.Size(560, 540)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.MinimizeBox = $true
$form.BackColor = $script:ColorBg
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$form.Icon = [System.Drawing.SystemIcons]::Shield

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = 'NetSync'
$lblTitle.Font = New-Object System.Drawing.Font('Segoe UI', 20, [System.Drawing.FontStyle]::Bold)
$lblTitle.ForeColor = $script:ColorText
$lblTitle.AutoSize = $true
$lblTitle.Location = New-Object System.Drawing.Point(24, 16)
$form.Controls.Add($lblTitle)

$lblSub = New-Object System.Windows.Forms.Label
$lblSub.Text = 'Share internet between your two computers over an Ethernet cable'
$lblSub.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$lblSub.ForeColor = $script:ColorMuted
$lblSub.AutoSize = $true
$lblSub.Location = New-Object System.Drawing.Point(27, 56)
$form.Controls.Add($lblSub)

# --- local card ---
$cardLocal = New-Object System.Windows.Forms.Panel
$cardLocal.BackColor = $script:ColorCard
$cardLocal.Location = New-Object System.Drawing.Point(24, 88)
$cardLocal.Size = New-Object System.Drawing.Size(512, 136)
$form.Controls.Add($cardLocal)

$lblLocalHead = New-Object System.Windows.Forms.Label
$lblLocalHead.Text = 'THIS PC'
$lblLocalHead.Font = New-Object System.Drawing.Font('Segoe UI', 8, [System.Drawing.FontStyle]::Bold)
$lblLocalHead.ForeColor = $script:ColorMuted
$lblLocalHead.AutoSize = $true
$lblLocalHead.Location = New-Object System.Drawing.Point(16, 12)
$cardLocal.Controls.Add($lblLocalHead)

$lblLocalRole = New-Object System.Windows.Forms.Label
$lblLocalRole.Text = 'Checking...'
$lblLocalRole.Font = New-Object System.Drawing.Font('Segoe UI', 15, [System.Drawing.FontStyle]::Bold)
$lblLocalRole.ForeColor = $script:ColorGray
$lblLocalRole.AutoSize = $true
$lblLocalRole.Location = New-Object System.Drawing.Point(14, 32)
$cardLocal.Controls.Add($lblLocalRole)

$lblLocalDetail = New-Object System.Windows.Forms.Label
$lblLocalDetail.Text = ''
$lblLocalDetail.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$lblLocalDetail.ForeColor = $script:ColorText
$lblLocalDetail.AutoSize = $false
$lblLocalDetail.Location = New-Object System.Drawing.Point(16, 74)
$lblLocalDetail.Size = New-Object System.Drawing.Size(480, 24)
$cardLocal.Controls.Add($lblLocalDetail)

$lblLocalMode = New-Object System.Windows.Forms.Label
$lblLocalMode.Text = ''
$lblLocalMode.Font = New-Object System.Drawing.Font('Segoe UI', 8.5)
$lblLocalMode.ForeColor = $script:ColorMuted
$lblLocalMode.AutoSize = $true
$lblLocalMode.Location = New-Object System.Drawing.Point(16, 104)
$cardLocal.Controls.Add($lblLocalMode)

# --- peer card ---
$cardPeer = New-Object System.Windows.Forms.Panel
$cardPeer.BackColor = $script:ColorCard
$cardPeer.Location = New-Object System.Drawing.Point(24, 236)
$cardPeer.Size = New-Object System.Drawing.Size(512, 122)
$form.Controls.Add($cardPeer)

$lblPeerHead = New-Object System.Windows.Forms.Label
$lblPeerHead.Text = 'OTHER PC'
$lblPeerHead.Font = New-Object System.Drawing.Font('Segoe UI', 8, [System.Drawing.FontStyle]::Bold)
$lblPeerHead.ForeColor = $script:ColorMuted
$lblPeerHead.AutoSize = $true
$lblPeerHead.Location = New-Object System.Drawing.Point(16, 12)
$cardPeer.Controls.Add($lblPeerHead)

$lblPeerRole = New-Object System.Windows.Forms.Label
$lblPeerRole.Text = 'Checking...'
$lblPeerRole.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
$lblPeerRole.ForeColor = $script:ColorGray
$lblPeerRole.AutoSize = $true
$lblPeerRole.Location = New-Object System.Drawing.Point(14, 32)
$cardPeer.Controls.Add($lblPeerRole)

$lblPeerDetail = New-Object System.Windows.Forms.Label
$lblPeerDetail.Text = ''
$lblPeerDetail.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$lblPeerDetail.ForeColor = $script:ColorText
$lblPeerDetail.AutoSize = $false
$lblPeerDetail.Location = New-Object System.Drawing.Point(16, 70)
$lblPeerDetail.Size = New-Object System.Drawing.Size(480, 40)
$cardPeer.Controls.Add($lblPeerDetail)

# --- buttons ---
$btnHost = New-Object System.Windows.Forms.Button
$btnHost.Text = "Share this PC's internet"
$btnHost.Location = New-Object System.Drawing.Point(24, 374)
$btnHost.Size = New-Object System.Drawing.Size(248, 42)
$btnHost.FlatStyle = 'Flat'
$btnHost.FlatAppearance.BorderSize = 0
$btnHost.BackColor = $script:ColorBlue
$btnHost.ForeColor = [System.Drawing.Color]::White
$btnHost.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
$btnHost.Cursor = [System.Windows.Forms.Cursors]::Hand
$form.Controls.Add($btnHost)

$btnClient = New-Object System.Windows.Forms.Button
$btnClient.Text = 'Receive from other PC'
$btnClient.Location = New-Object System.Drawing.Point(288, 374)
$btnClient.Size = New-Object System.Drawing.Size(248, 42)
$btnClient.FlatStyle = 'Flat'
$btnClient.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(203, 213, 225)
$btnClient.FlatAppearance.BorderSize = 1
$btnClient.BackColor = $script:ColorCard
$btnClient.ForeColor = $script:ColorText
$btnClient.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
$btnClient.Cursor = [System.Windows.Forms.Cursors]::Hand
$form.Controls.Add($btnClient)

$btnAuto = New-Object System.Windows.Forms.Button
$btnAuto.Text = 'Automatic'
$btnAuto.Location = New-Object System.Drawing.Point(24, 428)
$btnAuto.Size = New-Object System.Drawing.Size(120, 32)
$btnAuto.FlatStyle = 'Flat'
$btnAuto.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(203, 213, 225)
$btnAuto.FlatAppearance.BorderSize = 1
$btnAuto.BackColor = $script:ColorCard
$btnAuto.ForeColor = $script:ColorText
$btnAuto.Cursor = [System.Windows.Forms.Cursors]::Hand
$form.Controls.Add($btnAuto)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = 'Refresh'
$btnRefresh.Location = New-Object System.Drawing.Point(416, 428)
$btnRefresh.Size = New-Object System.Drawing.Size(120, 32)
$btnRefresh.FlatStyle = 'Flat'
$btnRefresh.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(203, 213, 225)
$btnRefresh.FlatAppearance.BorderSize = 1
$btnRefresh.BackColor = $script:ColorCard
$btnRefresh.ForeColor = $script:ColorText
$btnRefresh.Cursor = [System.Windows.Forms.Cursors]::Hand
$form.Controls.Add($btnRefresh)

$lblMsg = New-Object System.Windows.Forms.Label
$lblMsg.Text = 'Ready.'
$lblMsg.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$lblMsg.ForeColor = $script:ColorMuted
$lblMsg.AutoSize = $false
$lblMsg.Location = New-Object System.Drawing.Point(24, 472)
$lblMsg.Size = New-Object System.Drawing.Size(512, 50)
$form.Controls.Add($lblMsg)

function Set-UiMessage {
    param([string]$Text, [string]$Kind = 'info')
    $lblMsg.Text = $Text
    switch ($Kind) {
        'ok'   { $lblMsg.ForeColor = $script:ColorGreen }
        'err'  { $lblMsg.ForeColor = [System.Drawing.Color]::FromArgb(220, 38, 38) }
        'warn' { $lblMsg.ForeColor = $script:ColorOrange }
        default { $lblMsg.ForeColor = $script:ColorMuted }
    }
}

function Set-UiButtonsEnabled {
    param([bool]$Enabled)
    $btnHost.Enabled = $Enabled
    $btnClient.Enabled = $Enabled
    $btnAuto.Enabled = $Enabled
    $btnRefresh.Enabled = $Enabled
}

function Update-UiFromStatus {
    $s = $null
    try { $s = Invoke-UiAgent -Path '/status' -Method 'GET' -TimeoutMs 2000 } catch { $s = $null }
    if (-not $s -or -not $s.ok) {
        $lblLocalHead.Text = 'THIS PC'
        $lblLocalRole.Text = 'AGENT NOT RUNNING'
        $lblLocalRole.ForeColor = [System.Drawing.Color]::FromArgb(220, 38, 38)
        $lblLocalDetail.Text = 'The NetSync2 background agent is not responding. Re-run Install-NetSync2.ps1 as administrator.'
        $lblLocalMode.Text = ''
        $lblPeerRole.Text = 'UNKNOWN'
        $lblPeerRole.ForeColor = $script:ColorGray
        $lblPeerDetail.Text = ''
        return
    }

    $localEth = if ($s.ethIp) { $s.ethIp } else { 'no address yet' }
    $lblLocalHead.Text = 'THIS PC (' + ([string]$s.side).ToUpper() + ')'
    if ($s.isHost) {
        $lblLocalRole.Text = 'SHARING INTERNET'
        $lblLocalRole.ForeColor = $script:ColorGreen
        $src = if ($s.publicAdapter) { $s.publicAdapter } else { 'none' }
        $lblLocalDetail.Text = "Ethernet: $localEth  ->  other PC gets internet from '$src'"
    } elseif ($s.leaseIp) {
        $lblLocalRole.Text = 'RECEIVING INTERNET'
        $lblLocalRole.ForeColor = $script:ColorBlue
        $extra = ''
        if ($s.hasInternet) { $extra = "   |   local source: $($s.publicAdapter)" }
        $lblLocalDetail.Text = "Ethernet: $($s.leaseIp) (DHCP lease from other PC)$extra"
    } else {
        $lblLocalRole.Text = 'WAITING FOR INTERNET'
        $lblLocalRole.ForeColor = $script:ColorOrange
        if ($s.hasInternet) {
            $lblLocalDetail.Text = "Ethernet: $localEth (no DHCP lease)   |   local source: $($s.publicAdapter) can be shared"
        } else {
            $lblLocalDetail.Text = "Ethernet: $localEth (no DHCP lease)   |   no local internet source"
        }
    }
    $modeText = if ($s.mode -eq 'auto') { 'Automatic' } else { 'Manual' }
    $lblLocalMode.Text = "Mode: $modeText   |   Other PC: $($s.peerSide)   |   Link: $($s.privateAdapter) (Ethernet cable)"

    $p = $s.peer
    $peerSide = ([string]$s.peerSide).ToUpper()
    $lblPeerHead.Text = "OTHER PC ($peerSide)"
    if ($p -and $p.reachable) {
        $peerEth = if ($p.ethIp) { $p.ethIp } else { 'no address yet' }
        if ($p.isHost) {
            $lblPeerRole.Text = "${peerSide}: SHARING INTERNET"
            $lblPeerRole.ForeColor = $script:ColorGreen
            $src = if ($p.publicAdapter) { $p.publicAdapter } else { 'none' }
            $lblPeerDetail.Text = "Ethernet: $peerEth   |   source: $src"
        } elseif ($p.leaseIp) {
            $lblPeerRole.Text = "${peerSide}: RECEIVING INTERNET"
            $lblPeerRole.ForeColor = $script:ColorBlue
            $lblPeerDetail.Text = "Ethernet: $peerEth"
        } else {
            $lblPeerRole.Text = "${peerSide}: WAITING FOR INTERNET"
            $lblPeerRole.ForeColor = $script:ColorOrange
            $lblPeerDetail.Text = "Ethernet: $peerEth   |   source: none"
        }
    } else {
        $lblPeerRole.Text = "${peerSide}: NOT REACHABLE"
        $lblPeerRole.ForeColor = $script:ColorGray
        $lblPeerDetail.Text = "No response from the $($s.peerSide) over Ethernet. Check the cable, that it is powered on, and that NetSync2 is installed there."
    }
}

function Invoke-UiAction {
    param([string]$Path, [string]$BusyText)
    if ($script:Busy) { return }
    $script:Busy = $true
    Set-UiButtonsEnabled -Enabled $false
    Set-UiMessage -Text $BusyText -Kind 'info'
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    $form.Refresh()
    [System.Windows.Forms.Application]::DoEvents()
    $result = $null
    try {
        $result = Invoke-UiAgent -Path $Path -Method 'POST' -TimeoutMs 90000
    } catch {
        Set-UiMessage -Text ("Could not contact the NetSync2 agent: " + $_.Exception.Message) -Kind 'err'
        $result = $null
    }
    $form.Cursor = [System.Windows.Forms.Cursors]::Default
    if ($result) {
        if ($result.ok) {
            if ($result.message) { Set-UiMessage -Text ([string]$result.message) -Kind 'ok' }
            else { Set-UiMessage -Text 'Done.' -Kind 'ok' }
        } else {
            Set-UiMessage -Text ([string]$result.error) -Kind 'err'
        }
    }
    $script:Busy = $false
    Set-UiButtonsEnabled -Enabled $true
    try { Update-UiFromStatus } catch { }
}

$btnHost.Add_Click({ Invoke-UiAction -Path '/host' -BusyText 'Switching to share this PC''s internet... please wait.' })
$btnClient.Add_Click({ Invoke-UiAction -Path '/client' -BusyText 'Switching to receive internet from the other PC... please wait.' })
$btnAuto.Add_Click({ Invoke-UiAction -Path '/auto' -BusyText 'Enabling automatic mode...' })
$btnRefresh.Add_Click({
    if (-not $script:Busy) {
        try { Update-UiFromStatus } catch { }
        Set-UiMessage -Text 'Refreshed.' -Kind 'info'
    }
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 3000
$timer.Add_Tick({
    if (-not $script:Busy) {
        try { Update-UiFromStatus } catch { }
    }
})
$form.Add_Shown({
    $timer.Start()
    try { Update-UiFromStatus } catch { }
})
$form.Add_FormClosed({
    $timer.Stop()
    $timer.Dispose()
})

[void]$form.ShowDialog()
