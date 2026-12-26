# Install-NetSync2.ps1 - one-time setup for one computer (run as Administrator)
# Usage:
#   PC:     powershell -ExecutionPolicy Bypass -File .\Install-NetSync2.ps1 -Side pc
#   Laptop: powershell -ExecutionPolicy Bypass -File .\Install-NetSync2.ps1 -Side laptop -PairKey "<same key>"

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('pc', 'laptop')]
    [string]$Side,
    [string]$PrivateAdapter = '',
    [string]$PreferredPublicAdapter = '',
    [string]$PairKey = 'netsync-pair',
    [switch]$NoStart
)

$ErrorActionPreference = 'Stop'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Please run this installer from an elevated PowerShell (Run as Administrator).' }

$baseDir = Join-Path $env:ProgramData 'NetSync2'
$taskName = 'NetSync2Agent'
$script:NSBaseDir = $baseDir
. (Join-Path $PSScriptRoot 'NetSync2.Core.ps1')

# Pick the real wired Ethernet adapter (name may be "Ethernet", "Ethernet 2", etc.)
if (-not $PrivateAdapter) {
    $detected = @(Get-NSWiredAdapterCandidates | Select-Object -First 1)
    if ($detected.Count -gt 0) { $PrivateAdapter = [string]$detected[0].Name } else { $PrivateAdapter = 'Ethernet' }
}

if ($Side -eq 'pc') {
    $peerSide = 'laptop'
    $defaultPublic = 'Tablet'
    # The laptop has the lower (stronger) priority, so when both PCs have
    # internet in Automatic mode the laptop shares and the PC receives.
    $priority = 20
} else {
    $peerSide = 'pc'
    $defaultPublic = 'Wi-Fi'
    $priority = 10
}
if (-not $PreferredPublicAdapter) { $PreferredPublicAdapter = $defaultPublic }

# Remember existing settings on reinstall
$oldConfig = $null
$configPath = Join-Path $baseDir 'config.json'
if (Test-Path $configPath) {
    try { $oldConfig = Get-Content -Path $configPath -Raw | ConvertFrom-Json } catch { $oldConfig = $null }
}
if ($oldConfig -and $oldConfig.PairKey -and (-not $PSBoundParameters.ContainsKey('PairKey'))) { $PairKey = [string]$oldConfig.PairKey }
$sameSide = [bool]($oldConfig -and $oldConfig.Side -eq $Side)

# Stop any previous agent
try { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue } catch { }
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -match 'NetSync2\.Agent\.ps1' } |
    ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }

New-Item -ItemType Directory -Path $baseDir -Force | Out-Null
foreach ($file in @('NetSync2.Core.ps1', 'NetSync2.Agent.ps1', 'NetSync2.UI.ps1')) {
    $src = Join-Path $PSScriptRoot $file
    if (-not (Test-Path -Path $src)) { throw "Missing file next to installer: $src" }
    Copy-Item -Path $src -Destination (Join-Path $baseDir $file) -Force
}

$cfg = [ordered]@{
    Side                   = $Side
    PeerSide               = $peerSide
    PrivateAdapter         = $PrivateAdapter
    PreferredPublicAdapter = $PreferredPublicAdapter
    AgentPort              = 19384
    UdpPort                = 19385
    PairKey                = $PairKey
    HostPriority           = $priority
}
($cfg | ConvertTo-Json) | Set-Content -Path $configPath -Encoding UTF8

# State file: keep it on reinstall of the same side, reset otherwise.
# Fresh installs start as client + manual, so nothing on the network changes
# until someone clicks a button (or Automatic) in the NetSync window.
$statePath = Join-Path $baseDir 'state.json'
if (-not (Test-Path -Path $statePath) -or -not $sameSide) {
    ([ordered]@{ Role = 'client'; Mode = 'manual'; Updated = (Get-Date).ToString('o') } | ConvertTo-Json) | Set-Content -Path $statePath -Encoding UTF8
}

