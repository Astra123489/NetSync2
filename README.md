# NetSync2

Share internet between two Windows computers over a direct Ethernet cable - cleanly, reliably, and with no internet connection required for the tool itself.

```
        PC (side: pc)                              Laptop (side: laptop)
  +-----------------------+                  +-----------------------+
  |  Tablet / USB tether  |                  |  Wi-Fi / hotspot      |
  |         or            |                  |         or            |
  |  whatever has internet|                  |  whatever has internet|
  +----------+------------+                  +------------+----------+
             |                                            |
      [ Ethernet port ] ======== cable ======== [ Ethernet port ]
             |                                            |
   Local UI/API: 127.0.0.1:19384            Local UI/API: 127.0.0.1:19384
   Peer link: IPv6 link-local multicast [ff02::137:1938]:19385 (both ends)
```

Whichever computer has internet shares it to the other one over the Ethernet cable using Windows Internet Connection Sharing (ICS). The other computer receives a normal DHCP address (`192.168.137.x`).

## Why this is cleaner and more reliable than the old scripts

| Old setup (`C:\NetSync`) | NetSync2 |
|---|---|
| Two script folders that drifted apart (`C:\NetSync`, `C:\NetSyncToggle`), with an HTTP agent whose config had lost its `Port`/`Token` fields | One small folder (`C:\ProgramData\NetSync2`) with 3 scripts + 1 installer |
| Manual toggles on both PCs; easy to leave both sides in "receive" mode, which deadlocks (both get `169.254.x.x` and "Unidentified network") | Coordinated switching: one click tells the other PC to change role, waits, then completes the switch, with a 25-second lease check and automatic rollback |
| Repeated UAC prompts because every switch ran as administrator | Install once as administrator. After that, the background agent (SYSTEM scheduled task) does the work; the UI needs no admin rights |
| Peer discovery by HTTP sweep of 253 addresses, only works when the peer already has a `192.168.137.x` address | Peer control uses IPv6 link-local multicast on the Ethernet adapter. Both agents can talk even when both IPv4 sides are APIPA (`169.254.x.x`), and the IPv4 state can change freely during a switch |
| No automatic recovery; an adapter could not keep DHCP and a static helper IP at the same time | No static or helper IP is added to Ethernet at all; client mode is pure DHCP and host mode is pure ICS |
| No automatic recovery; if the host side changed or failed, Ethernet stayed dead until someone ran a script | Watchdog renews DHCP, re-establishes host sharing if ICS stops, and in **Automatic** mode fixes deadlocks and split-brain by itself |
| One "SHARE/RECEIVE" toggle that errors if you were already in that mode | Clear buttons: Share this PC's internet / Receive from other PC / Automatic, plus live status of both PCs |
| Hard-coded adapter assumptions and no status | Auto-detects the public internet adapter (prefers the configured one), shows both sides' state, role, IP and error messages |

## How it works

### Files
Installed to `C:\ProgramData\NetSync2`:

- `NetSync2.Core.ps1` - shared functions (config, state, adapter detection, ICS host/client, HTTP helper)
- `NetSync2.Agent.ps1` - background agent (local API on `127.0.0.1:19384`, peer RPC over IPv6 link-local multicast UDP 19385)
- `NetSync2.UI.ps1` - small desktop control panel
- `config.json` - machine settings (side, adapters, ports, pair key, priority)
- `state.json` - current role and mode (host/client, auto/manual)
- `netsync2.log` - log (rotated at 1 MB)

Installer files (this folder) are only needed to install or uninstall.

### Offline by design
- Uses only built-in Windows PowerShell, .NET and Windows ICS. Nothing is downloaded.
- Peer-to-peer over the Ethernet cable using IPv6 link-local multicast; no router, no DNS, no internet, no cloud service.
- Automatic decisions are based on whether the PC has a default-route internet adapter, not on external probes.
- Even with no internet on either machine, the status UI, peer link, and switching commands still work.
- No static IP or route is added to Ethernet, so DHCP leases and ICS addresses are never disturbed.

### Peer link (no static IP)
Each agent joins the link-local multicast group `ff02::137:1938` on UDP port `19385`, scoped to the Ethernet adapter. Both PCs use the same group/port; the side (`pc`/`laptop`) and pair key in each message identify it.

- This works with APIPA, a DHCP lease, or the ICS host address, because it does not depend on any IPv4 address.
- The Windows firewall allows inbound UDP `19385` only from IPv6 link-local addresses (`fe80::/10`).
- Every peer message must carry the shared pair key. The agent also only answers the configured peer side.
- The local UI/API listener is bound to `127.0.0.1:19384` only, so nothing is exposed on the network over HTTP.
- Set the same `-PairKey` on both installs (the default is `netsync-pair`; change it if you want your own shared key).

