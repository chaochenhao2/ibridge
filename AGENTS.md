# iBridge Agent Notes

## Overview
Native SwiftUI iOS research prototype (iOS 16+). No third-party dependencies.
See `README.md` for scope and limitations.

## Layout
- `iBridge/iBridgeApp.swift` — `@main` SwiftUI App
- `iBridge/ContentView.swift` — single screen UI (device info, loopback test, self-pairing/control, capability audit, event log)
- `iBridge/DeviceInfo.swift` — public device info via UIKit
- `iBridge/LoopbackProbe.swift` — Network.framework loopback TCP test
- `iBridge/SelfControlService.swift` — app-local pairing token handshake + command channel (`PING`/`STATUS`/`ECHO`/`ACTION`)
- `iBridge/OnDevicePairing.swift` — iOS 27+ RPPairing host, Bonjour `_remotepairing-pairable-host._tcp`, BGContinuedProcessingTask, saves `Application Support/iBridge/rppairing.plist`
- `iBridge/DeviceControl.swift` — computer mode: WireGuard loopback + RPPairing tunnel + RSD actions (info/apps/screenshot/restart/shutdown)
- `iBridge/ib_rppairing.h`, `iBridge/iBridge-Bridging-Header.h` — C FFI header
- `rppairing/` — Rust staticlib wrapping idevice 0.1.68 (RPPairing host, loopback WireGuard, RSD tunnel), built by CI for iOS device/simulator
- `rppairing/src/wireguard.rs` — adapted from SideInstaller by FrizzleM & Cyberfilo (attribution required); do not remove the attribution header
- `iBridge/Capability.swift` — capability inventory model
- `iBridge/LoggerStore.swift` — in-app log store
- `iBridge/Info.plist` — explicit app manifest; registered in `project.pbxproj` but NOT in Resources build phase
- `iBridge/LaunchScreen.storyboard` — launch screen resource (in Resources build phase), referenced by `UILaunchStoryboardName`
- `iBridge.xcodeproj/project.pbxproj` — manual pbxproj (objectVersion 56)
- `.github/workflows/ios-build.yml` — simulator + unsigned device builds, Info.plist validation

## Key rules / lessons
- Keep `Info.plist` hand-written. Xcode's `INFOPLIST_KEY_UILaunchScreen_Generation`
  produced a malformed nested `UILaunchScreen` in this project, causing legacy
  compatibility mode (large font, black bars top/bottom). `GENERATE_INFOPLIST_FILE = NO`,
  `INFOPLIST_FILE = iBridge/Info.plist`.
- Launch screen uses `UILaunchStoryboardName = LaunchScreen` + `LaunchScreen.storyboard`
  in Resources (more reliable than empty `UILaunchScreen` dict across iOS versions).
  `UIApplicationSceneManifest` must exist.
