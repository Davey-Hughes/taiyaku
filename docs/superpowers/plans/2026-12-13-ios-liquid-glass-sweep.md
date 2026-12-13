# Taiyaku iOS App-Wide Liquid Glass Sweep Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Extract a shared `TaiyakuDesign` SwiftPM module and bring every screen in the Taiyaku iOS/iPadOS app up to iOS 26 Liquid Glass quality while preserving iOS 17–18 fallbacks and macOS `swift test` compatibility.

**Architecture:** Add a zero-dependency `TaiyakuDesign` library target in `TaiyakuKit` (wired into `Package.swift` and `clients/ios/project.yml`) holding palette tokens, chrome metrics, and `#available(iOS 26.0, *)` Liquid Glass modifiers with blurred iOS 17–18 fallbacks. Migrate `ReaderEngine` and `AppUI` onto `TaiyakuDesign`, modernize `RootNavigationView` to `.tabViewStyle(.sidebarAdaptable)` on iOS 18+, unify all media overlays on `Glass.clear` + Ink tint, and eliminate toolbar/chrome collisions across Library, Series Detail, Downloads, OPDS Browser, and QR Scanner.

**Tech Stack:** Swift 6.0, SwiftUI, SwiftPM (`TaiyakuKit`), XcodeGen (`clients/ios/project.yml`), Xcode 27.2 / iOS 27.2 SDK, Swift Testing (`Testing`).

**Spec:** [docs/superpowers/specs/2026-12-13-ios-liquid-glass-sweep-design.md](../specs/2026-12-13-ios-liquid-glass-sweep-design.md)

## Global Constraints

- Deployment target remains `.iOS(.v17)` (and `.macOS(.v14)` for `swift test` in `TaiyakuKit`).
- Every iOS 26 API (`Glass`, `.glassEffect`, `GlassEffectContainer`, `.buttonStyle(.glass)`, `.buttonStyle(.glassProminent)`) must be gated with `#available(iOS 26.0, *)`.
- Every iOS 18 `Tab` / `.tabViewStyle(.sidebarAdaptable)` usage must be gated with `#available(iOS 18.0, *)`.
- All UIKit-backed SwiftUI views and `UIColor` tokens must be guarded with `#if canImport(UIKit)` so `swift test` compiles cleanly on macOS 14.
- Never nest glass-on-glass (no `.glassEffect` inside `.glassEffect`, no custom capsule backgrounds inside iOS 26 toolbar items, no glass pills inside grouped list rows).
- Never use unblurred low-opacity fills over media (iOS 17–18 media fallbacks must use `.ultraThinMaterial` + Ink tint scrim).
- Zero binary image files in git.

## Review Focus

1. **Out-of-range tint opacity (`< 0` or `> 1`) in `.mediaOverlay(tintOpacity:)`:** Clamped to `0.0...1.0` via `TaiyakuGlassSurfaceRole.clampedTintOpacity` so invalid callers never produce invisible or over-saturated overlays (pinned in Task 1 `TaiyakuDesignTests`).
2. **macOS 14 `swift test` leaking iOS-only SDK symbols:** Pure Swift metrics/tokens compile cross-platform while UIKit/iOS 26 modifiers remain inside `#if canImport(UIKit)` + `#available(iOS 26.0, *)` (pinned by running `swift test` in every task).
3. **Glass-on-glass inside `SeriesDetailView` list rows:** `downloadBadge` is split into `coverDownloadBadge` (smoked `Glass.clear` over cover art) and `inlineDownloadBadge` (plain indicator inside `volumeListRow`), preventing glass nesting inside grouped cards (pinned in Task 4).
4. **QR Scanner nav bar contrast over bright screens:** Removing `.toolbarBackground(.visible)` on iOS 26 keeps `.toolbarColorScheme(.dark, for: .navigationBar)` so the floating Cancel button and title remain readable over live camera video, while iOS 17–18 keeps `.toolbarBackground(.visible)` (pinned in Task 3).
5. **XcodeGen / iOS device build linkage for the new `TaiyakuDesign` target:** Verified via `xcodegen generate` and `xcodebuild` targeting `iphoneos` so UIKit-guarded code paths (not compiled by macOS `swift test`) are type-checked against the iOS 27.2 SDK (pinned in Tasks 2, 3, and 4).

