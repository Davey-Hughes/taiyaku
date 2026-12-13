# Taiyaku iOS App-Wide Liquid Glass Sweep Design

**Date:** 2026-12-13
**Status:** Approved
**Branch:** `feat/ios-liquid-glass` (stacked on `feat/ios-filmstrip-regroup` + `feat/ios-app-icon`)

## Intent

Bring the entire Taiyaku iOS/iPadOS app up to iOS 26 Liquid Glass quality, carrying forward the optical rules already validated on Davey's iPad Pro M5 in `feat/ios-filmstrip-regroup` (the unified `Glass.clear` bottom HUD) across every screen and extracting a reusable design module (`TaiyakuDesign`) that Phase 2 EPUB Reader will adopt from day one.

## Goals, Non-Goals, and Anti-Goals

### Goals
- Extract a shared `TaiyakuDesign` SwiftPM target in `TaiyakuKit` (and `project.yml`) imported by `ReaderEngine`, `AppUI`, and future `EPUBReader`.
- Modernize `RootNavigationView` to `TabView` with `Tab(...)` + `.tabViewStyle(.sidebarAdaptable)` on iOS 18+/26 for native iPadOS 26 floating Liquid Glass top tab bar + toggleable sidebar and iPhone floating bottom tab bar, preserving the existing `NavigationSplitView` / `.tabItem` fallback on iOS 17.
- Unify floating media-overlaid HUDs (reader top HUD, reader notice banner, QR scanner prompt pill) on `Glass.clear` + Ink tint (`#15130f` at `0.42` opacity) so overlays keep genuine transparency and WCAG contrast over bright pages and live camera video; use lightweight smoked Ink badges (`.taiyakuCoverBadge`) on repeating `LazyVGrid` covers so adaptive sidebar/grid animations avoid 15–30 simultaneous live GPU backdrop lenses.
- Upgrade floating chrome, filter chips, action buttons, and multi-select bars to native iOS 26 Liquid Glass (`GlassEffectContainer`, `.glassEffect`, `.glass` / `.glassProminent` button styles) with clean iOS 17–18 blurred-material fallbacks.
- Remove chrome collisions with iOS 26 Liquid Glass toolbars (nested capsule inside OPDS toolbar, hardcoded segmented picker width in Series Detail, forced `.toolbarBackground(.visible)` over the QR camera feed).

### Non-Goals
- Implementing Phase 2 EPUB Reader (separate follow-up lane; this sweep establishes the shared `TaiyakuDesign` primitives it will use).
- Changing the validated reader bottom HUD layout, filmstrip regrouping behavior, or App Icon picker design.
- Raising the iOS deployment target above iOS 17.0.

### Anti-Goals (Failure Conditions)
- **Glass-on-glass nesting:** Never place `.glassEffect` inside another `.glassEffect` container or draw custom capsule backgrounds inside iOS 26 toolbar items.
- **Vanishing controls on white pages:** Never use low-opacity white fills (e.g., `Color.white.opacity(0.12)`) inside `Glass.clear` surfaces over manga pages; keep embedded controls as smoked translucent pills (`ink.opacity(0.64)` + `white.opacity(0.28)` hairline).
- **Unblurred flat fallbacks over floating media HUDs:** iOS 17–18 fallbacks for floating `.mediaOverlay` HUDs must use `.ultraThinMaterial` + Ink scrim, never flat unblurred opacity fills. (Repeating grid-card cover badges intentionally use high-contrast smoked Ink `0.76` capsules via `.taiyakuCoverBadge` to avoid per-cell live GPU backdrop lenses.)
- **Broken macOS `swift test` or iOS 17–18 compilation:** Every iOS 26 API must be gated with `#available(iOS 26.0, *)`, iOS 18 `Tab`/`.sidebarAdaptable` with `#available(iOS 18.0, *)`, and UIKit-only code with `#if canImport(UIKit)`.

## Constraints

- Deployment target: `.iOS(.v17)` (plus `.macOS(.v14)` for `swift test` in `TaiyakuKit`).
- Zero binary images in git.
- Built with Xcode 27.2 / iOS 27.2 SDK; verified via `swift test`, Xcode device build, and live Wi-Fi install on Davey's iPad Pro M5.

