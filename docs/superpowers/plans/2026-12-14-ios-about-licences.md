# iOS About & Licences Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Expand the iOS app's Settings `About` section with version, git commit link, GitHub repository link, and a `Licences` drill-down showing full verbatim license texts for Taiyaku and its shipped iOS libraries/fonts, with commit metadata injected during Xcode builds.

**Architecture:** `AppBuildInfo` (pure value model in `AppUI`) reads version and git commit keys from `Info.plist` using the same 40-character lowercase hex rules as `crates/taiyaku-serve/src/about.rs`. Verbatim license texts for `taiyaku`, `GRDB.swift`, `ZIPFoundation`, and `Shippori Mincho B1` live as `TaiyakuKit` `AppUI` bundle resources loaded by `LicensedWork` and rendered in `LicencesView` → `LicenceDetailView`. An Xcode post-build script (`clients/ios/scripts/inject-build-info.sh`) writes `TaiyakuGitCommit` and `TaiyakuGitDirty` into the built product's `Info.plist` without modifying tracked files.

**Tech Stack:** Swift 6.0, SwiftUI (iOS 17+), SwiftPM (`TaiyakuKit`), Swift Testing (`Testing`), XcodeGen (`project.yml`), bash + `PlistBuddy`.

**Spec:** `docs/superpowers/specs/2026-12-14-ios-about-licences-design.md`

## Global Constraints

- Deployment target: iOS 17.0+, Swift 6.0 strict concurrency (`Sendable`, `@MainActor` on UI views/models).
- UIKit/SwiftUI views in `AppUI` must be wrapped in `#if canImport(UIKit)` so `swift test --package-path clients/ios/Packages/TaiyakuKit` runs cleanly on macOS without an iOS Simulator.
- Use native SwiftUI `Form`/`List` styling; do not add custom glass pills inside grouped rows (per `clients/ios/README.md`).
- Repository URL is `https://github.com/Davey-Hughes/taiyaku`.
- Commit validation matches `crates/taiyaku-serve/src/about.rs`: only a 40-character lowercase hex string (`0-9`, `a-f`) is valid; `TAIYAKU_COMMIT` env var wins and is never marked dirty; otherwise `git rev-parse HEAD` + `git status --porcelain --untracked-files=no`; otherwise unset (`Unknown build`).
- Never modify tracked files in git during a build to inject commit metadata.
- Never require `node_modules` or `xcodegen` for `swift test` to pass on macOS.
- Licensed works (4): `taiyaku` (`GPL-3.0-or-later`), `GRDB.swift` (`MIT`), `ZIPFoundation` (`MIT`), `Shippori Mincho B1` (`OFL-1.1`).
- Use "directory" (never "folder") in UI copy, docs, and comments; avoid history-marker comments checked by `scripts/check-comments.mjs`.

## Review Focus

1. **Invalid commit strings (uppercase, short/long, non-hex, empty):** `AppBuildInfo` must treat them as `nil` (`Unknown build`, `commitURL == nil`, `isDirty == false`) so no broken GitHub URL is produced. (Tested in Task 1.)
2. **Dirty flag with missing or invalid commit:** `AppBuildInfo` must force `isDirty == false` and display `Unknown build` rather than `"Unknown build*"`. (Tested in Task 1.)
3. **Missing bundled license text:** `LicensedWork.loadText(from:)` must return `nil` gracefully instead of force-unwrapping `Bundle.module`, and `LicenceDetailView` must render a readable fallback message. (Tested in Task 2.)
4. **Stale `Info.plist` keys across builds:** Re-running `inject-build-info.sh` in a clean repo or non-git directory after a prior dirty build must clear stale `TaiyakuGitCommit` / `TaiyakuGitDirty` keys. (Tested in Task 4.)
5. **macOS `swift test` isolation & Xcode simulator compilation:** `swift test` must pass on macOS with zero simulator or `node_modules` dependency, and `xcodegen` + `xcodebuild` must compile the iOS app cleanly with injected commit keys in the built `Info.plist`. (Verified in Tasks 1–4.)

