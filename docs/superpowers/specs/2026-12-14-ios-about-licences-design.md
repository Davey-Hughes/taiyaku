# iOS About & Licences Design

**Date:** 2026-12-14
**Target:** Native iOS/iPadOS app (`clients/ios/App`, `clients/ios/Packages/TaiyakuKit`, `clients/ios/project.yml`)
**Reference parity:** Taiyaku Web (`web/src/About.tsx`, `web/src/Licence.tsx`, `crates/taiyaku-serve/src/about.rs`)

## Intent & Why

Give the iOS app user-facing build identity and open-source legal notices matching the relevant parts of Taiyaku's web UI—app version, git build commit, GitHub repository link, and full verbatim license texts for Taiyaku and the libraries/fonts shipped in the iOS app—without exposing server-administration details.

## Goals, Non-Goals & Anti-Goals

- **Goals:**
  - Expand `SettingsView`'s existing `About` section with `Version`, `Commit`, `Source`, `Sources Connected`, and `Licences`.
  - Show a 7-character short commit (with dirty indicator when tracked files differ) linking to `<repo>/commit/<full-sha>`, or plain-text `Unknown build` when no valid commit is embedded.
  - Link `Source` to `https://github.com/Davey-Hughes/taiyaku`.
  - Provide a `Licences` drill-down listing all 4 licensed works shipped in iOS (`taiyaku`, `GRDB.swift`, `ZIPFoundation`, `Shippori Mincho B1`) with SPDX identifiers, one-line descriptions, and full verbatim scrollable monospaced license texts.
  - Inject commit metadata into the built app's `Info.plist` during Xcode builds without modifying tracked files, and verify bundled license texts via unit tests.
- **Non-Goals:**
  - No `GET /api/about` requests, no server format/schema version tables, and no OPDS catalog address UI.
  - No server/web-only license notices (`hayro`, `Foxit fonts`, `Adobe CMaps`, `libarchive`, `Zen Kaku Gothic New`, `taiyaku marks`).
  - No Rust server or web UI changes.
- **Anti-Goals:**
  - Do not dirty the git working tree when embedding build commit metadata.
  - Do not require `node_modules` or `xcodegen` for `swift test --package-path clients/ios/Packages/TaiyakuKit` to pass on macOS.
  - Do not render a broken commit link when commit metadata is missing or invalid.

## Constraints

- **Platform:** iOS 17.0+, Swift 6.0 strict concurrency (`Sendable`, `@MainActor`), UIKit/SwiftUI views gated with `#if canImport(UIKit)` so `swift test` runs on macOS.
- **UI conventions:** Native grouped `Form` / `List` rows inheriting system styling (per `clients/ios/README.md`, no custom glass pills inside grouped rows).
- **Commit semantics (matching `crates/taiyaku-serve/src/about.rs`):** Only a 40-character lowercase hex string counts as a valid commit. `TAIYAKU_COMMIT` env var takes precedence and is never marked dirty; otherwise `git rev-parse HEAD` with `git status --porcelain --untracked-files=no` dirty detection; otherwise `nil` (`Unknown build`).
- **Shipped licensed works (4):**
  1. `taiyaku` (`GPL-3.0-or-later`) — repo root `LICENSE`.
  2. `GRDB.swift` (`MIT`) — SQLite toolkit used by `Storage`.
  3. `ZIPFoundation` (`MIT`) — ZIP archive reader used by `ArchiveReader` for CBZ and EPUB files.
  4. `Shippori Mincho B1` (`OFL-1.1`) — the `対訳` kanji glyphs used in the Taiyaku app icons (reader fonts are iOS system fonts).

## Approaches Considered

| Approach | Summary | Tradeoffs | Verdict |
|---|---|---|---|
| **1. Expand Settings `About` section + `Licences` drill-down** | Put `Version`, `Commit`, `Source`, `Sources Connected`, and `Licences` directly in `SettingsView`'s existing `About` section; `Licences` pushes to a list of the 4 works, each pushing to its full license text. | Zero extra taps for version/commit/repo; fits native iOS Settings without nesting "About" inside "About"; keeps Settings compact (5 rows). | **Chosen** |
| **2. Dedicated `AboutView` pushed from Settings** | Single `About Taiyaku` row in Settings pushing to an `AboutView` with an app icon header, build facts, and licences. | Mirrors web's `/about` page and highlights the active app icon, but adds an extra tap for 4 short rows once server-admin tables are omitted. | Rejected |

## Confirmed Decisions

- **Layout:** Approach 1 — inline `About` rows in `SettingsView` + `Licences` list → individual license detail screen.
- **Scope:** App-only info (version, commit link, GitHub repo link, and bundled library/font licenses); no server-admin diagnostics.

## Left to the Builder

- Swift model and view file organization inside `TaiyakuKit`'s `AppUI` module (e.g. `AppBuildInfo.swift`, `LicencesView.swift`, and `Resources/Licences/*.txt` declared via `.process` or `.copy` in `Package.swift`).
- Exact Xcode build script (`clients/ios/scripts/inject-build-info.sh` hooked via `postCompileScripts` or `postBuildScripts` in `clients/ios/project.yml`) writing `TaiyakuGitCommit` and `TaiyakuGitDirty` into the built product's `Info.plist` (`PlistBuddy`), plus `README.md` note if build inputs change.
- Accessibility labels (e.g. announcing dirty builds in words rather than a raw `*`, matching web's `VersionLabel.tsx`) and `AppUITests` coverage (commit parsing/dirty formatting/URLs, license loading, and drift check against repo root `LICENSE`).