## Approaches Considered

1. **Dedicated `TaiyakuDesign` SwiftPM target + full sweep (Chosen):** Add a lightweight `TaiyakuDesign` library target in `TaiyakuKit` (and `clients/ios/project.yml`) imported by `ReaderEngine` and `AppUI`. Clean module boundary for Phase 2 EPUB Reader and any future UI module without coupling app-wide design tokens to manga `ReaderEngine`.
2. **Export glass helpers directly from `ReaderEngine` (Rejected):** Avoids adding a SwiftPM target, but mixes Library/Downloads/QR Scanner styling into `ReaderEngine` and forces future EPUB Reader modules to depend on the manga reader target.

## Detailed Design

### 1. Shared `TaiyakuDesign` Module (`Sources/TaiyakuDesign/`)

Add a `TaiyakuDesign` target (no external dependencies; only `Foundation` and `SwiftUI`, with UIKit surface tokens guarded by `#if canImport(UIKit)`) and a `TaiyakuDesignTests` test target.

- **`TaiyakuPalette`** (Paper/Ink/Accent color tokens):
  - `ink` (`#15130f`), `text` (`#ece4d4`), `muted` (`#a69b87`), `line` (`#35312a`), `readerAccent` (`#e8715a`).
  - `appAccent` (`rgb(0.85, 0.34, 0.24)`), plus `#if canImport(UIKit)` semantic tokens (`surfaceGrouped`, `surfaceSecondary`, `coverBorder`, `coverAspectRatio = 2.0 / 3.0`, `cardCornerRadius = 8`, `heroCornerRadius = 12`) replacing the file-private `TaiyakuTheme` in `AuthenticatedCoverImage.swift` and `TaiyakuReaderPalette` in `ReaderFilmstripView.swift`.
- **`TaiyakuChromeMetrics`** (pure Swift, unit-tested):
  - `horizontalFloatMargin: CGFloat = 14`
  - `regularBottomFloatMargin: CGFloat = 12`
  - `compactBottomFloatMargin: CGFloat = 20`
  - `hudCornerRadius: CGFloat = 24`
  - `bottomFloatMargin(isRegularWidth: Bool) -> CGFloat`
- **`TaiyakuGlassSurfaceRole`** (pure Swift enum):
  - `.mediaOverlay(tintOpacity: Double = 0.42)` — iOS 26: `Glass.clear.tint(TaiyakuPalette.ink.opacity(tintOpacity))` (plus `.interactive()` when `interactive == true`). iOS 17–18: `.ultraThinMaterial` + `TaiyakuPalette.ink.opacity(tintOpacity)` overlay + `Color.white.opacity(0.18)` 1pt stroke.
  - `.regularChrome(tint: Color? = nil)` — iOS 26: `Glass.regular` (optionally tinted + `.interactive()`). iOS 17–18: `.ultraThinMaterial` (or tinted fill when `tint != nil`) + subtle primary hairline stroke (`Color.primary.opacity(0.08)`).
- **`TaiyakuGlassGroup<Content>`:** Wraps `GlassEffectContainer(spacing:)` on `#available(iOS 26.0, *)`; passthrough on iOS 17–18.
- **View modifiers** (`#if canImport(UIKit)` so macOS 14 `swift test` stays clean while pure Swift metrics/roles remain cross-platform):
  - `.taiyakuGlassSurface(in: Shape, role: TaiyakuGlassSurfaceRole, interactive: Bool = false)`
  - `.taiyakuCoverBadge(in: InsettableShape)` — lightweight smoked Ink (`#15130f` at `0.76` opacity + `white.opacity(0.24)` hairline) badge for repeating grid cover overlays (avoids per-cell live GPU `.glassEffect` lenses).
  - `.taiyakuEmbeddedControlPill(active: Bool)` — smoked translucent capsule (`ink.opacity(0.64)` + `white.opacity(0.28)` hairline inactive; `readerAccent.opacity(0.90)` + `readerAccent` border active).
  - `.taiyakuGlassButtonStyle(prominent: Bool)` — uses `.buttonStyle(.glassProminent)` / `.buttonStyle(.glass)` on `#available(iOS 26.0, *)`, falling back to `.buttonStyle(.borderedProminent)` / `.buttonStyle(.bordered)` on iOS 17–18.