---

### Task 1: `AppBuildInfo` Model & Commit Formatting

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppBuildInfo.swift`
- Create: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppAboutTests.swift`

**Interfaces:**
- Consumes: `Foundation` (`Bundle`, `URL`)
- Produces:
  - `public struct AppBuildInfo: Sendable, Equatable`
    - `public static let defaultRepositoryURL: URL` (`https://github.com/Davey-Hughes/taiyaku`)
    - `public static let commitInfoKey = "TaiyakuGitCommit"`
    - `public static let dirtyInfoKey = "TaiyakuGitDirty"`
    - `public let shortVersion: String`
    - `public let buildNumber: String`
    - `public let commit: String?` (validated 40-char lowercase hex, or `nil`)
    - `public let isDirty: Bool` (`false` whenever `commit == nil`)
    - `public let repositoryURL: URL`
    - `public init(shortVersion: String, buildNumber: String, commit: String?, isDirty: Bool, repositoryURL: URL = defaultRepositoryURL)`
    - `public init(infoDictionary: [String: Any]?, repositoryURL: URL = defaultRepositoryURL)`
    - `public static var main: AppBuildInfo`
    - `public static func validFullHash(_ raw: String?) -> String?`
    - `public var versionDisplay: String` (`"\(shortVersion) (\(buildNumber))"`)
    - `public var shortCommit: String?` (first 7 chars of `commit`)
    - `public var commitDisplay: String` (`"Unknown build"`, `"\(short)"`, or `"\(short) (uncommitted changes)"`)
    - `public var commitAccessibilityLabel: String` (`"Unknown build"`, `"Build \(short)"`, or `"Build \(short), with uncommitted changes"`)
    - `public var commitURL: URL?` (`<repositoryURL>/commit/<full-sha>` when `commit != nil`, else `nil`)
    - `public var repositoryDisplayHostPath: String` (`"github.com/Davey-Hughes/taiyaku"`)

- [ ] **Step 1: Write failing `AppBuildInfo` tests in `AppAboutTests.swift`**

Create `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppAboutTests.swift` with `@Suite("AppBuildInfo")` tests verifying:
- `validCommitClean`: valid 40-char lowercase hex (`"0123456789abcdef0123456789abcdef01234567"`) with `dirty: false` yields `shortCommit == "0123456"`, `commitDisplay == "0123456"`, `commitAccessibilityLabel == "Build 0123456"`, and `commitURL == URL(string: "https://github.com/Davey-Hughes/taiyaku/commit/0123456789abcdef0123456789abcdef01234567")`.
- `validCommitDirty`: valid 40-char hex with `dirty: true` yields `isDirty == true`, `commitDisplay == "0123456 (uncommitted changes)"`, `commitAccessibilityLabel == "Build 0123456, with uncommitted changes"`, and keeps the same `commitURL`.
- `invalidCommitsRejected`: `nil`, `""`, 39-char hex, 41-char hex, uppercase 40-char hex, non-hex 40-char string, and whitespace-padded hash all resolve to `commit == nil`, `isDirty == false`, `shortCommit == nil`, `commitDisplay == "Unknown build"`, `commitAccessibilityLabel == "Unknown build"`, and `commitURL == nil`.
- `dirtyFlagWithoutValidCommit`: `infoDictionary` with `TaiyakuGitDirty: true` and missing/invalid `TaiyakuGitCommit` produces `isDirty == false` and `commitDisplay == "Unknown build"`.
- `infoDictionaryParsingAndDefaults`: reads `CFBundleShortVersionString`, `CFBundleVersion`, `TaiyakuGitCommit`, `TaiyakuGitDirty` (both `Bool` and `"true"`/`"1"` string/NSNumber representations), defaults version to `"0.1.0 (1)"`, and exposes `repositoryDisplayHostPath == "github.com/Davey-Hughes/taiyaku"`.

