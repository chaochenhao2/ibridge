# iBridge 0.1 — iPhone Self-Connection Probe

A native SwiftUI research prototype for testing what an iOS app can do from inside
the same iPhone. It is **not** a Mac/Xcode emulator and does not claim to provide
system-level control.

## Included
- Device/OS information using public UIKit APIs
- A local TCP listener + client loopback probe using Network.framework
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

## Project structure
- `iBridgeApp.swift` — app entry point
- `ContentView.swift` — UI
- `DeviceInfo.swift` — public device information
- `LoopbackProbe.swift` — local TCP self-connection test
- `Capability.swift` — honest capability inventory
- `LoggerStore.swift` — in-app log store
- `Info.plist` — hand-written app manifest (launch screen, scene manifest, orientations)

## Screen compatibility
`Info.plist` uses a traditional `UILaunchStoryboardName` (`LaunchScreen`) with
`LaunchScreen.storyboard` in Resources, plus `UIApplicationSceneManifest`.
If the launch screen is missing or malformed, iOS runs the app in legacy
compatibility mode: enlarged UI and black bars at the top/bottom.
Do not rely on `INFOPLIST_KEY_*_Generation` build settings for these keys.
CI verifies the built `Info.plist` and compiled storyboard.
