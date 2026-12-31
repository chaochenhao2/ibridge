# iBridge Agent Notes

## Overview
Native SwiftUI iOS research prototype (iOS 16+). No third-party dependencies.
See `README.md` for scope and limitations.

## Layout
- `iBridge/iBridgeApp.swift` — `@main` SwiftUI App
- `iBridge/ContentView.swift` — single screen UI (device info, loopback test, capability audit, event log)
- `iBridge/DeviceInfo.swift` — public device info via UIKit
- `iBridge/LoopbackProbe.swift` — Network.framework loopback TCP test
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
- ContentView shows Screen/Native resolution rows and version `0.2` to verify the installed build.
- CI builds unsigned device app (`-configuration Release -sdk iphoneos`), verifies plist with python3/plistlib, uploads zip artifact.
- `device` job has `needs: simulator` because only one macOS runner is available; running both in parallel makes the device job queue and get cancelled after 15 minutes.
- Workflow uses macOS runner; cannot test on device locally. Push to `main` triggers CI.
- Git remote uses gh-proxy: `https://gh-proxy.org/https://github.com/chaochenhao2/ibridge.git`.