### 2. Root Navigation Shell (`AppUI/AppRouter.swift`)

- On `#available(iOS 18.0, *)`: replace the manual `horizontalSizeClass == .regular` branch with a unified `TabView(selection: $environment.selectedTab)` declaring four `Tab` items (`.library`, `.downloads` with `.badge(environment.activeDownloadCount)`, `.sources`, `.settings`), each hosting its own `NavigationStack`, with `.tabViewStyle(.sidebarAdaptable)`.
- On iOS 17: preserve the existing `horizontalSizeClass == .regular ? splitViewShell : tabViewShell` implementation unchanged.
- Keep `.tint(TaiyakuTheme.accent)` at the root so system glass selection highlights adopt Taiyaku's vermilion accent.

### 3. Reader Top HUD & Notice Banner (`ReaderEngine/MangaReaderView.swift`, `ReaderFilmstripView.swift`)

- Replace local `TaiyakuReaderPalette`, `ReaderGlassGroup`, `readerGlassSurface`, and `readerEmbeddedControlPill` with `TaiyakuDesign` equivalents.
- Update `topHUD`:
  - Wrap controls in `TaiyakuGlassGroup(spacing: 10)` with `.padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)` (`14pt`, matching `bottomHUD`).
  - Switch `xmark` close button (`interactive: true`), title/counter capsule, single-edition capsule, and `editionPickerPill` (`interactive: true`) from `Glass.regular` to `.taiyakuGlassSurface(in: ..., role: .mediaOverlay())` so top and bottom HUDs match over bright manga pages.
  - Add subtle legibility shadow (`Color.black.opacity(0.55), radius: 1.5, y: 0.5`) on top HUD labels matching the bottom HUD scrubber numbers.
- Update `noticeBanner`: switch to `.taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay())`.
- Leave `bottomHUD` layout, filmstrip cards, scrubber, and embedded smoked control pills intact (wired through `TaiyakuDesign` constants/modifiers).

### 4. QR Scanner (`AppUI/QRScannerSheet.swift`)

- On `#available(iOS 26.0, *)`: do not apply `.toolbarBackground(.visible, for: .navigationBar)` when `scannerState == .scanning`, allowing the native iOS 26 Liquid Glass Cancel button and title to float directly over the live camera preview with `.toolbarColorScheme(.dark, for: .navigationBar)`. Keep `.toolbarBackground(.visible, ...)` on iOS 17–18.
- Replace `.background(.ultraThinMaterial, in: Capsule())` on the bottom instruction pill in `scannerOverlay` with `.taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay())` and `.padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)` / `.padding(.bottom, TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: horizontalSizeClass == .regular))`.
- Use `.taiyakuGlassButtonStyle(prominent:)` for the permission-denied and camera-unavailable action buttons.

### 5. Library (`AppUI/LibraryView.swift`)

- **`SourceFilterChip` & `sourceFilterBar`:** Wrap the horizontal `HStack` in `TaiyakuGlassGroup(spacing: 8)` with `.padding(.vertical, 4)` inside the `ScrollView` so glass edges aren't clipped. Apply `.taiyakuGlassSurface(in: Capsule(), role: .regularChrome(tint: isSelected ? TaiyakuTheme.accent : nil), interactive: true)` on iOS 26 (keeping the crisp solid-accent / secondary-capsule styling on iOS 17–18).
- **Cover overlays (`SeriesGridTile` unread badge):** Use lightweight smoked Ink `.taiyakuCoverBadge(in: Capsule())` (matching the Ink HUD palette without spawning per-tile live GPU `.glassEffect` lenses inside scrolling `LazyVGrid` cells during adaptive sidebar animations).
- **Scroll surface:** Keep `.background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())` so content scrolls cleanly under the iOS 26 floating Liquid Glass navigation bar and tab bar without an opaque seam.
- **Empty state actions:** Apply `.taiyakuGlassButtonStyle(prominent:)` for consistent iOS 26 glass CTAs.

### 6. Series Detail (`AppUI/SeriesDetailView.swift`)