---

### File Structure

- **Create:**
  - `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuDesign/TaiyakuPalette.swift` — Cross-platform color component values, `TaiyakuPalette` (`#if canImport(SwiftUI)`), `TaiyakuTheme` (`#if canImport(UIKit)`), and `TaiyakuChromeMetrics`.
  - `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuDesign/TaiyakuGlass.swift` — `TaiyakuGlassSurfaceRole` (pure Swift), plus `#if canImport(UIKit)` `TaiyakuGlassGroup`, `.taiyakuGlassSurface(...)`, `.taiyakuEmbeddedControlPill(...)`, and `.taiyakuGlassButtonStyle(...)`.
  - `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuDesignTests/TaiyakuDesignTests.swift` — Unit tests for metrics, palette RGB contracts, and surface role opacity clamping.
- **Modify:**
  - `clients/ios/Packages/TaiyakuKit/Package.swift` — Add `TaiyakuDesign` product/target, `TaiyakuDesignTests`, and dependencies from `ReaderEngine` and `AppUI`.
  - `clients/ios/project.yml` — Add `TaiyakuDesign` package product dependency to `Taiyaku`.
  - `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/ReaderFilmstripView.swift` — Remove internal `TaiyakuReaderPalette`; import `TaiyakuDesign` and use `TaiyakuPalette`.
  - `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderView.swift` — Remove private glass helpers; import `TaiyakuDesign`; unify `topHUD` and `noticeBanner` on `.mediaOverlay()`; align margins with `TaiyakuChromeMetrics`.
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AuthenticatedCoverImage.swift` — Remove internal `TaiyakuTheme`; import `TaiyakuDesign`.
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift` — Add `#available(iOS 18.0, *)` `TabView` + `.tabViewStyle(.sidebarAdaptable)` root shell preserving iOS 17 fallback; import `TaiyakuDesign`.
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/QRScannerSheet.swift` — Gate `.toolbarBackground(.visible)` to `< iOS 26`; move bottom prompt pill to `.mediaOverlay()` glass and concentric float margins; apply `.taiyakuGlassButtonStyle` to empty states.
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift` — Upgrade `SourceFilterChip` to interactive glass chips in `TaiyakuGlassGroup`, unread cover badge to `.mediaOverlay(tintOpacity: 0.50)`, empty-state CTAs to `.taiyakuGlassButtonStyle`, and full-bleed grouped scroll background.
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SeriesDetailView.swift` — Replace fixed-width segmented layout picker with single toolbar toggle button, wrap batch actions in `TaiyakuGlassGroup` + `.taiyakuGlassButtonStyle`, apply `.mediaOverlay(tintOpacity: 0.50)` only to cover overlays (split `coverDownloadBadge` vs `inlineDownloadBadge`), and full-bleed grouped background.
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/DownloadsView.swift` — Replace `.safeAreaInset` edge-to-edge `.bar` + `Divider()` delete bar with floating prominent red glass capsule (`maxWidth: 420` centered, concentric float insets).
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/OPDSCatalogBrowserView.swift` — Remove nested capsule background inside toolbar OPDS version badge; move `sectionSwitcherBar` into `.safeAreaInset(edge: .top)` with interactive glass pills and no divider/opaque strip.

---

### Task 1: Create `TaiyakuDesign` Module & Unit Tests

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Package.swift`
- Modify: `clients/ios/project.yml`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuDesign/TaiyakuPalette.swift`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuDesign/TaiyakuGlass.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuDesignTests/TaiyakuDesignTests.swift`