- [ ] **Step 2: Run SwiftPM test to verify failure**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter AppAboutTests`
Expected: FAIL to compile (`cannot find 'AppBuildInfo' in scope`).

- [ ] **Step 3: Implement `AppBuildInfo` in `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppBuildInfo.swift`**

Implement `AppBuildInfo` matching the exact public interface above. Keep it free of UIKit imports so it compiles cleanly on macOS and iOS. Validate `validFullHash` strictly: `raw.utf8.count == 40` and every byte is ASCII `0-9` or `a-f`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter AppAboutTests`
Expected: PASS (all `AppBuildInfo` tests green).

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppBuildInfo.swift clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppAboutTests.swift
git commit -m "Add AppBuildInfo model for iOS version and git commit display"
```

---

### Task 2: Bundled Licence Resources, `LicensedWork` Catalog, & `LicencesView`

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/Resources/Licences/taiyaku-LICENSE.txt`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/Resources/Licences/GRDB-LICENSE.txt`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/Resources/Licences/ZIPFoundation-LICENSE.txt`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/Resources/Licences/ShipporiMinchoB1-OFL.txt`
- Modify: `clients/ios/Packages/TaiyakuKit/Package.swift:103-115`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LicencesView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppAboutTests.swift`

**Interfaces:**
- Consumes: `Foundation` (`Bundle.module`), `SwiftUI` (under `#if canImport(UIKit)`)
- Produces:
  - `public struct LicensedWork: Identifiable, Sendable, Equatable, Hashable`
    - `public let id: String` (`"taiyaku"`, `"grdb-swift"`, `"zipfoundation"`, `"shippori-mincho-b1"`)
    - `public let name: String` (`"taiyaku"`, `"GRDB.swift"`, `"ZIPFoundation"`, `"Shippori Mincho B1"`)
    - `public let spdxID: String` (`"GPL-3.0-or-later"`, `"MIT"`, `"MIT"`, `"OFL-1.1"`)
    - `public let terms: String` (concise one-sentence summary of what the work does in iOS and its license)
    - `public let resourceName: String` (filename stem without `.txt`)
    - `public static let all: [LicensedWork]` (ordered: `taiyaku`, `GRDB.swift`, `ZIPFoundation`, `Shippori Mincho B1`)
    - `public static var summaryLabel: String` (`"GPL-3.0-or-later & 3 others"`)
    - `public func loadText(from bundle: Bundle = .module) -> String?`
  - `#if canImport(UIKit)`
    - `public struct LicencesView: View` (`public init(works: [LicensedWork] = LicensedWork.all)`)
    - `public struct LicenceDetailView: View` (`public init(work: LicensedWork, bundle: Bundle = .module)`)

- [ ] **Step 1: Add verbatim license text files and declare resources in `Package.swift`**

Copy verbatim (byte-for-byte, no edits):
1. `LICENSE` → `clients/ios/Packages/TaiyakuKit/Sources/AppUI/Resources/Licences/taiyaku-LICENSE.txt`
2. `clients/ios/Packages/TaiyakuKit/.build/checkouts/GRDB.swift/LICENSE` → `clients/ios/Packages/TaiyakuKit/Sources/AppUI/Resources/Licences/GRDB-LICENSE.txt`
3. `clients/ios/Packages/TaiyakuKit/.build/checkouts/ZIPFoundation/LICENSE` → `clients/ios/Packages/TaiyakuKit/Sources/AppUI/Resources/Licences/ZIPFoundation-LICENSE.txt`
4. `web/node_modules/@fontsource/shippori-mincho-b1/LICENSE` → `clients/ios/Packages/TaiyakuKit/Sources/AppUI/Resources/Licences/ShipporiMinchoB1-OFL.txt`

In `clients/ios/Packages/TaiyakuKit/Package.swift`, add `resources: [.copy("Resources/Licences")]` to the `AppUI` target.

