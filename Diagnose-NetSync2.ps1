# Diagnose-NetSync2.ps1 - prints a NetSync2 health report and copies it to the clipboard.
# Run from PowerShell:  powershell -ExecutionPolicy Bypass -File .\Diagnose-NetSync2.ps1
# Best run elevated (Run as Administrator) so the scheduled-task details are complete.

$ErrorActionPreference = 'Continue'
$baseDir = Join-Path $env:ProgramData 'NetSync2'
$taskName = 'NetSync2Agent'
$lines = New-Object 'System.Collections.Generic.List[string]'

function Add-Text([string]$Text) {
    if ($null -eq $Text) { return }
    foreach ($part in ($Text -split "`r?`n")) { $lines.Add($part) }
}
function Add-Section([string]$Title) {
    $lines.Add('')
    $lines.Add("=== $Title ===")
}

Add-Text ("NetSync2 diagnostic  " + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Add-Text ("User: " + [Security.Principal.WindowsIdentity]::GetCurrent().Name + "   Elevated: $isAdmin")

Add-Section 'Installed files'
if (Test-Path $baseDir) {
    Add-Text (Get-ChildItem $baseDir -Force | Select-Object Name, Length, LastWriteTime | Format-Table -AutoSize | Out-String -Width 200)
} else {
    Add-Text "$baseDir does not exist - the installer never completed."
}

Add-Section 'config.json'
$configPath = Join-Path $baseDir 'config.json'
if (Test-Path $configPath) { Add-Text (Get-Content $configPath -Raw) } else { Add-Text '(missing)' }

Add-Section 'state.json'
$statePath = Join-Path $baseDir 'state.json'
if (Test-Path $statePath) { Add-Text (Get-Content $statePath -Raw) } else { Add-Text '(missing)' }

Add-Section 'Scheduled task'
try {
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction Stop
    Add-Text ("State: " + $task.State)
    Add-Text ("Action: " + (($task.Actions | ForEach-Object { $_.Execute + ' ' + $_.Arguments }) -join ' ; '))
    Add-Text ("Principal: " + $task.Principal.UserId + " / " + $task.Principal.RunLevel)
    $info = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
    if ($info) {
        Add-Text ("LastRunTime: " + $info.LastRunTime + "   LastTaskResult: " + $info.LastTaskResult + "   MissedRuns: " + $info.NumberOfMissedRuns)
    }
} catch {
    if ($isAdmin) { Add-Text ("Task not found or not readable: " + $_.Exception.Message) }
    else { Add-Text '(requires an elevated PowerShell - run this diagnostic as Administrator)' }
}

Add-Section 'Agent processes'
$procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -match 'NetSync2\.(Agent|UI)\.ps1' })
if ($procs.Count -eq 0) {
    Add-Text '(no PowerShell process running NetSync2 scripts)'
} else {
    foreach ($p in $procs) { Add-Text ("PID " + $p.ProcessId + " started " + $p.CreationDate + " :: " + $p.CommandLine) }
}

Add-Section 'Ports 19384 / 19385'
$net = @(netstat -ano 2>$null | Select-String -Pattern ':19384\s|:19385\s' | Where-Object { $_.Line -match 'LISTENING' -or $_.Line -match '^\s*UDP' } | ForEach-Object { $_.Line.Trim() })
if ($net.Count -eq 0) { Add-Text '(nothing listening on 19384 or 19385)' } else { Add-Text ($net -join "`n") }

Add-Section 'Local API test (http://127.0.0.1:19384/ping)'
try {
    $req = [System.Net.HttpWebRequest]::Create('http://127.0.0.1:19384/ping')
    $req.Method = 'GET'
    $req.Timeout = 4000
    $req.Proxy = $null
    $resp = $req.GetResponse()
    try {
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $body = $sr.ReadToEnd()
        Add-Text ("HTTP " + [int]$resp.StatusCode + " " + $body)
    } finally { $resp.Close() }
} catch {
    $msg = $_.Exception.Message
    try {
        $r = $_.Exception.Response
        if ($r) { $msg = "HTTP " + [int]$r.StatusCode + " " + $r.StatusDescription }
    } catch { }
    Add-Text ("FAILED: " + $msg)
}

Add-Section 'URL reservation (19384)'
$acl = @(netsh http show urlacl 2>$null | Select-String -Pattern '19384' -Context 0,3 | ForEach-Object { $_.Line.Trim() })
if ($acl.Count -eq 0) { Add-Text '(no URL reservation for 19384)' } else { Add-Text ($acl -join "`n") }

Add-Section 'Firewall rule'
try {
    $rule = Get-NetFirewallRule -DisplayName 'NetSync2 Peer' -ErrorAction Stop
    Add-Text ("NetSync2 Peer: Enabled=" + $rule.Enabled + " Direction=" + $rule.Direction + " Action=" + $rule.Action)
} catch {
    if ($isAdmin) { Add-Text '(NetSync2 Peer firewall rule not found)' }
    else { Add-Text '(requires an elevated PowerShell - run this diagnostic as Administrator)' }
}

Add-Section 'Network adapters'
Add-Text (Get-NetAdapter -ErrorAction SilentlyContinue |
    Select-Object Name, ifIndex, Status, PhysicalMediaType, Virtual, InterfaceDescription |
    Format-Table -AutoSize | Out-String -Width 220)
Add-Text '--- IPv4 addresses ---'
Add-Text (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.InterfaceAlias -notmatch 'Loopback' } |
    Select-Object InterfaceAlias, IPAddress, PrefixLength, PrefixOrigin, AddressState |
    Format-Table -AutoSize | Out-String -Width 200)
Add-Text '--- IPv6 link-local addresses ---'
Add-Text (Get-NetIPAddress -AddressFamily IPv6 -ErrorAction SilentlyContinue |
    Where-Object { $_.IPAddress -like 'fe80::*' } |
    Select-Object InterfaceAlias, IPAddress, PrefixOrigin, AddressState |
    Format-Table -AutoSize | Out-String -Width 200)
Add-Text '--- Adapter DHCP setting ---'
Add-Text (Get-NetIPInterface -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.InterfaceAlias -notmatch 'Loopback' } |
    Select-Object InterfaceAlias, Dhcp, ConnectionState |
    Format-Table -AutoSize | Out-String -Width 160)
Add-Text '--- Default routes ---'
Add-Text (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Select-Object InterfaceAlias, NextHop, RouteMetric, InterfaceMetric |
    Format-Table -AutoSize | Out-String -Width 160)

Add-Section 'SharedAccess service'
try {
    $svc = Get-Service SharedAccess -ErrorAction Stop
    Add-Text ("Status: " + $svc.Status + "   StartType: " + $svc.StartType)
} catch {
    Add-Text ('Could not read SharedAccess: ' + $_.Exception.Message)
}

Add-Section 'Log (last 30 lines)'
$logPath = Join-Path $baseDir 'netsync2.log'
if (Test-Path $logPath) {
    Add-Text (Get-Content $logPath -Tail 30 -ErrorAction SilentlyContinue)
} else {
    Add-Text '(no log file)'
}

$report = $lines -join "`r`n"
Write-Output $report
try {
    Set-Clipboard -Value $report
    Write-Output ''
    Write-Output '--- The report above was copied to the clipboard. Paste it into the chat. ---'
} catch {
    Write-Output ''
    Write-Output '--- Could not copy to clipboard; select the text above and copy it manually. ---'
}