**Interfaces:**
- Consumes: none
- Produces:
  - `public enum TaiyakuChromeMetrics` (`horizontalFloatMargin: CGFloat = 14`, `regularBottomFloatMargin: CGFloat = 12`, `compactBottomFloatMargin: CGFloat = 20`, `hudCornerRadius: CGFloat = 24`, `static func bottomFloatMargin(isRegularWidth: Bool) -> CGFloat`)
  - `public enum TaiyakuGlassSurfaceRole: Sendable, Equatable` (`.mediaOverlay(tintOpacity: Double = 0.42)`, `.regularChrome(tinted: Bool = false)` or `.regularChrome` + optional `Color` parameter on modifier — specifically keep `TaiyakuGlassSurfaceRole` pure `Sendable, Equatable` with `.mediaOverlay(tintOpacity: Double = 0.42)` and `.regularChrome`, plus `public var clampedTintOpacity: Double` and `public var usesClearGlass: Bool`; accept optional `tint: Color? = nil` on `.taiyakuGlassSurface(in:role:interactive:tint:)` so `TaiyakuGlassSurfaceRole` stays pure Foundation-only and `Equatable` without `SwiftUI.Color` equality issues!)
  - `public enum TaiyakuPalette` (`ink`, `text`, `muted`, `line`, `readerAccent`, `appAccent`, plus `public struct RGBColor: Sendable, Equatable` raw components for unit testing)
  - `#if canImport(UIKit) public enum TaiyakuTheme` (`coverAspectRatio: CGFloat = 2.0 / 3.0`, `cardCornerRadius: CGFloat = 8`, `heroCornerRadius: CGFloat = 12`, `accent`, `surfaceSecondary`, `surfaceGrouped`, `coverBorder`)
  - `#if canImport(UIKit) public struct TaiyakuGlassGroup<Content: View>: View` (`public init(spacing: CGFloat = 10, @ViewBuilder content: @escaping () -> Content)`)
  - `#if canImport(UIKit) public extension View`:
    - `func taiyakuGlassSurface<S: Shape>(in shape: S, role: TaiyakuGlassSurfaceRole = .regularChrome, interactive: Bool = false, tint: Color? = nil) -> some View`
    - `func taiyakuEmbeddedControlPill(active: Bool) -> some View`
    - `func taiyakuGlassButtonStyle(prominent: Bool = false) -> some View`

- [ ] **Step 1: Wire `TaiyakuDesign` and `TaiyakuDesignTests` into `Package.swift` and `project.yml`**

In `clients/ios/Packages/TaiyakuKit/Package.swift`:
- Add `.library(name: "TaiyakuDesign", targets: ["TaiyakuDesign"])` to `products`.
- Add `.target(name: "TaiyakuDesign")` to `targets`.
- Add `"TaiyakuDesign"` to `ReaderEngine` and `AppUI` target `dependencies`.
- Add `.testTarget(name: "TaiyakuDesignTests", dependencies: ["TaiyakuDesign"])`.

In `clients/ios/project.yml`:
- Add `- package: TaiyakuKit` / `product: TaiyakuDesign` to `targets.Taiyaku.dependencies`.

- [ ] **Step 2: Write the failing unit tests in `Tests/TaiyakuDesignTests/TaiyakuDesignTests.swift`**

```swift
import CoreGraphics
import TaiyakuDesign
import Testing

@Suite("TaiyakuDesignTests")
struct TaiyakuDesignTests {
    @Test("Chrome metrics match validated iPad and iPhone concentric float geometry")
    func chromeMetricsMatchValidatedGeometry() {
        #expect(TaiyakuChromeMetrics.horizontalFloatMargin == 14)
        #expect(TaiyakuChromeMetrics.regularBottomFloatMargin == 12)
        #expect(TaiyakuChromeMetrics.compactBottomFloatMargin == 20)
        #expect(TaiyakuChromeMetrics.hudCornerRadius == 24)
        #expect(TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: true) == 12)
        #expect(TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: false) == 20)
    }

    @Test("Glass surface roles select clear glass for media overlays and clamp tint opacity")
    func glassSurfaceRolesClampOpacity() {
        let defaultMedia = TaiyakuGlassSurfaceRole.mediaOverlay()
        #expect(defaultMedia.usesClearGlass == true)
        #expect(defaultMedia.clampedTintOpacity == 0.42)

        #expect(TaiyakuGlassSurfaceRole.mediaOverlay(tintOpacity: -0.5).clampedTintOpacity == 0.0)
        #expect(TaiyakuGlassSurfaceRole.mediaOverlay(tintOpacity: 1.8).clampedTintOpacity == 1.0)
        #expect(TaiyakuGlassSurfaceRole.mediaOverlay(tintOpacity: 0.50).clampedTintOpacity == 0.50)

        let chrome = TaiyakuGlassSurfaceRole.regularChrome
        #expect(chrome.usesClearGlass == false)
        #expect(chrome.clampedTintOpacity == 0.0)
    }

    @Test("Palette RGB tokens match Paper/Ink/Vermilion-Coral values")
    func paletteRGBValuesMatchSpec() {
        #expect(TaiyakuPalette.inkRGB == TaiyakuRGB(red: 21, green: 19, blue: 15))
        #expect(TaiyakuPalette.textRGB == TaiyakuRGB(red: 236, green: 228, blue: 212))
        #expect(TaiyakuPalette.mutedRGB == TaiyakuRGB(red: 166, green: 155, blue: 135))
        #expect(TaiyakuPalette.lineRGB == TaiyakuRGB(red: 53, green: 49, blue: 42))
        #expect(TaiyakuPalette.readerAccentRGB == TaiyakuRGB(red: 232, green: 113, blue: 90))
    }
}
```