- ContentView shows Screen/Native resolution rows and version `0.21` to verify the installed build.
- Live screen polls `ib_device_screenshot` every 1s in Swift (`toggleLiveScreen`). Debugger/JIT: `ib_device_debug_connect`/`ib_device_debug_send`/`ib_device_debug_disconnect` wrap `DebugProxyClient` with a global `DEBUG_SESSION`; `ib_device_jit_attach` sends `vAttach;<hex pid>` then detaches.
- Crash logs via `CrashReportCopyMobileClient` (`ib_device_crash_list/read/delete`); provisioning profiles via `MisagentClient` (`ib_device_profiles_list/profile_install/profile_remove`, UUID/Name extracted from embedded plist XML); app container via `HouseArrestClient::vend_container` (`ib_device_container_list/read/write/delete`); packet capture via `PcapdClient` (`ib_device_pcap_capture`, writes big-endian pcap with fake Ethernet header from `DevicePacket::normalize_data`).
- Install progress: `ib_device_install_ipa_progress` passes an `IbProgressCallback(context, percent)` into `InstallationProxyClient::install_with_callback`; Swift shows `installProgress` bar. JIT launch: `ib_device_jit_launch` uses DVT `ProcessControlClient::launch_app(..., start_suspended: true, kill_existing: true)` + `disable_memory_limit(pid)`, then debugproxy `vAttach;<hex pid>` + `D`.
- Recovery mode: `ib_device_enter_recovery` uses `LockdownClient::enter_recovery` (requires confirmation in UI; disconnects session). Network monitor: `ib_device_network_monitor` uses DVT `NetworkMonitorClient` (`network_monitor` feature) for 5s and returns event JSON.
- Screen mirroring: `ib_device_display_start(callback, context, display_id, ...)` takes the device session out of `SESSION`, binds a tunnel UDP port (`adapter.bind_udp(0)`), starts audio+video streams via `DisplayServiceClient::start_media_stream` (display_stream feature), depacketizes HEVC RTP (PT 100) with `HevcDepacketizer`, and calls `IbFrameCallback` with Annex-B bytes; `ib_device_display_stop` ends the loop and the session is restored unless `ib_device_disconnect` set `DISPLAY_DISCARD`. Swift `HevcFrameDecoder` builds a VideoToolbox session from VPS/SPS/PPS and renders frames into `screenshot`.
- iOS 16 deployment target: `kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder` needs iOS 17+ and the `frameOptions:` variant of `VTDecompressionSessionDecodeFrame` needs iOS 18+; use `VTDecompressionOutputCallbackRecord` + the 5-arg `VTDecompressionSessionDecodeFrame(_:sampleBuffer:flags:frameRefcon:infoFlagsOut:)`.
- System/GPU monitors: `ib_device_system_monitor` uses DVT `DeviceInfoClient::sysmon_process_attributes` to pick valid attrs then `SysmontapClient` (sysmontap feature) for 5s; `ib_device_gpu_monitor` uses DVT `GraphicsClient` (graphics feature). Both return JSON arrays of samples (process list sorted by cpuUsage, top 25).
- Notifications/os_log: `ib_device_notifications`/`ib_device_post_notification` use `NotificationProxyClient` (notification_proxy feature, RSD shim); `ib_device_oslog` uses `OsTraceRelayClient::start_trace(Option<u32>)` and formats `OsTraceLog` lines as JSON strings.
- Energy/DVT info: `ib_device_energy_monitor` uses DVT `EnergyMonitorClient` (start_sampling empty pids, sleep 1.2s, sample_attributes, `EnergySample::from_bytes`); `ib_device_dvt_info` uses `DeviceInfoClient::hardware_information` + `network_information`.
- Configuration: `ib_device_config_get`/`ib_device_config_set` use CoreDevice `ConfigurationServiceClient` (RSD `com.apple.coredevice.configuration`): keys `appearance` (light/dark), `text_size`, `reduce_motion`, `increase_contrast`, `reduce_transparency`, `show_borders`, `liquid_glass_opacity`, `color_filter` (name[,intensity] or empty/off). `ib_device_wallpaper` uses SpringBoardServices wallpaper preview PNGs (`home`/`lock`); `ib_device_set_name` uses lockdown `SetValue DeviceName`.
- Local Rust builds need disk space; `rppairing/target` can be cleaned with `cargo clean --manifest-path rppairing/Cargo.toml` when C: is full.
- Diagnostics (`ib_device_diagnostics`): DiagnosticsRelayClient gasguage/wifi/nand/all converted to JSON. App icon: SpringBoardServicesClient `get_icon_pngdata`. Real-time syslog: Swift timer polls `ib_device_syslog` every 2s and keeps last 300 lines.
- UniversalHid `tap`/`drag` take normalized 0–65535 coordinates; Swift converts from native pixel X/Y using `UIScreen.main.nativeBounds`.
- Hardware buttons: `ib_device_button` (IndigoHidClient usage page 0x0C: home 0x40, power 0x30, vol 0xE9/0xEA, mute 0xE2, siri 0xCF).
- DDI: `ImageMounter` query developer mode / lookup / `mount_developer` (non-personalized; iOS 17+ may require personalized image).
- Location simulation uses `dvt::remote_server::RemoteServerClient` + `LocationSimulationClient`; sysdiagnose uses `DiagnostisServiceClient::capture_sysdiagnose`; backup/restore uses `MobileBackup2Client::backup_from_path` / `restore_from_path` with `FsBackupDelegate`.
- HID/input control (requires `display_stream` idevice feature): `UniversalHidServiceClient` tap/drag, `IndigoHidClient` keyboard text (ASCII HID map), `PasteboardServiceClient` clipboard, `OrientationServiceClient` rotate, `AppServiceClient` process list/kill, AFC upload.
- Apple ID signing (`rppairing/src/sign.rs`): isideload 1.0.3 (`fs-storage`,`install`,`tokio-mt`) logs in, bridges 2FA via `IbTwoFactorCallback` to Swift alert (`TwoFactorBridge` + `ibTwoFactorCallback`), signs IPA via `sign_app`, then calls `device::install_local_app`. Requires device UDID from `refreshInfo`.
- Computer mode device actions (Rust `device.rs` FFI): info, list apps, launch app (`AppServiceClient`), uninstall app (`InstallationProxyClient`), screenshot, syslog (`SyslogRelayClient`), AFC list/read/write, install signed IPA (unzip → `/PublicStaging/<App>.app` → installation_proxy `PackageType=Developer`), power restart/shutdown.
- App-local self-pairing/self-control is loopback-only (own-state actions). On-device RPPairing (iOS 27+) is real and saves a pairing record.
- Computer mode prefers LocalDevVPN when installed: `localdevvpn://enable?scheme=ibridge` connects the loopback and returns to `ibridge://`; on return `DeviceControl` auto-connects (with retries). WireGuard loopback server on 127.0.0.1:51820 + `Loopback.conf` remains as fallback. Then RPPairing→TLS-PSK→RSD tunnel exposes lockdown/installation_proxy/screenshotr/diagnostics_relay.
- Info.plist needs `CFBundleURLTypes` scheme `ibridge` and `LSApplicationQueriesSchemes` containing `localdevvpn`.
- Computer mode Rust flow: `RpPairingFile::from_bytes` → TCP 10.7.0.1:49152 → `RemotePairingClient` pair-verify/validate → `create_tcp_listener` → TCP tunnel port → `connect_tls_psk_tunnel_native` → `Adapter` → `RsdHandshake`; store session globally and take/put it back around each FFI call.
- Rust static lib: CI runs `cargo build --release --target <aarch64-apple-ios|x86_64-apple-ios>` and copies `libib_rppairing.a` to `build/ios-arm64/lib` or `build/ios-sim/lib`; pbxproj links it only for matching SDK. Rust crate must stay type-checkable with `cargo check --manifest-path rppairing/Cargo.toml`.
- On-device pairing Info.plist keys: `BGTaskSchedulerPermittedIdentifiers` (`$(PRODUCT_BUNDLE_IDENTIFIER).pairing.*`), `NSBonjourServices`, `NSLocalNetworkUsageDescription`.
- Pairing file persists at `Application Support/iBridge/rppairing.plist`; `OnDevicePairing.init` reloads it on launch (device name in `UserDefaults` key `ibridge.pairedDeviceName`). Uninstalling the app deletes the container and the pairing file.
- CI builds unsigned device app (`-configuration Release -sdk iphoneos`), verifies plist with python3/plistlib, uploads zip artifact.
- `release` job runs on push to `main` / workflow_dispatch after both builds: creates/updates GitHub Release tag `v<CFBundleShortVersionString>-<run_number>` and attaches `iBridge-unsigned-device.zip` + `iBridge-simulator-app.zip` (needs `contents: write`, `actions: read`).
- `device` job has `needs: simulator` because only one macOS runner is available; running both in parallel makes the device job queue and get cancelled after 15 minutes. If the device job is cancelled while queued, push a new commit (or re-run from the Actions UI) to rebuild.
- Workflow uses macOS runner; cannot test on device locally. Push to `main` triggers CI.
- Git remote uses gh-proxy: `https://gh-proxy.org/https://github.com/chaochenhao2/ibridge.git`.