### Roles
- **Host**: shares the local internet adapter to the Ethernet adapter with ICS. Ethernet gets `192.168.137.1`; the other PC gets a DHCP lease (`192.168.137.x`).
- **Client**: Ethernet uses DHCP; it receives the lease from the peer host.
- **Mode Automatic**: each agent looks at local internet availability and peer status every few seconds. Pressing **Automatic** on either PC enables it on both.
  - Neither side hosts: a side with internet becomes host; if both have internet, the laptop (lower `HostPriority` = 10) hosts and the PC (20) waits as client.
  - Both sides host: the side with no internet steps down; otherwise the side with the higher `HostPriority` steps down. A side manually pinned to host is respected.
  - Host lost its internet source while the peer has internet and is in Automatic -> it switches to client and the peer becomes host.
  - A preferred side with internet takes over hosting from the other side in Automatic mode (so when both have internet, the laptop ends up hosting and the PC receives).
  - If a side is client without a lease -> the watchdog keeps renewing DHCP.
  - If no side has internet, nothing can be shared; both stay client and keep retrying.
- **Mode Manual**: set when you click one of the two big buttons. The agent keeps the chosen role healthy (re-applies ICS if it stops, renews DHCP, cleans leftovers) but does not switch roles on its own. Press **Automatic** to return to automatic role selection.
- **Fresh installs start in Manual + Client (Receive)**, so installing does not change any network settings until you click a button. To make this PC receive from the laptop: have the laptop online and NetSync2 installed there, then click **Receive from other PC** on this PC (or **Share this PC's internet** on the laptop).

### Switching sequence
- **Become host** (this PC was client):
  1. Checks that this PC has an internet source.
  2. If the peer is currently hosting, asks it to release ICS and switch to DHCP.
  3. Enables ICS on this PC and waits for `192.168.137.1` to become active (detects IP conflicts).
  4. Notifies the peer to renew DHCP.
- **Become client** (this PC was host):
  1. Checks that the peer is reachable over the Ethernet peer link.
  2. Checks that the peer has an internet source and asks it to prepare.
  3. Releases ICS locally and enables DHCP on Ethernet.
  4. Asks the peer to activate hosting.
  5. Waits up to 25 s for a DHCP lease from the peer; on failure, rolls the peer back and restores local hosting if possible.

### Windows "Unidentified network" note
In host mode, Windows always labels the ICS-shared adapter "Unidentified network" because that adapter has no default gateway of its own. That is normal. In client mode with a real lease (e.g. `192.168.137.5` from the laptop) the Ethernet network is identified normally.

## Get the code on the laptop

Either clone it:
```powershell
git clone https://github.com/Astra123489/NetSync2.git
cd NetSync2
```
or open `https://github.com/Astra123489/NetSync2` on the laptop, click **Code -> Download ZIP**, and extract it.

## Install

Run on each computer from an elevated PowerShell in this folder.

On the PC (the one that uses the `Tablet` USB tether as its internet source):
```powershell
powershell -ExecutionPolicy Bypass -File .\Install-NetSync2.ps1 -Side pc
```

On the laptop (the one that uses `Wi-Fi` as its internet source):
```powershell
powershell -ExecutionPolicy Bypass -File .\Install-NetSync2.ps1 -Side laptop -PairKey "netsync-pair"
```

Both sides must use the same `-PairKey` (default `netsync-pair`). Options:
- `-PrivateAdapter "Ethernet"` - adapter name of the cable link (by default the installer auto-detects the physical wired Ethernet adapter, whatever its name is, and ignores Wi-Fi and USB tethering adapters)
- `-PreferredPublicAdapter "Wi-Fi"` - internet adapter to prefer (defaults: PC `Tablet`, laptop `Wi-Fi`; any adapter with a default route is used as fallback)
- `-NoStart` - install without starting the agent

(PowerShell API callers can also use `POST http://127.0.0.1:19384/mode?mode=auto|manual`.)

What the installer does:
1. Copies the three scripts to `C:\ProgramData\NetSync2` and writes `config.json` (and `state.json` = client + manual on first install).
2. Reserves `http://127.0.0.1:19384/` for the local-only agent listener (URL ACL).
3. Adds firewall rule `NetSync2 Peer` (UDP 19385, only from IPv6 link-local `fe80::/10`).
4. Registers scheduled task `NetSync2Agent` (runs as SYSTEM at startup, restarts on failure, no time limit).
5. Creates the desktop shortcut `NetSync`.
6. Starts the agent and verifies it with `/ping`.

No extra IP address is added to the Ethernet adapter, so DHCP is never disabled.

The old `C:\NetSync` folder is not modified. Stop using its `Toggle Internet Sharing` shortcut once NetSync2 is installed.

## Use

Double-click the **NetSync** desktop shortcut. The window shows:
- **THIS PC** card: SHARING INTERNET / RECEIVING INTERNET / WAITING FOR INTERNET, the Ethernet address, the internet source adapter, and the mode.
- **OTHER PC** card: the peer's state (or NOT REACHABLE with a hint).
- **Share this PC's internet** - make this PC the host.
- **Receive from other PC** - make this PC the client (peer must be reachable and have internet).
- **Automatic** - let the agents choose and heal roles automatically.
- **Refresh** - refresh immediately (the window also refreshes every 3 seconds).

Typical use:
- Want the PC to receive from the laptop -> the laptop must be powered on and have internet (Wi-Fi connected). Click **Receive from other PC** on the PC (or **Share this PC's internet** on the laptop). This works from a fresh install.
- Want the PC to share its Tablet internet with the laptop -> click **Share this PC's internet** on the PC.
- Press **Automatic** on either PC -> whichever side has internet shares it. If both have internet, the laptop hosts and the PC receives. If later one side loses internet, the other side takes over (unless it was manually set).

The old desktop `Toggle Internet Sharing` shortcut belongs to the old tool; remove it or ignore it.

## API (for scripting)
Local (only from this PC, no key needed):
- `GET  http://127.0.0.1:19384/status`
- `POST http://127.0.0.1:19384/toggle`
- `POST http://127.0.0.1:19384/host`
- `POST http://127.0.0.1:19384/client`
- `POST http://127.0.0.1:19384/auto`
- `POST http://127.0.0.1:19384/mode?mode=auto|manual`

Peer RPC is internal to the agents over IPv6 link-local multicast UDP `19385` (JSON messages carrying the pair key):
- `GET /peer-status`
- `POST /do-become-client`, `POST /do-prepare-host`, `POST /do-activate-host`, `POST /do-notify`, `POST /do-set-mode?mode=auto|manual`

## Troubleshooting
- **Log**: `C:\ProgramData\NetSync2\netsync2.log`
- **"THIS PC: AGENT NOT RUNNING"**: the background agent is not answering on `127.0.0.1:19384`. Make sure you ran the installer from an **elevated** PowerShell, then run the diagnostic below. The agent log (`C:\ProgramData\NetSync2\netsync2.log`) records the exact startup error.
- **Diagnostic report**: from an elevated PowerShell in this folder:
  ```powershell
  powershell -ExecutionPolicy Bypass -File .\Diagnose-NetSync2.ps1
  ```
  It prints installed files, config/state, task state, agent processes, ports, local API test, firewall rule, adapters and the last log lines, and copies the whole report to the clipboard.
- **Agent health**: `Invoke-RestMethod http://127.0.0.1:19384/ping`
- **Peer reachable?** Check the **OTHER PC** card in the NetSync window. If it says NOT REACHABLE, check the cable, that the other PC is powered on, and on that PC: `Get-ScheduledTask NetSync2Agent` (State should be Running) and the log for `peer transport listening`.
- **"OTHER PC: NOT REACHABLE"**: the peer agent is not replying on the Ethernet link. Make sure both PCs use the same `-PairKey`, the Ethernet cable is connected on both, and the firewall rule `NetSync2 Peer` exists on both. If you run a third-party firewall, allow UDP 19385 from link-local.
- **"The other PC has no internet source to share"**: connect the other PC's Wi-Fi / internet first. The PC cannot receive internet from a laptop that has none.
- **Restart the agent**: `Stop-ScheduledTask NetSync2Agent; Start-ScheduledTask NetSync2Agent`
- **Firewall/host checks**: `Get-NetFirewallRule -DisplayName 'NetSync2 Peer'`, `Get-Service SharedAccess`

## Uninstall
Elevated PowerShell:
```powershell
powershell -ExecutionPolicy Bypass -File .\Uninstall-NetSync2.ps1
```
Removes the task, process, firewall rule, URL ACL, desktop shortcut and `C:\ProgramData\NetSync2`, and returns Ethernet to DHCP. Use `-KeepConfig` to keep `config.json`/`state.json`.

## Files
```
NetSync2\
  NetSync2.Core.ps1
  NetSync2.Agent.ps1
  NetSync2.UI.ps1
  Install-NetSync2.ps1
  Uninstall-NetSync2.ps1
  Diagnose-NetSync2.ps1
  README.md
```