- [ ] **Step 3: Run `swift test --filter TaiyakuDesignTests` to confirm it fails before implementation**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter TaiyakuDesignTests`
Expected: FAIL (missing source files / undefined `TaiyakuChromeMetrics`, `TaiyakuGlassSurfaceRole`, `TaiyakuPalette`).

- [ ] **Step 4: Implement `TaiyakuPalette.swift` and `TaiyakuGlass.swift`**

In `Sources/TaiyakuDesign/TaiyakuPalette.swift`:
- Define `public struct TaiyakuRGB: Sendable, Equatable` (`red`, `green`, `blue`: `Int`).
- Define `public enum TaiyakuChromeMetrics: Sendable` with exact constants (`14`, `12`, `20`, `24`) and `bottomFloatMargin(isRegularWidth:)`.
- Define `public enum TaiyakuPalette: Sendable` with the RGB structs and `SwiftUI.Color` properties (`ink`, `text`, `muted`, `line`, `readerAccent`, `appAccent`).
- Under `#if canImport(UIKit)`, define `public enum TaiyakuTheme` (`coverAspectRatio`, `cardCornerRadius`, `heroCornerRadius`, `accent`, `surfaceSecondary`, `surfaceGrouped`, `coverBorder`).

In `Sources/TaiyakuDesign/TaiyakuGlass.swift`:
- Define `public enum TaiyakuGlassSurfaceRole: Sendable, Equatable` with `.mediaOverlay(tintOpacity: Double = 0.42)` and `.regularChrome`, exposing `usesClearGlass: Bool` and `clampedTintOpacity: Double` (`min(max(opacity, 0), 1)` for `.mediaOverlay`, `0` for `.regularChrome`).
- Under `#if canImport(UIKit)`:
  - Implement `public struct TaiyakuGlassGroup<Content: View>: View` wrapping `GlassEffectContainer(spacing: spacing)` on `#available(iOS 26.0, *)` and `content()` otherwise.
  - Implement `taiyakuGlassSurface(in:role:interactive:tint:)`:
    - On `#available(iOS 26.0, *)`: base is `role.usesClearGlass ? Glass.clear : Glass.regular`; effective tint is `tint ?? (role.usesClearGlass ? TaiyakuPalette.ink.opacity(role.clampedTintOpacity) : nil)`; apply `.tint(...)` when present and `.interactive()` when `interactive == true`; apply `.glassEffect(configured, in: shape)`.
    - On iOS 17–18 fallback: for `.mediaOverlay`, render `shape.fill(.ultraThinMaterial).overlay(shape.fill(tint ?? TaiyakuPalette.ink.opacity(role.clampedTintOpacity)))` + `shape.stroke(Color.white.opacity(0.18), lineWidth: 1).clipShape(shape)`; for `.regularChrome`, render tinted fill (`shape.fill(tint)`) when `tint != nil` or `shape.fill(.ultraThinMaterial)` when `tint == nil`, plus `shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)` when untinted.
  - Implement `taiyakuEmbeddedControlPill(active: Bool)`: smoked `TaiyakuPalette.ink.opacity(0.64)` + `Color.white.opacity(0.28)` `0.75pt` stroke when inactive, `TaiyakuPalette.readerAccent.opacity(0.90)` + `TaiyakuPalette.readerAccent` `0.75pt` stroke when active.
  - Implement `taiyakuGlassButtonStyle(prominent: Bool)`: `#available(iOS 26.0, *)` applies `.buttonStyle(.glassProminent)` or `.buttonStyle(.glass)`; else `.buttonStyle(.borderedProminent)` or `.buttonStyle(.bordered)`.