- [ ] **Step 2: Write failing `LicensedWork` tests in `AppAboutTests.swift`**

Add `@Suite("LicensedWork")` tests verifying:
- `catalogOrderAndMetadata`: `LicensedWork.all` has exactly 4 items with IDs `["taiyaku", "grdb-swift", "zipfoundation", "shippori-mincho-b1"]`, SPDX IDs `["GPL-3.0-or-later", "MIT", "MIT", "OFL-1.1"]`, non-empty `terms`, and `LicensedWork.summaryLabel == "GPL-3.0-or-later & 3 others"`.
- `allBundledTextsLoad`: every work in `LicensedWork.all` returns a non-empty string from `loadText()` containing its expected header (`"GNU GENERAL PUBLIC LICENSE"`, `"Gwendal Roué"`, `"Thomas Zoechling"`, `"SIL OPEN FONT LICENSE Version 1.1"`).
- `missingResourceReturnsNil`: a `LicensedWork` with `resourceName: "does-not-exist"` returns `nil` from `loadText()` without crashing.
- `taiyakuLicenseMatchesRepoRoot`: locate repo root from `#filePath` (`../../../../../..`), read `LICENSE`, and `#expect(taiyakuText == repoLicense)` byte-for-byte so bundled `taiyaku-LICENSE.txt` cannot drift from root `LICENSE`. Also, if `.build/checkouts/GRDB.swift/LICENSE` or `.build/checkouts/ZIPFoundation/LICENSE` exists on disk, assert byte-for-byte equality with the bundled copy.

- [ ] **Step 3: Run SwiftPM test to verify failure**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter AppAboutTests`
Expected: FAIL to compile (`cannot find 'LicensedWork' in scope`).

- [ ] **Step 4: Implement `LicensedWork`, `LicencesView`, and `LicenceDetailView` in `LicencesView.swift`**

Create `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LicencesView.swift`:
- Implement `LicensedWork` outside `#if canImport(UIKit)` with `loadText(from:)` looking up `bundle.url(forResource: resourceName, withExtension: "txt", subdirectory: "Licences")` (falling back to `subdirectory: nil` for safety) and reading UTF-8.
- Exact `terms` copy:
  - `taiyaku`: `"taiyaku is licensed under the GNU General Public License, version 3 or any later version (GPL-3.0-or-later)."`
  - `GRDB.swift`: `"The SQLite toolkit used for local catalog, download, and reading progress storage, licensed under the MIT License (MIT)."`
  - `ZIPFoundation`: `"The ZIP archive library used to read CBZ comics and EPUB books, licensed under the MIT License (MIT)."`
  - `Shippori Mincho B1`: `"The typeface from which the 対訳 kanji glyphs in the Taiyaku app icons are set, licensed under the SIL Open Font License, version 1.1 (OFL-1.1)."`
- Under `#if canImport(UIKit)`:
  - `LicencesView`: `List` with a section listing `works`; each `NavigationLink` shows `work.name` (`.body`) + `work.spdxID` (`.caption`, `.secondary`) on top and `work.terms` (`.footnote`, `.secondary`, `lineLimit(2)`) underneath, navigating to `LicenceDetailView(work: work)`. `.navigationTitle("Licences")`, `.navigationBarTitleDisplayMode(.inline)`.
  - `LicenceDetailView`: `ScrollView` with `VStack(alignment: .leading, spacing: 16)` showing a summary header (`work.terms` + SPDX caption) and the full verbatim text in `.font(.system(.caption, design: .monospaced))` with `.textSelection(.enabled)` and `.frame(maxWidth: .infinity, alignment: .leading)` inside a padded container; if `loadText(from: bundle)` is `nil`, show `"The licence text could not be loaded."`. `.navigationTitle(work.name)`, `.navigationBarTitleDisplayMode(.inline)`.

