# Taiyaku iOS

Native iOS (iPhone and iPad) manga reader client for `taiyaku serve`, OPDS 2.0 / 1.2 servers (Komga, Stump), and local CBZ archives.

## Prerequisites

- macOS with Xcode 16+ / iOS 17+ SDK (verified with Xcode 27.2)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- SVG renderer for the generated App Icon PNGs: either `web/` dependencies (`pnpm -C web install`, using `@resvg/resvg-js`) or `librsvg` (`brew install librsvg`)

## Unit Tests (SwiftPM)

All `TaiyakuKit` modules (`CoreModels`, `Storage`, `ArchiveReader`, `TaiyakuAPI`, `OPDSClient`, `DownloadEngine`, `ReaderEngine`, `AppUI`) run directly on macOS without booting an iOS Simulator:

```bash
swift test --package-path clients/ios/Packages/TaiyakuKit
```

## Xcode Project Generation

`clients/ios/Taiyaku.xcodeproj` is generated from `clients/ios/project.yml` and gitignored:

```bash
xcodegen generate --spec clients/ios/project.yml
```

## Simulator Builds

After generating `clients/ios/Taiyaku.xcodeproj`, build for iPhone and iPad Simulators:

```bash
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' build
```

List available simulator destinations on your machine with `xcrun simctl list devices available` if you want to substitute another iPhone or iPad model.

## Sideloading to a Personal iPhone or iPad (Free Apple ID)

The app intentionally uses no paid-account entitlements (no iCloud Keychain sync, App Groups, or Push Notifications). Credentials are stored locally in the device Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) and downloads use a standard background `URLSession`.

1. Generate and open the project in Xcode:
   ```bash
   xcodegen generate --spec clients/ios/project.yml
   open clients/ios/Taiyaku.xcodeproj
   ```
2. In Xcode, add your Apple ID under **Settings → Accounts** (a free Apple ID / Personal Team is sufficient).
3. Select the **Taiyaku** project → **Taiyaku** target → **Signing & Capabilities**:
   - Enable **Automatically manage signing**.
   - Select your **Personal Team** under **Team**.
   - Change **Bundle Identifier** from `dev.taiyaku.app` to a unique reverse-DNS identifier you control (for example `com.yourname.taiyaku`).
4. Connect your iPhone or iPad via USB (or pair over Wi-Fi), enable **Developer Mode** on the device under **Settings → Privacy & Security → Developer Mode**, and select your device as the run destination.
5. Press **⌘R** (Run) to build and install. On first launch, trust your developer certificate on the device under **Settings → General → VPN & Device Management**.

Note: Apps signed with a free Personal Team expire after 7 days; reconnect and press **⌘R** in Xcode to re-sign without losing your local database, Keychain credentials, or downloaded volumes.