- [ ] **Step 5: Run full `swift test` to verify `TaiyakuDesignTests` and all existing suites pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit`
Expected: PASS (0 failures, including `TaiyakuDesignTests`).

- [ ] **Step 6: Commit Task 1**

```bash
git add clients/ios/Packages/TaiyakuKit/Package.swift clients/ios/project.yml clients/ios/Packages/TaiyakuKit/Sources/TaiyakuDesign clients/ios/Packages/TaiyakuKit/Tests/TaiyakuDesignTests
git commit -m "Add TaiyakuDesign module with Liquid Glass helpers and palette tokens"
```

---

### Task 2: Adopt `TaiyakuDesign` & Unify `Glass.clear` Across `ReaderEngine`

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/ReaderFilmstripView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderView.swift`

**Interfaces:**
- Consumes: `TaiyakuPalette`, `TaiyakuChromeMetrics`, `TaiyakuGlassGroup`, `.taiyakuGlassSurface(...)`, `.taiyakuEmbeddedControlPill(...)` from `TaiyakuDesign`
- Produces: Unified `Glass.clear` reader top HUD, bottom HUD, and notice banner backed by `TaiyakuDesign`

- [ ] **Step 1: Replace `TaiyakuReaderPalette` in `ReaderFilmstripView.swift`**

Import `TaiyakuDesign` under `#if canImport(UIKit)`, remove `enum TaiyakuReaderPalette` (lines 437–448), and update all `TaiyakuReaderPalette.*` references in `ReaderFilmstripView.swift` (`accent` → `TaiyakuPalette.readerAccent`, `text` → `TaiyakuPalette.text`, `muted` → `TaiyakuPalette.muted`, `line` → `TaiyakuPalette.line`, `ink` → `TaiyakuPalette.ink`).

- [ ] **Step 2: Migrate `MangaReaderView.swift` onto `TaiyakuDesign` and unify top HUD & notice banner on `.mediaOverlay()`**

Import `TaiyakuDesign`. Remove private `ReaderGlassGroup`, `readerGlassSurface`, and `readerEmbeddedControlPill` (lines 867–933).
Update `MangaReaderView`:
- `topHUD`: use `TaiyakuGlassGroup(spacing: 10)`, `.padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)`. Switch `xmark` button (`in: Circle(), role: .mediaOverlay(), interactive: true`), title/counter capsule (`in: Capsule(), role: .mediaOverlay()`), single-edition capsule (`in: Capsule(), role: .mediaOverlay()`), and `editionPickerPill` (`in: Capsule(), role: .mediaOverlay(), interactive: true`) from default `Glass.regular` to `.mediaOverlay()`. Add `.shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)` to the title/counter and edition text labels so they remain crisp over pure-white manga margins.
- `bottomHUD`: compute `bottomFloat = TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: horizontalSizeClass == .regular)`, use `TaiyakuChromeMetrics.hudCornerRadius`, `TaiyakuChromeMetrics.horizontalFloatMargin`, `.taiyakuGlassSurface(in: RoundedRectangle(cornerRadius: TaiyakuChromeMetrics.hudCornerRadius, style: .continuous), role: .mediaOverlay())`, and `.taiyakuEmbeddedControlPill(active:)`. Update `TaiyakuReaderPalette.*` references in `bottomHUD` and `TaiyakuProgressScrubber` to `TaiyakuPalette.*` (`readerAccent`, `text`, `line`).
- `noticeBanner`: switch to `.taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay())` and `.padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)`.