# URL reservation for the local-only listener (must match the exact prefix).
# Also remove the wildcard reservation used by experimental builds.
$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$aclCode = 0
$aclOut = ''
try {
    $null = & netsh http delete urlacl url=http://+:19384/ 2>&1
    $null = & netsh http delete urlacl url=http://127.0.0.1:19384/ 2>&1
    $aclOut = & netsh http add urlacl url=http://127.0.0.1:19384/ user=Everyone 2>&1
    $aclCode = $LASTEXITCODE
} finally { $ErrorActionPreference = $prev }
if ($aclCode -ne 0) { Write-Host ("Warning: could not reserve local API URL: " + (($aclOut | Out-String).Trim())) -ForegroundColor Yellow }

# Firewall: allow peer control datagrams only from IPv6 link-local addresses.
# (The local UI/API listener is bound to 127.0.0.1 and needs no inbound rule.)
Get-NetFirewallRule -DisplayName 'NetSync2 Agent' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
Get-NetFirewallRule -DisplayName 'NetSync2 Peer' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
New-NetFirewallRule -DisplayName 'NetSync2 Peer' -Direction Inbound -Action Allow -Protocol UDP -LocalPort 19385 -RemoteAddress 'fe80::/10' -Profile Any | Out-Null

# Scheduled task: agent runs as SYSTEM at startup, restarts on failure
Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$baseDir\NetSync2.Agent.ps1`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

# Desktop shortcut for the control panel
$desktop = [Environment]::GetFolderPath('Desktop')
$shortcutPath = Join-Path $desktop 'NetSync.lnk'
$wsh = New-Object -ComObject WScript.Shell
$sc = $wsh.CreateShortcut($shortcutPath)
$sc.TargetPath = 'powershell.exe'
$sc.Arguments = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$baseDir\NetSync2.UI.ps1`""
$sc.WorkingDirectory = $baseDir
$sc.IconLocation = "$env:SystemRoot\System32\netshell.dll,0"
$sc.Description = 'NetSync - share internet between two computers over Ethernet'
$sc.Save()

$agentState = 'not started (-NoStart)'
if (-not $NoStart) {
    Start-ScheduledTask -TaskName $taskName
    $agentState = 'not responding'
    $deadline = (Get-Date).AddSeconds(25)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 700
        try {
            $ping = Invoke-NSHttp -Url 'http://127.0.0.1:19384/ping' -Method 'GET' -TimeoutMs 2000
            if ($ping.ok) { $agentState = 'running'; break }
        } catch { }
    }
}

Write-Host ''
Write-Host 'NetSync2 installed.' -ForegroundColor Green
Write-Host ("  Side:                 {0}" -f $Side)
Write-Host ("  Ethernet adapter:     {0}   (public source: {1})" -f $PrivateAdapter, $PreferredPublicAdapter)
Write-Host ("  Peer link:            IPv6 link-local multicast UDP 19385 (offline, no static IP on Ethernet)")
Write-Host ("  Pair key:             {0}" -f $PairKey)
Write-Host ("  Starting mode:        Receive (client), manual - nothing changes until you use the NetSync window")
Write-Host ("  Agent:                {0}" -f $agentState)
Write-Host ("  Desktop shortcut:     {0}" -f $shortcutPath)
Write-Host ("  Log file:             {0}" -f (Join-Path $baseDir 'netsync2.log'))
Write-Host ''
if ($Side -eq 'pc') {
    Write-Host 'Next: on the laptop, run the same installer with:  -Side laptop -PairKey "<the pair key above>"' -ForegroundColor Cyan
} else {
    Write-Host 'Next: on the PC, run the same installer with:  -Side pc -PairKey "<the pair key above>"' -ForegroundColor Cyan
}
if (Test-Path -Path 'C:\NetSync') {
    Write-Host 'Note: the old C:\NetSync scripts are still present. Do not run its LocalToggle/Toggle shortcuts anymore; NetSync2 replaces them.' -ForegroundColor Yellow
}
