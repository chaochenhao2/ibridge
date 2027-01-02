# iBridge 0.21 — iPhone Self-Connection Probe

A native SwiftUI research prototype for testing what an iOS app can do from inside
the same iPhone. It is **not** a Mac/Xcode emulator.

## Included
- Device/OS information using public UIKit APIs
- A local TCP listener + client loopback probe using Network.framework
- App-local self-pairing (token handshake) and self-control command channel
  (`PING`, `STATUS`, `ECHO`, `ACTION loopback|clearlog|device`)
- **On-device Remote Pairing host (iOS 27+)**: advertises
  `_remotepairing-pairable-host._tcp`, lets the iPhone pair with iBridge from
  Settings > Privacy & Security > Developer Mode, and saves the RPPairing plist
- **Computer mode (control this iPhone)**: one-tap LocalDevVPN support
  (`localdevvpn://enable?scheme=ibridge`, auto-connects on return via `ibridge://`),
  plus a built-in WireGuard loopback server (`127.0.0.1:51820`) and `Loopback.conf`
  as fallback. After the loopback VPN connects, iBridge opens an RPPairing →
  TLS-PSK → RSD tunnel and can read device info, list user apps, launch/uninstall
  apps, take screenshots, read syslog, browse/read AFC files, install signed IPAs,
  and restart/shutdown the device
- **Apple ID signing**: logs in with Apple ID + 2FA (isideload, MIT), signs an
  unsigned IPA on-device, then installs it over the same RSD tunnel
- **Touch/input control (HID)**: tap, swipe, type text, rotate, read/write device
  clipboard, list processes and kill by PID; AFC file upload from Files
- **Location simulation**: set/clear GPS coordinates via DVT location simulation
- **Sysdiagnose + backup/restore**: capture sysdiagnose, mobilebackup2 backup to
  Application Support and restore from it
- **Hardware buttons**: Home, power/lock, volume, mute, Siri
- **AFC mutations**: mkdir, delete, rename/move
- **Developer Disk Image**: query Developer Mode, lookup/mount/unmount DDI from
  user-supplied `.dmg` + signature files
- **Diagnostics & icons**: battery/Wi-Fi/NAND/all diagnostics, app icon PNG,
  real-time syslog stream
- **Live screen**: poll screenshots continuously for a live view of the device
- **Debugger / JIT**: connect to the device debug proxy, send GDB-style
  debugserver commands, and attach to a PID for JIT debugging
- **Crash logs**: list, read and delete crash reports via crashreportcopymobile
- **Provisioning profiles**: list/install/remove `.mobileprovision` via misagent
- **App container access**: list/read/write/delete files inside an app's
  container via house_arrest
- **Packet capture**: capture device traffic for 5 seconds into a `.pcap` file
  via pcapd
- **IPA install progress**: installation_proxy progress callbacks shown as a
  progress bar in the UI
- **JIT launch**: launch an app suspended via DVT process control, disable its
  memory limit, attach/detach the debugger to enable JIT
- **Recovery mode**: request the device to reboot into recovery mode via lockdown
- **Network monitor**: capture live network connection events via DVT network monitor
- **Screen mirroring (experimental)**: HEVC RTP display stream over the tunnel
  via CoreDevice display service, decoded with VideoToolbox
- **System & GPU monitoring**: per-process CPU/memory sampling via DVT sysmontap
  and GPU/FPS/memory sampling via DVT graphics monitor
- **Device notifications**: observe lockdown/application notifications for 5
  seconds and post notifications via notification_proxy
- **os_log capture**: stream structured os_log entries (optionally filtered by
  PID) via os_trace_relay
- **Energy monitoring**: per-process energy usage via DVT energy monitor
- **DVT hardware/network info**: hardware and network details via DVT device info
- **Device configuration & appearance**: read/set light/dark appearance, text
  size, Reduce Motion, Increase Contrast, Reduce Transparency, layout borders,
  color filter and liquid-glass opacity via CoreDevice configuration service;
  wallpaper previews and device rename via lockdown
- Capability report with explicit limitations
- In-app event log

## Build
1. Open `iBridge.xcodeproj` in Xcode on a Mac.
2. Select the `iBridge` target.
3. Set a unique Bundle Identifier and select your signing team.
4. Build and run on the iPhone.

Requires iOS 16.0+.

## Important limitations
An ordinary iOS app cannot gain Mac host privileges by imitating Xcode pairing.
This prototype does not implement Apple's private Lockdown/pairing protocol,
Developer Disk Image mounting, Installation Proxy, debugserver, SpringBoard
control, arbitrary system-log access, global touch injection, or silent IPA
installation. Those require host-side support, entitlements, private interfaces,
or platform capabilities unavailable to a normal sandboxed app.

The loopback test only proves that this app can open a local TCP listener and
connect to it from the same device. It does not prove that iOS's developer
services are reachable from an app.

On-device pairing uses the same device-initiated RPPairing flow as SideStore /
SideInstaller: the app acts as the host, the user approves the pairing in
Settings > Developer Mode, and the resulting pairing record is stored in
Application Support (`iBridge/rppairing.plist`). Using that record to control the
device requires a loopback VPN (LocalDevVPN or WireGuard + Loopback.conf); once
connected, iBridge speaks RPPairing → TLS-PSK → RSD directly to the device's
developer services.

## Project structure
- `iBridgeApp.swift` — app entry point
- `ContentView.swift` — UI
- `DeviceInfo.swift` — public device information
- `LoopbackProbe.swift` — local TCP self-connection test
- `SelfControlService.swift` — app-local pairing handshake and command channel
- `OnDevicePairing.swift` — iOS 27+ on-device RPPairing host + Bonjour advertising
- `DeviceControl.swift` — computer mode: loopback VPN + tunnel + device actions
- `ib_rppairing.h` / `iBridge-Bridging-Header.h` — C interface to the Rust helper
- `rppairing/` — Rust static library (idevice crate, MIT) for RPPairing, loopback, RSD control
- `rppairing/src/wireguard.rs` — adapted from SideInstaller by FrizzleM & Cyberfilo (non-commercial license, attribution); WireGuard loopback server
- `Capability.swift` — honest capability inventory
- `LoggerStore.swift` — in-app log store
- `Info.plist` — hand-written app manifest (launch screen, scene manifest, orientations)
- `LaunchScreen.storyboard` — launch screen resource

## Screen compatibility
`Info.plist` uses a traditional `UILaunchStoryboardName` (`LaunchScreen`) with
`LaunchScreen.storyboard` in Resources, plus `UIApplicationSceneManifest`.
If the launch screen is missing or malformed, iOS runs the app in legacy
compatibility mode: enlarged UI and black bars at the top/bottom.
Do not rely on `INFOPLIST_KEY_*_Generation` build settings for these keys.
CI verifies the built `Info.plist` and compiled storyboard.

## Releases
Every successful build on `main` (or manual `workflow_dispatch`) creates a GitHub
Release tagged `v<CFBundleShortVersionString>-<run_number>` and attaches:
- `iBridge-unsigned-device.zip` — unsigned device app, re-sign to install
- `iBridge-simulator-app.zip` — iOS Simulator build