- [ ] **Step 3: Run SwiftPM tests and iOS compilation check**

Run:
```bash
swift test --package-path clients/ios/Packages/TaiyakuKit
xcodegen generate --spec clients/ios/project.yml
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```
Expected: All SwiftPM tests pass and `xcodebuild` succeeds with 0 errors.

- [ ] **Step 4: Commit Task 2**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/ReaderFilmstripView.swift clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderView.swift
git commit -m "Unify MangaReaderView top HUD and notice banner on TaiyakuDesign Glass.clear"
```

---

### Task 3: Upgrade Root Shell (`AppRouter`) & Camera HUD (`QRScannerSheet`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AuthenticatedCoverImage.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/QRScannerSheet.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift`

**Interfaces:**
- Consumes: `TaiyakuTheme`, `TaiyakuChromeMetrics`, `.taiyakuGlassSurface(...)`, `.taiyakuGlassButtonStyle(...)` from `TaiyakuDesign`
- Produces: `TaiyakuDesign`-backed `TaiyakuTheme` across `AppUI`, iOS 18+/26 `.sidebarAdaptable` `TabView` root shell, and Liquid Glass `QRScannerSheet`

- [ ] **Step 1: Add unit test in `AppUITests.swift` for `AppTab` ordering and metadata**

Add a test asserting `AppTab.allCases == [.library, .downloads, .sources, .settings]` and non-empty `title` / `systemImage` for every case so the unified iOS 18+ `TabView` shell and iOS 17 fallback share identical tab configuration.

- [ ] **Step 2: Remove duplicate `TaiyakuTheme` from `AuthenticatedCoverImage.swift` and import `TaiyakuDesign` across `AppUI`**

Delete `enum TaiyakuTheme` (lines 119–127) from `AuthenticatedCoverImage.swift` and add `import TaiyakuDesign` inside `#if canImport(UIKit)` (plus in `AppRouter.swift`, `QRScannerSheet.swift`, `LibraryView.swift`, `SeriesDetailView.swift`, `DownloadsView.swift`, `OPDSCatalogBrowserView.swift`, `SourcesView.swift`, `EditionPickerSheet.swift` as needed so `TaiyakuTheme` resolves everywhere without errors).

- [ ] **Step 3: Modernize `RootNavigationView` in `AppRouter.swift`**

In `RootNavigationView.body`:
- Wrap shell selection in `if #available(iOS 18.0, *) { adaptiveTabShell } else { if horizontalSizeClass == .regular { splitViewShell } else { tabViewShell } }`.
- Implement `@available(iOS 18.0, *) private var adaptiveTabShell: some View`:
  - `TabView(selection: $environment.selectedTab)` containing four `Tab(tab.title, systemImage: tab.systemImage, value: tab)` entries (`.library` → `NavigationStack { LibraryView() }`, `.downloads` → `NavigationStack { DownloadsView() }` with `.badge(environment.activeDownloadCount)`, `.sources` → `NavigationStack { SourcesView() }`, `.settings` → `NavigationStack { SettingsView() }`).
  - Apply `.tabViewStyle(.sidebarAdaptable)`.
- Preserve `splitViewShell` and `tabViewShell` unchanged for iOS 17.
- In `ReaderPresentationView`, apply `.taiyakuGlassButtonStyle(prominent: true)` / `.taiyakuGlassButtonStyle(prominent: false)` to the error state's "Try Again" and "Close" buttons.

- [ ] **Step 4: Upgrade `QRScannerSheet.swift` to Liquid Glass over live camera**