- **Toolbar layout toggle:** Replace the `.segmented` `Picker` with hardcoded `.frame(width: 84)` with a single native toolbar toggle `Button` switching between `.grid` and `.list` (`Image(systemName: displayStyle == .grid ? "list.bullet" : "square.grid.2x2")`, with `accessibilityLabel("Switch Volume Layout")` and `accessibilityValue(displayStyle == .grid ? "Grid" : "List")`). This renders cleanly inside iOS 26's circular Liquid Glass toolbar button and never crowds inline series titles.
- **Batch action buttons (`Continue`/`Read`, `Download All`, `Unread`):** Wrap in `TaiyakuGlassGroup(spacing: 10)` and apply `.taiyakuGlassButtonStyle(prominent: true)` on the primary reading button and `.taiyakuGlassButtonStyle(prominent: false)` on the download buttons.
- **Cover overlays:** Use lightweight smoked Ink `.taiyakuCoverBadge(in: ...)` on the multi-edition badge (`"\(editions.count) ed."`) and cover downloading spinner circle (`volumeGridItem`) to avoid per-tile live GPU backdrop lenses inside scrolling grids. Keep `volumeListRow`'s inline downloading spinner plain (no glass inside list rows).
- **Scroll surface:** Use `.background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())`.

### 7. Downloads (`AppUI/DownloadsView.swift`)

- **Floating multi-select delete bar:** Replace the `.safeAreaInset(edge: .bottom)` edge-to-edge `VStack { Divider(); Button... }.background(.bar)` with a floating concentric glass container:
  - No `Divider()` and no `.background(.bar)`.
  - Render the destructive `Delete Selected (N)` action inside a full-width (max-width capped on regular iPad width, e.g. `420pt`, centered) `.taiyakuGlassButtonStyle(prominent: true)` + `.tint(.red)` capsule (or `.taiyakuGlassSurface` fallback container on iOS 17–18), padded with `TaiyakuChromeMetrics.horizontalFloatMargin` horizontally and `12pt` bottom so it floats cleanly above the iPhone tab bar and iPad home indicator.
- Keep `List(.insetGrouped)` native so iOS 26 renders standard grouped sections cleanly.

### 8. OPDS Browser, Sources, Sheets & Settings

- **`OPDSCatalogBrowserView`:**
  - Remove `.background(TaiyakuTheme.surfaceSecondary, in: Capsule())` from the `ToolbarItem(placement: .topBarTrailing)` OPDS version label to eliminate nested pill-in-glass on iOS 26; render clean `.font(.caption.weight(.semibold)).foregroundStyle(.secondary)` text directly in the toolbar item.
  - Move `sectionSwitcherBar` into `.safeAreaInset(edge: .top)` (dropping the hard `Divider()` and opaque `.background(TaiyakuTheme.surfaceGrouped)`) and style each tab pill using the same `TaiyakuGlassGroup` + interactive `.taiyakuGlassSurface(in: Capsule(), ...)` pattern as `LibraryView`'s source filter chips so list content glides cleanly beneath the floating glass switcher.
- **`SourcesView`, `EditionPickerSheet`, `SettingsView`, `AppIconPickerView`:**
  - Keep native `Form` / `List(.insetGrouped)` and `.presentationDetents([.medium, .large])` untouched so iOS 26 applies native Liquid Glass sheets and toolbars automatically.
  - Keep inline list-row badges (`Taiyaku`, `OPDS`, `Local`, `Draft`, `Default`) as lightweight tinted semantic pills (never glass-in-list-row).
  - Verify contrast in both Light (Paper/System Light) and Dark (Ink/System Dark) appearances across all views.

## Left to the Builder

- Exact SwiftUI file decomposition inside `Sources/TaiyakuDesign/` (e.g., `TaiyakuPalette.swift`, `TaiyakuGlass.swift`).
- Unit test cases in `TaiyakuDesignTests` (metrics, surface role configuration, availability-safe pure helpers) and any updated assertions in `AppUITests` / `ReaderEngineTests`.
- Ensuring `xcodegen generate --spec clients/ios/project.yml` cleanly wires `TaiyakuDesign` into the Xcode project and passes both `swift test` and device build for Davey's iPad Pro M5.