- [ ] **Step 5: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter AppAboutTests`
Expected: PASS (all `AppBuildInfo` and `LicensedWork` tests green).

- [ ] **Step 6: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Package.swift clients/ios/Packages/TaiyakuKit/Sources/AppUI/Resources/Licences clients/ios/Packages/TaiyakuKit/Sources/AppUI/LicencesView.swift clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppAboutTests.swift
git commit -m "Bundle iOS licence texts and add LicencesView drill-down"
```

---

### Task 3: Expand `SettingsView` `About` Section

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SettingsView.swift:1-212`

**Interfaces:**
- Consumes: `AppBuildInfo` (Task 1), `LicencesView` & `LicensedWork.summaryLabel` (Task 2)
- Produces: `SettingsView(buildInfo: AppBuildInfo = .main)` (default argument keeps `SettingsView()` call sites source-compatible)

- [ ] **Step 1: Update `SettingsView` in `SettingsView.swift`**

- Add `private let buildInfo: AppBuildInfo` and update `public init(buildInfo: AppBuildInfo = .main)`.
- Replace `appVersionDisplay` with `buildInfo.versionDisplay`.
- Replace `Section("About")` (`SettingsView.swift:170-186`) with 5 rows in this order:
  1. **Version:** `LabeledContent("Version", value: buildInfo.versionDisplay)` with `.monospacedDigit()`.
  2. **Commit:**
     - When `let commitURL = buildInfo.commitURL`: `Link(destination: commitURL)` containing an `HStack` with `Text("Commit").foregroundStyle(.primary)`, `Spacer()`, `Text(buildInfo.commitDisplay).foregroundStyle(.secondary).monospaced().lineLimit(1).minimumScaleFactor(0.8)`, and `Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)`. Add `.accessibilityLabel("Commit, \(buildInfo.commitAccessibilityLabel)")`.
     - Otherwise: `LabeledContent("Commit", value: buildInfo.commitDisplay)` with `.accessibilityLabel("Commit, \(buildInfo.commitAccessibilityLabel)")`.
  3. **Source:** `Link(destination: buildInfo.repositoryURL)` containing an `HStack` with `Text("Source").foregroundStyle(.primary)`, `Spacer()`, `Text(buildInfo.repositoryDisplayHostPath).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)`, and `Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)`.
  4. **Sources Connected:** `LabeledContent("Sources Connected", value: "\(environment.sources.count)")` with `.monospacedDigit()`.
  5. **Licences:** `NavigationLink { LicencesView() } label: { LabeledContent("Licences", value: LicensedWork.summaryLabel) }`.

- [ ] **Step 2: Run full SwiftPM test suite**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit`
Expected: PASS (all existing + new `TaiyakuKit` tests green).

- [ ] **Step 3: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/SettingsView.swift
git commit -m "Expand iOS Settings About section with commit, source, and licences"
```

---

### Task 4: Xcode Build-Phase Commit Injection & Simulator Verification

**Files:**
- Create: `clients/ios/scripts/inject-build-info.sh`
- Modify: `clients/ios/project.yml:19-48`
- Modify: `clients/ios/README.md`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppAboutTests.swift`

**Interfaces:**
- Consumes: `TAIYAKU_COMMIT` env var (optional), git repo at repo root, target `Info.plist` (`--plist <path>` or `${TARGET_BUILD_DIR}/${INFOPLIST_PATH}`)
- Produces: Executable `clients/ios/scripts/inject-build-info.sh` writing `TaiyakuGitCommit` (string) and `TaiyakuGitDirty` (bool) into the target `Info.plist`

- [ ] **Step 1: Write failing shell-script tests in `AppAboutTests.swift`**