- Add `@Environment(\.horizontalSizeClass) private var horizontalSizeClass`.
- Replace `.toolbarBackground(scannerState == .scanning ? .visible : .automatic, for: .navigationBar)` with an `#available(iOS 26.0, *)` helper modifier so iOS 26 leaves the navigation bar transparent/floating over live camera video (retaining `.toolbarColorScheme(scannerState == .scanning ? .dark : nil, for: .navigationBar)`), while iOS 17–18 keeps `.toolbarBackground(scannerState == .scanning ? .visible : .automatic, for: .navigationBar)`.
- In `scannerOverlay`: replace `.background(.ultraThinMaterial, in: Capsule()).environment(\.colorScheme, .dark)` on the bottom instruction pill with `.taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay())`, add `.shadow(color: .black.opacity(0.45), radius: 1.5, y: 0.5)` on the white label, and pad with `TaiyakuChromeMetrics.horizontalFloatMargin` horizontally and `TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: horizontalSizeClass == .regular)` at the bottom.
- Switch the `permissionDenied` and `cameraUnavailable` action buttons from `.buttonStyle(.borderedProminent)` / `.bordered` to `.taiyakuGlassButtonStyle(prominent:)`.

- [ ] **Step 5: Run SwiftPM tests and iOS build check**

Run:
```bash
swift test --package-path clients/ios/Packages/TaiyakuKit
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```
Expected: All tests pass and `xcodebuild` succeeds with 0 errors.

- [ ] **Step 6: Commit Task 3**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift
git commit -m "Modernize root TabView shell and QRScannerSheet for iOS 26 Liquid Glass"
```

---

### Task 4: Liquid Glass Sweep Across Library, Series Detail, Downloads & OPDS Browser

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SeriesDetailView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/DownloadsView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/OPDSCatalogBrowserView.swift`

**Interfaces:**
- Consumes: `TaiyakuTheme`, `TaiyakuChromeMetrics`, `TaiyakuGlassGroup`, `.taiyakuGlassSurface(...)`, `.taiyakuGlassButtonStyle(...)` from `TaiyakuDesign`
- Produces: Complete app-wide Liquid Glass consistency across browsing, series detail, downloads, and OPDS feeds

- [ ] **Step 1: Upgrade `LibraryView.swift`**

- `libraryScrollView` & `emptyNoSourcesView`: use `.background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())`.
- `sourceFilterBar`: wrap `HStack(spacing: 8)` inside `TaiyakuGlassGroup(spacing: 8)` and add `.padding(.vertical, 4)` inside the `ScrollView` so glass edges don't clip.
- `SourceFilterChip`: on `#available(iOS 26.0, *)`, use `.taiyakuGlassSurface(in: Capsule(), role: .regularChrome, interactive: true, tint: isSelected ? TaiyakuTheme.accent : nil)` (keeping the existing `TaiyakuTheme.accent` / `TaiyakuTheme.surfaceSecondary` + stroke capsule on iOS 17–18).
- `SeriesGridTile` unread badge: replace `.background(Color.black.opacity(0.76), in: Capsule())` + stroke overlay with `.taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay(tintOpacity: 0.50))`.
- Empty state buttons (`Add a Source`, `Refresh Sources`, `Clear Search`): switch to `.taiyakuGlassButtonStyle(prominent:)`.

- [ ] **Step 2: Upgrade `SeriesDetailView.swift`**

- Scroll background: `.background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())`.
- Toolbar layout toggle: replace the `.segmented` `Picker` with hardcoded `.frame(width: 84)` with a single `Button` toggling `displayStyle` between `.grid` and `.list` (`Image(systemName: displayStyle == .grid ? "list.bullet" : "square.grid.2x2")`), `.accessibilityLabel("Switch Volume Layout")`, and `.accessibilityValue(displayStyle == .grid ? "Grid" : "List")`.
- `actionButtonsSection`: wrap the `HStack(spacing: 10)` in `TaiyakuGlassGroup(spacing: 10)`; apply `.taiyakuGlassButtonStyle(prominent: true)` to `Continue`/`Read` and `.taiyakuGlassButtonStyle(prominent: false)` to `Download All` and `Unread`.
- Cover overlays vs list rows:
  - In `volumeGridItem`: replace `.background(Color.black.opacity(0.72), in: Capsule())` on the multi-edition badge with `.taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay(tintOpacity: 0.50))`, and use `coverDownloadBadge(isOffline:isDownloading:)` which renders the downloading spinner inside `.taiyakuGlassSurface(in: Circle(), role: .mediaOverlay(tintOpacity: 0.50))`.
  - In `volumeListRow`: use `inlineDownloadBadge(isOffline:isDownloading:)` which renders a plain `ProgressView().controlSize(.small)` (no glass surface inside list rows) or the green offline icon.

