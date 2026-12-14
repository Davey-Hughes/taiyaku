# Taiyaku iOS `taiyaku://connect` Deep-Linking Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Register the `taiyaku://` URL scheme in the iOS app and route incoming `taiyaku://connect?url=...&key=tyk_...` links into a prefilled, auto-tested `SourceEditorSheet` (Edit if matching an existing Taiyaku server, Add otherwise) without ever auto-saving.

**Architecture:** `TaiyakuApp` forwards `.onOpenURL` through `AppDependencies` (queuing if storage startup hasn't completed) to `AppEnvironment.handleIncomingURL(_:)`. `AppEnvironment` strictly validates the `taiyaku` scheme via `TaiyakuConnectPayload.parse(_:)`, matches existing `.taiyaku` sources by normalized server URL, and exposes `pendingConnectRequest` (deferring until `activeReaderSession` dismisses if a reader is open). `RootNavigationView` presents `SourceEditorSheet` directly with `persistsDraft: false` and automatic connection testing.

**Tech Stack:** Swift 6.0, SwiftUI, SwiftPM (`TaiyakuKit`), Swift Testing (`Testing`), XcodeGen (`project.yml`).

**Spec:** `docs/superpowers/specs/2026-12-13-ios-connect-deeplink-design.md`

## Global Constraints

- Platform floor: iOS 17.0+, universal iPhone + iPad, Swift 6.0 strict concurrency.
- Zero new dependencies and zero paid-team entitlements.
- Zero Rust server (`crates/`) or `web/` changes.
- `swift test --package-path clients/ios/Packages/TaiyakuKit` must pass with 0 failures and 0 Swift warnings.
- `xcodegen generate --spec clients/ios/project.yml` + iPhone 17 Pro and iPad Pro 13-inch (M5) Simulator `xcodebuild` must succeed with 0 Swift warnings.

## Review Focus

1. **Normalized URL equivalence for existing-server match:** `HTTPS://TAIYAKU.EXAMPLE.COM:443/` and `http://lan.local:80/` match stored `https://taiyaku.example.com` and `http://lan.local` `.taiyaku` sources, whereas a non-default port (`:8080`), different subpath (`/manga`), or an `.opds` source on the same origin does not match.
2. **Non-`taiyaku` scheme vs. malformed `taiyaku://` URL:** non-`taiyaku` URLs return `false` silently without setting `lastErrorMessage` or `pendingConnectRequest`; malformed `taiyaku://` URLs (unknown host, missing/invalid `url`, missing/invalid `key`) return `true` (handled), set `lastErrorMessage`, leave `pendingConnectRequest == nil`, and never modify sources or credentials.
3. **Link arriving while reader `fullScreenCover` is open:** `handleIncomingURL(_:)` switches `selectedTab = .sources`, closes `activeReaderSession = nil`, and stores the request in `deferredConnectRequest` (keeping `pendingConnectRequest == nil`) until `presentDeferredConnectRequestIfNeeded()` promotes it on `fullScreenCover` `onDismiss`.
4. **No auto-save and no draft clobbering:** a valid `taiyaku://connect?...` deep link never writes to `CatalogStore` or `CredentialProvider` before the user taps Save, and never overwrites an existing manual `sourceEditorDraft(for: .taiyaku)`.
5. **Back-to-back deep links while a sheet is open:** a second valid `taiyaku://connect?...` URL replaces `pendingConnectRequest` with a new `id` and updated payload/target so `SourceEditorSheet` (keyed by `.id(request.id)`) reinitializes and tests the new server cleanly.

---

### Task 1: Incoming URL Routing and Normalized Server Matching in `AppEnvironment`

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift`

**Interfaces:**
- Consumes: `TaiyakuConnectPayload.parse(_:)` (`TaiyakuAPI`), `SourceEditorDraft.applyingConnectPayload(_:)`, `AppEnvironment.sources`, `AppEnvironment.selectedTab`, `AppEnvironment.activeReaderSession`, `AppEnvironment.lastErrorMessage`.
- Produces:
  - `public struct PendingConnectRequest: Identifiable, Sendable, Equatable` with properties `id: UUID`, `payload: TaiyakuConnectPayload`, `existingSource: Source?`, `draft: SourceEditorDraft`.
  - `AppEnvironment.pendingConnectRequest: PendingConnectRequest?` (read/write observable property for `.sheet(item:)`).
  - `AppEnvironment.deferredConnectRequest: PendingConnectRequest?` (`public private(set)` observable property).
  - `AppEnvironment.normalizedServerURLKey(_ url: URL) -> String?` (`public static`).
  - `AppEnvironment.matchingTaiyakuSource(for serverURL: URL) -> Source?` (`public`).
  - `@discardableResult public func handleIncomingURL(_ url: URL) -> Bool`.
  - `public func presentDeferredConnectRequestIfNeeded()`.

- [ ] **Step 1: Write failing tests in `AppUITests.swift`**

Add unit tests covering all five Review Focus scenarios:
1. `testHandleIncomingConnectURLPreparesAddWithoutAutoSavingOrClobberingDraft`:
   - Seed an unsaved manual draft in `env.saveSourceEditorDraft(..., for: .taiyaku)`.
   - Call `env.handleIncomingURL(URL(string: "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_deep_01")!)`.
   - Assert returns `true`, `env.selectedTab == .sources`, `env.sources.isEmpty`, `creds.savedEntries.isEmpty`, `env.lastErrorMessage == nil`, `env.sourceEditorDraft(for: .taiyaku)` is unchanged.
   - Assert `pendingConnectRequest` has `existingSource == nil`, `payload.apiKey == "tyk_deep_01"`, `payload.serverURL?.absoluteString == "https://taiyaku.example.com"`, `draft.name == "taiyaku.example.com"`, `draft.urlText == "https://taiyaku.example.com"`, `draft.authMode == .apiKey`, `draft.apiKey == "tyk_deep_01"`.
2. `testHandleIncomingConnectURLMatchesExistingTaiyakuSourceByNormalizedURL`:
   - Save an `.opds` source at `https://taiyaku.example.com`, a `.taiyaku` source at `https://taiyaku.example.com:8080`, a `.taiyaku` source at `https://taiyaku.example.com/sub`, and a `.taiyaku` source `"Home Server"` at `https://taiyaku.example.com/`.
   - Call `env.handleIncomingURL(URL(string: "taiyaku://connect?url=HTTPS%3A%2F%2FTAIYAKU.EXAMPLE.COM%3A443%2F&key=tyk_rotate_02")!)`.
   - Assert `pendingConnectRequest?.existingSource?.id == homeSource.id`, `pendingConnectRequest?.draft.name == "Home Server"`, `pendingConnectRequest?.payload.apiKey == "tyk_rotate_02"`, and stored credentials still hold the old key (no auto-save).
   - Verify `http://lan.local:80/` matches `http://lan.local`, and `https://taiyaku.example.com:8080` does not match `https://taiyaku.example.com`.
3. `testHandleIncomingURLIgnoresNonTaiyakuSchemeAndReportsMalformedTaiyakuURLs`:
   - Call `env.handleIncomingURL(URL(string: "https://taiyaku.example.com")!)` → returns `false`, `pendingConnectRequest == nil`, `lastErrorMessage == nil`.
   - For each malformed URL (`taiyaku://unknown`, `taiyaku://connect?key=tyk_abc`, `taiyaku://connect?url=ftp%3A%2F%2Fexample.com&key=tyk_abc`, `taiyaku://connect?url=https%3A%2F%2Fexample.com&key=bad`): call `env.handleIncomingURL(url)` → returns `true`, `pendingConnectRequest == nil`, `lastErrorMessage != nil`.
4. `testHandleIncomingConnectURLDefersPresentationWhileReaderIsOpen`:
   - Set `env.activeReaderSession` to a minimal `ReaderSession`, `env.selectedTab = .library`.
   - Call `env.handleIncomingURL(validURL)` → returns `true`, `env.selectedTab == .sources`, `env.activeReaderSession == nil`, `env.pendingConnectRequest == nil`, `env.deferredConnectRequest != nil`.
   - Call `env.presentDeferredConnectRequestIfNeeded()` → `env.deferredConnectRequest == nil`, `env.pendingConnectRequest?.payload.apiKey == "tyk_reader_01"`.
5. `testBackToBackIncomingConnectURLsReplaceRequestWithDistinctID`:
   - Call `env.handleIncomingURL(url1)` then `env.handleIncomingURL(url2)`.
   - Assert `second.id != first.id`, `second.payload.apiKey == "tyk_second"`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter AppUITests`
Expected: FAIL to compile (`PendingConnectRequest` / `handleIncomingURL` / `presentDeferredConnectRequestIfNeeded` undefined).

- [ ] **Step 3: Implement `PendingConnectRequest` and `AppEnvironment` deep-link routing in `AppRouter.swift`**

Add:
- `PendingConnectRequest` struct (`Identifiable`, `Sendable`, `Equatable`).
- `pendingConnectRequest` and `deferredConnectRequest` properties on `AppEnvironment`.
- `normalizedServerURLKey(_ url: URL) -> String?`: lowercases scheme and host, drops default port (`80` for `http`, `443` for `https`), strips trailing slashes from `percentEncodedPath` (empty root path), and formats `"\(scheme)://\(host)\(portSuffix)\(path)\(querySuffix)"`.
- `matchingTaiyakuSource(for serverURL: URL) -> Source?`: finds the first source with `kind == .taiyaku` whose `baseURL` has the same `normalizedServerURLKey`.
- `handleIncomingURL(_ url: URL) -> Bool`:
  - Returns `false` if `url.scheme?.lowercased() != "taiyaku"`.
  - Parses `url.absoluteString` with `TaiyakuConnectPayload.parse(_:)` and verifies `payload.serverURL != nil`. On error, sets `lastErrorMessage = error.localizedDescription` and returns `true`.
  - Matches existing `.taiyaku` source; builds `draft` (for matched source: preserves `existing.name`, sets `urlText` to `existing.baseURL?.absoluteString ?? serverURL.absoluteString`, `authMode = .apiKey`, `apiKey = payload.apiKey`; for new source: `SourceEditorDraft.empty(for: .taiyaku).applyingConnectPayload(payload)`).
  - Sets `selectedTab = .sources`.
  - If `activeReaderSession != nil`, stores request in `deferredConnectRequest` and sets `activeReaderSession = nil`; else sets `deferredConnectRequest = nil` and `pendingConnectRequest = request`.
  - Returns `true`.
- `presentDeferredConnectRequestIfNeeded()`: if `activeReaderSession == nil`, moves `deferredConnectRequest` into `pendingConnectRequest` and clears `deferredConnectRequest`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter AppUITests`
Expected: PASS (0 failures, 0 warnings).

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift
git commit -m "Add taiyaku://connect incoming URL routing and server matching"
```

---

### Task 2: `SourceEditorSheet` Deep-Link Presentation and Initial State Wiring

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SourcesView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift`

**Interfaces:**
- Consumes: `PendingConnectRequest`, `AppEnvironment.pendingConnectRequest`, `AppEnvironment.presentDeferredConnectRequestIfNeeded()` (from Task 1).
- Produces:
  - `public struct SourceEditorInitialState: Sendable, Equatable` (outside `#if canImport(UIKit)` so macOS `swift test` covers it) with `name`, `urlText`, `authMode`, `apiKey`, `username`, `password`, `deviceKeyName`, `shouldPrefillExistingCredentials`, `shouldAutoTestOnAppear`, resolved via `SourceEditorInitialState.resolve(kind:existingSource:initialDraft:incomingConnectPayload:)`.
  - Internal `SourceEditorSheet` init accepting `kind: SourceKind`, `existingSource: Source?`, `initialDraft: SourceEditorDraft?`, `incomingConnectPayload: TaiyakuConnectPayload? = nil`, `persistsDraft: Bool = true`.
  - `RootNavigationView` `.fullScreenCover(item:onDismiss:)` calling `environment.presentDeferredConnectRequestIfNeeded()` and `.sheet(item: $environment.pendingConnectRequest)` presenting `SourceEditorSheet(...).id(request.id)`.

- [ ] **Step 1: Write failing tests for `SourceEditorInitialState.resolve(...)` in `AppUITests.swift`**

Add unit tests pinning:
1. Edit existing Taiyaku source with `incomingConnectPayload`: preserves `existingSource.name`, forces `authMode == .apiKey`, sets `apiKey == payload.apiKey`, sets `shouldPrefillExistingCredentials == false` (so `onAppear` does NOT overwrite `authMode` with `.none`/`.basic` from old stored credentials), and sets `shouldAutoTestOnAppear == true`.
2. Add new Taiyaku source with `incomingConnectPayload`: derives `name` from `serverURL.host`, sets `urlText`, `authMode == .apiKey`, `apiKey == payload.apiKey`, `shouldPrefillExistingCredentials == false`, `shouldAutoTestOnAppear == true`.
3. Normal Edit / Add without `incomingConnectPayload`: preserves existing behavior (`shouldPrefillExistingCredentials == (existingSource != nil)`, `shouldAutoTestOnAppear == false`).

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter AppUITests`
Expected: FAIL to compile (`SourceEditorInitialState` undefined).

- [ ] **Step 3: Implement `SourceEditorInitialState`, update `SourceEditorSheet`, and wire `RootNavigationView`**

- Add `SourceEditorInitialState` in `AppRouter.swift` (outside `#if canImport(UIKit)` alongside `SourceEditorDraft`).
- In `SourcesView.swift`:
  - Change `private struct SourceEditorSheet` to `struct SourceEditorSheet` (internal).
  - Add `let persistsDraft: Bool` (default `true`) and `@State private var shouldPrefillExistingCredentials: Bool` / `@State private var shouldAutoTestOnAppear: Bool` initialized via `SourceEditorInitialState.resolve(...)`.
  - In `onAppear`: only run `prefillExistingCredentialsIfPresent()` when `shouldPrefillExistingCredentials` is `true`; if `shouldAutoTestOnAppear` is `true`, clear `shouldAutoTestOnAppear = false` and call `startConnectionTest()`.
  - Guard `persistDraftIfNeeded()`, `clearForm()`'s `clearSourceEditorDraft`, and `save()`'s `clearSourceEditorDraft` with `if persistsDraft` so deep-link Add sheets never touch the user's saved manual draft.
- In `AppRouter.swift` (`RootNavigationView`):
  - Add `onDismiss: { environment.presentDeferredConnectRequestIfNeeded() }` to `.fullScreenCover(item: $environment.activeReaderSession)`.
  - Add `.sheet(item: $environment.pendingConnectRequest) { request in SourceEditorSheet(kind: .taiyaku, existingSource: request.existingSource, initialDraft: request.draft, incomingConnectPayload: request.payload, persistsDraft: false).id(request.id).environment(environment) }`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter AppUITests`
Expected: PASS (0 failures, 0 warnings).

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift clients/ios/Packages/TaiyakuKit/Sources/AppUI/SourcesView.swift clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift
git commit -m "Present SourceEditorSheet for incoming taiyaku://connect links"
```

---

### Task 3: Register `taiyaku` URL Scheme in `Info.plist` and Wire `.onOpenURL` in App Shell

**Files:**
- Modify: `clients/ios/App/Info.plist`
- Modify: `clients/ios/App/AppDependencies.swift`
- Modify: `clients/ios/App/TaiyakuApp.swift`

**Interfaces:**
- Consumes: `AppEnvironment.handleIncomingURL(_:)` (from Task 1).
- Produces:
  - `CFBundleURLTypes` entry for `taiyaku` in `clients/ios/App/Info.plist`.
  - `AppDependencies.handleIncomingURL(_ url: URL)` with cold-launch queuing (`pendingIncomingURL`) replayed at the end of `initializeEnvironment()`.
  - `.onOpenURL` modifier in `TaiyakuApp`.

- [ ] **Step 1: Register `CFBundleURLTypes` in `clients/ios/App/Info.plist`**

Add `CFBundleURLTypes` array containing one dictionary:
- `CFBundleTypeRole`: `Viewer`
- `CFBundleURLName`: `dev.taiyaku.connect`
- `CFBundleURLSchemes`: `[taiyaku]`

- [ ] **Step 2: Wire `handleIncomingURL(_:)` in `AppDependencies.swift` and `.onOpenURL` in `TaiyakuApp.swift`**

- In `AppDependencies.swift`: add `@ObservationIgnored private var pendingIncomingURL: URL?`, add `func handleIncomingURL(_ url: URL)` (forwards to `environment.handleIncomingURL(url)` if initialized, otherwise saves `pendingIncomingURL = url`), and replay `pendingIncomingURL` right after `self.environment = AppEnvironment(...)` succeeds in `initializeEnvironment()`.
- In `TaiyakuApp.swift`: attach `.onOpenURL { url in dependencies.handleIncomingURL(url) }` on the root `Group` inside `WindowGroup`.

- [ ] **Step 3: Run full verification suite**

Run:
1. `plutil -lint clients/ios/App/Info.plist` → `OK`
2. `swift test --package-path clients/ios/Packages/TaiyakuKit` → all suites pass, 0 failures, 0 warnings
3. `xcodegen generate --spec clients/ios/project.yml` → exits 0
4. `xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build` → `BUILD SUCCEEDED`, 0 Swift warnings
5. `xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' build` → `BUILD SUCCEEDED`, 0 Swift warnings

- [ ] **Step 4: Commit**

```bash
git add clients/ios/App/Info.plist clients/ios/App/AppDependencies.swift clients/ios/App/TaiyakuApp.swift
git commit -m "Register taiyaku URL scheme and wire onOpenURL in iOS app"
```
