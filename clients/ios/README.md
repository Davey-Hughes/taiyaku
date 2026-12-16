# Taiyaku iOS

Native iOS (iPhone and iPad) manga reader client for `taiyaku serve`, OPDS 2.0 / 1.2 servers (Komga, Stump), and local CBZ archives.

## Search the library

Type in **Search library** above the cover grid. Search starts in the selected library or source. Tap **All Libraries** above the results to widen the same search, even when there are no matches. Tap **This Library**, **This Source**, or the original library’s chip to narrow it again. Clearing the search returns to your original library, Continue Reading and previous media filter.

With multiple sources configured, **All Libraries** search gives each matching source its own row with a result count. Swipe across a long row or tap **Show Grid** to expand that source. Tap **Show Row** to collapse it. The same title from two sources appears in both rows.

Online Taiyaku search uses the same matches as the web library for your account and library, including alternate titles, volume titles and authors. Cached results can appear while the server answers. If some server matches aren’t in the app’s catalog yet, tap **Refresh Library** in the search results.

You can leave out spaces and common punctuation (`oshinoko` finds `[Oshi no Ko]`) and use either half-width or full-width Japanese (`ｶﾞﾗｽ` finds `ガラス`). `カ` and `ガ` stay distinct. Searching by romanization requires that spelling in the catalog.

Local imports, OPDS and offline Taiyaku search use titles and authors already cached in the app. In a selected Taiyaku library, cached volumes are searchable only if the app knows they belong to that library. Older servers supplement cached results with up to 20 series and 20 standalone books and may return a shared series when the matching volume is outside the selected library. OPDS search does not query the remote catalog.

## Prerequisites

- macOS with Xcode 16+ / iOS 17+ SDK (verified with Xcode 27.2)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- SVG renderer for the generated App Icon PNGs: either `web/` dependencies (`pnpm -C web install`, using `@resvg/resvg-js`) or `librsvg` (`brew install librsvg`)

## Unit Tests (SwiftPM)

All `TaiyakuKit` modules (`CoreModels`, `TaiyakuDesign`, `Storage`, `ArchiveReader`, `TaiyakuAPI`, `OPDSClient`, `DownloadEngine`, `ReaderEngine`, `AppUI`) run directly on macOS without booting an iOS Simulator:

```bash
swift test --package-path clients/ios/Packages/TaiyakuKit
```

Run the UIKit cover-rendering test on an iPhone simulator from the package directory:

```bash
cd clients/ios/Packages/TaiyakuKit
xcodebuild test -scheme TaiyakuKit-Package \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -parallel-testing-enabled NO \
  -only-testing:AppUITests/AuthenticatedCoverImageTests \
  CODE_SIGNING_ALLOWED=NO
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

Xcode builds run `scripts/inject-build-info.sh` to embed the current git commit (or `TAIYAKU_COMMIT`, when set) into the built app's `Info.plist` for Settings → About without modifying tracked files.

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

## UI & Liquid Glass Design Conventions

All new iOS/iPadOS screens (including the upcoming EPUB reader) must carry forward Taiyaku's iOS 26 Liquid Glass design system via the shared `TaiyakuDesign` module:

- **Use `TaiyakuDesign` primitives:** Import `TaiyakuDesign` for Paper/Ink/Vermilion-Coral tokens (`TaiyakuPalette`, `TaiyakuTheme`), concentric float geometry (`TaiyakuChromeMetrics`), and glass modifiers (`TaiyakuGlassGroup`, `.taiyakuGlassSurface`, `.taiyakuEmbeddedControlPill`, `.taiyakuCoverBadge`, `.taiyakuGlassButtonStyle`). Do not duplicate palette or glass helpers inside feature modules.
- **Floating HUDs over media:** Use `.taiyakuGlassSurface(in: ..., role: .mediaOverlay())` (`Glass.clear` + Ink tint) over manga/book pages and live camera feeds so chrome stays genuinely translucent while keeping contrast over bright pages. Align floating bottom chrome to `TaiyakuChromeMetrics` (`14pt` horizontal, `12pt` regular / `20pt` compact bottom, `24pt` continuous corner radius).
- **Floating app chrome & navigation:** Group adjacent floating glass controls inside `TaiyakuGlassGroup`, use `.taiyakuGlassSurface(in: ..., role: .regularChrome, interactive: true)` for floating filter/section chips, `.taiyakuGlassButtonStyle(prominent:)` for standalone/floating CTAs, and keep root navigation on iOS 18+ `TabView` + `.tabViewStyle(.sidebarAdaptable)` (with iOS 17 fallback).
- **Cover placeholders:** Show the title and, at 64 pt wide or more, the item's author when artwork is missing. Individual volume covers in Series Detail and Downloads show only the volume's own author; an authorless volume shows its title only. The Series Detail header can use the first authored volume when the series has no author.
- **Never nest glass-on-glass & keep scrolling grids fast:**
  - Controls embedded inside a glass HUD must use `.taiyakuEmbeddedControlPill(active:)` (smoked translucent Ink pill, never nested `.glassEffect` or vanishing low-opacity white fills).
  - Repeating cover badges inside `LazyVGrid` / scrolling collections must use `.taiyakuCoverBadge(in:)` (lightweight smoked Ink pill with light foreground) rather than per-cell live `.glassEffect` lenses, keeping adaptive sidebar/grid animations smooth on all devices.
  - Never draw custom capsule backgrounds inside iOS 26 toolbar items or place glass pills inside grouped `List`/`Form` rows; let native `Form`, `List(.insetGrouped)`, and `.presentationDetents` inherit system Liquid Glass automatically.
- **Availability & macOS test compatibility:** Deployment target is iOS 17.0. Gate iOS 26 APIs behind `#available(iOS 26.0, *)` (always pairing `.ultraThinMaterial` + Ink scrim on iOS 17–18 media fallbacks, never unblurred low-opacity fills), iOS 18 `Tab`/`.sidebarAdaptable` behind `#available(iOS 18.0, *)`, and UIKit-backed views behind `#if canImport(UIKit)` so `swift test` runs cleanly on macOS.
- **Zero binary images in git:** Keep app icons and vector art as text SVG sources rendered during `xcodegen`.