- [ ] **Step 3: Upgrade `DownloadsView.swift`**

- Add `@Environment(\.horizontalSizeClass) private var horizontalSizeClass`.
- Replace `.safeAreaInset(edge: .bottom)`'s `VStack { Divider(); Button... }.background(.bar)` with a floating concentric action pill:
  - Remove `Divider()` and `.background(.bar)`.
  - Render the destructive `Delete Selected (\(selectedDownloadIDs.count))` button with `.taiyakuGlassButtonStyle(prominent: true)`, `.tint(.red)`, `.controlSize(.large)` (or `.regular` with `minHeight: 44`), `.frame(maxWidth: horizontalSizeClass == .regular ? 420 : .infinity)`, centered in an `HStack` with `.padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)` and `.padding(.bottom, TaiyakuChromeMetrics.regularBottomFloatMargin)`.
- Update `emptyStateView` to `.background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())`.

- [ ] **Step 4: Upgrade `OPDSCatalogBrowserView.swift`**

- Toolbar OPDS version badge (`ToolbarItem(placement: .topBarTrailing)`): remove `.padding(.horizontal, 8).padding(.vertical, 3).background(TaiyakuTheme.surfaceSecondary, in: Capsule())` so iOS 26 does not render a pill nested inside a toolbar glass capsule; render `Text(detectedVersion == .v2 ? "OPDS 2.0" : "OPDS 1.2").font(.caption.weight(.semibold)).foregroundStyle(.secondary)`.
- `sectionSwitcherBar`: remove it from the top of the `VStack` (and remove `Divider()` and `.background(TaiyakuTheme.surfaceGrouped)`). Attach it via `.safeAreaInset(edge: .top, spacing: 0)` on the content `Group` when `isRootBrowser && rootSectionTabs.count >= 2`, wrapping the `HStack(spacing: 8)` in `TaiyakuGlassGroup(spacing: 8)` with `.padding(.vertical, 8)` and styling each tab pill with `.taiyakuGlassSurface(in: Capsule(), role: .regularChrome, interactive: true, tint: isSelected ? TaiyakuTheme.accent : nil)` on iOS 26 (and `TaiyakuTheme.accent` / `.ultraThinMaterial` capsule on iOS 17–18).
- Update loading/error backgrounds to `.background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())` and `Try Again` CTA to `.taiyakuGlassButtonStyle(prominent: true)`.

- [ ] **Step 5: Run full verification (SwiftPM tests, XcodeGen, iOS device build & Wi-Fi deploy to iPad Pro M5)**

Run:
```bash
swift test --package-path clients/ios/Packages/TaiyakuKit
xcodegen generate --spec clients/ios/project.yml
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku \
  -destination 'id=00008142-001E304A1E20401C' \
  -derivedDataPath /tmp/taiyaku-ios-device-build \
  -allowProvisioningUpdates \
  DEVELOPMENT_TEAM=MYAK8Q54G5 PRODUCT_BUNDLE_IDENTIFIER=xyz.daveynet.taiyaku build
xcrun devicectl device install app --device 00008142-001E304A1E20401C \
  /tmp/taiyaku-ios-device-build/Build/Products/Debug-iphoneos/Taiyaku.app
```
Then remove `/tmp/taiyaku-ios-device-build` in its own shell call:
```bash
rm -rf /tmp/taiyaku-ios-device-build
```
Expected: All SwiftPM tests pass, device build succeeds with 0 errors, app installs cleanly on Davey's iPad Pro M5, and `git status` shows zero tracked binaries or modified local signing overrides.

- [ ] **Step 6: Commit Task 4**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibraryView.swift clients/ios/Packages/TaiyakuKit/Sources/AppUI/SeriesDetailView.swift clients/ios/Packages/TaiyakuKit/Sources/AppUI/DownloadsView.swift clients/ios/Packages/TaiyakuKit/Sources/AppUI/OPDSCatalogBrowserView.swift
git commit -m "Apply Liquid Glass sweep to Library, Series Detail, Downloads, and OPDS Browser"
```