Add `@Suite("InjectBuildInfoScript")` tests invoking `clients/ios/scripts/inject-build-info.sh` via `Foundation.Process` against a temporary `Info.plist` and temporary git repo / non-git directory:
- `explicitTaiyakuCommitEnv`: setting `TAIYAKU_COMMIT` to a valid 40-char lowercase hex hash writes `TaiyakuGitCommit == hash` and `TaiyakuGitDirty == false` even in a dirty temp git repo.
- `cleanGitRepo`: unsetting `TAIYAKU_COMMIT` in a clean temp git repo writes `TaiyakuGitCommit == HEAD` and `TaiyakuGitDirty == false`.
- `dirtyGitRepo`: modifying a tracked file in the temp git repo writes `TaiyakuGitCommit == HEAD` and `TaiyakuGitDirty == true` (untracked files alone keep `TaiyakuGitDirty == false`).
- `clearsStaleKeysInNonGitDirectory`: pre-populating a temp plist with stale `TaiyakuGitCommit` and `TaiyakuGitDirty = true`, then running the script with `--repo <non-git-temp-dir>` and unset `TAIYAKU_COMMIT`, deletes both keys so `AppBuildInfo(infoDictionary:)` reports `Unknown build`.

- [ ] **Step 2: Run test to verify failure**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter InjectBuildInfoScript`
Expected: FAIL (`inject-build-info.sh` does not exist yet).

- [ ] **Step 3: Implement `clients/ios/scripts/inject-build-info.sh` and wire `clients/ios/project.yml`**

Create executable `clients/ios/scripts/inject-build-info.sh` (`chmod +x`):
- Accepts optional `--plist <path>` (default `${TARGET_BUILD_DIR}/${INFOPLIST_PATH}`) and `--repo <dir>` (default repo root two levels above `clients/ios/scripts`).
- Always deletes existing `TaiyakuGitCommit` and `TaiyakuGitDirty` keys first (`/usr/libexec/PlistBuddy -c "Delete :..." "$PLIST" 2>/dev/null || true`).
- Validates a 40-char lowercase hex regex (`^[0-9a-f]{40}$`):
  1. If `TAIYAKU_COMMIT` matches, sets `TaiyakuGitCommit` to it and `TaiyakuGitDirty` to `false`.
  2. Else if `git -C "$REPO_DIR" rev-parse HEAD` succeeds and matches, sets `TaiyakuGitCommit` to HEAD and `TaiyakuGitDirty` to `true` iff `git -C "$REPO_DIR" status --porcelain --untracked-files=no` is non-empty (else `false`).
  3. Else leaves both keys absent.
- Exits cleanly with 0 if the target plist exists and updates succeed.

Update `clients/ios/project.yml`:
- Add `ENABLE_USER_SCRIPT_SANDBOXING: "NO"` under `targets.Taiyaku.settings.base` so the build-phase script can query git (including in linked worktrees).
- Add `postBuildScripts` under `targets.Taiyaku`:
  ```yaml
    postBuildScripts:
      - name: Inject Build Commit Metadata
        script: ./scripts/inject-build-info.sh
        basedOnDependencyAnalysis: false
  ```

Update `clients/ios/README.md`:
- Add one short note under **Xcode Project Generation** or **Simulator Builds** mentioning that Xcode builds embed the current git commit (or `TAIYAKU_COMMIT`) into the built `Info.plist` for Settings → About.

- [ ] **Step 4: Run script tests & full SwiftPM test suite**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit`
Expected: PASS (all suites including `AppAboutTests` and `InjectBuildInfoScript` green).

- [ ] **Step 5: Regenerate Xcode project and verify iOS Simulator build + injected plist**

Run:
```bash
xcodegen generate --spec clients/ios/project.yml
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
```
Then inspect the built app's `Info.plist` in DerivedData (via `xcodebuild -showBuildSettings` → `TARGET_BUILD_DIR`/`INFOPLIST_PATH` + `PlistBuddy -c "Print :TaiyakuGitCommit"`) to verify `TaiyakuGitCommit` is a valid 40-char hash and `git status` shows no dirty tracked files from building.

- [ ] **Step 6: Commit**

```bash
git add clients/ios/scripts/inject-build-info.sh clients/ios/project.yml clients/ios/README.md clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppAboutTests.swift
git commit -m "Inject git build commit into iOS app Info.plist during Xcode builds"
```
