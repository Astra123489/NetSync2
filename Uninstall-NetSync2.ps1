# Uninstall-NetSync2.ps1 - remove NetSync2 from this computer (run as Administrator)

param([switch]$KeepConfig)

$ErrorActionPreference = 'Stop'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Please run this uninstaller from an elevated PowerShell (Run as Administrator).' }

$baseDir = Join-Path $env:ProgramData 'NetSync2'
$taskName = 'NetSync2Agent'

try { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue } catch { }
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -match 'NetSync2\.Agent\.ps1' } |
    ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }
Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
Get-NetFirewallRule -DisplayName 'NetSync2 Agent' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
Get-NetFirewallRule -DisplayName 'NetSync2 Peer' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue

$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    $null = & netsh http delete urlacl url=http://127.0.0.1:19384/ 2>&1
    $null = & netsh http delete urlacl url=http://+:19384/ 2>&1
} finally { $ErrorActionPreference = $prev }

$configPath = Join-Path $baseDir 'config.json'
if (Test-Path -Path $configPath) {
    $script:NSBaseDir = $baseDir
    . (Join-Path $baseDir 'NetSync2.Core.ps1')
    try {
        $cfg = Get-NSConfig
        Disable-NSAllSharing
        try { Set-NSClientRole -Config $cfg | Out-Null } catch { }
        # Remove the control IP left by experimental builds, if any.
        $adapter = Get-NSPrivateAdapter -Config $cfg
        if ($adapter) {
            foreach ($legacyIp in @('172.30.137.1', '172.30.137.2')) {
                Get-NetIPAddress -InterfaceAlias $adapter.Name -AddressFamily IPv4 -IPAddress $legacyIp -ErrorAction SilentlyContinue |
                    ForEach-Object {
                        Remove-NetIPAddress -InterfaceAlias $adapter.Name -IPAddress $legacyIp -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue
                        try { Set-NetIPInterface -InterfaceAlias $adapter.Name -AddressFamily IPv4 -Dhcp Enabled -ErrorAction SilentlyContinue } catch { }
                    }
            }
        }
    } catch { }
    try { Stop-Service SharedAccess -Force -ErrorAction SilentlyContinue } catch { }
    try { Set-Service SharedAccess -StartupType Manual -ErrorAction SilentlyContinue } catch { }
}

$desktop = [Environment]::GetFolderPath('Desktop')
Remove-Item -Path (Join-Path $desktop 'NetSync.lnk') -Force -ErrorAction SilentlyContinue

if (-not $KeepConfig) {
    Remove-Item -Path $baseDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'NetSync2 removed.' -ForegroundColor Green
} else {
    Write-Host 'NetSync2 agent removed; configuration kept in ProgramData\NetSync2.' -ForegroundColor Yellow
}
