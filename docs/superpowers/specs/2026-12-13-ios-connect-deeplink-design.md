# Taiyaku iOS `taiyaku://connect` Deep-Linking Design

Date: 2026-12-13
Status: Approved by user
Location: `clients/ios/` (zero Rust server or `web/` changes)

---

## 1. Intent and Why

PR #417 shipped QR code generation in `taiyaku web` (`taiyaku://connect?url=<encoded-origin>&key=<tyk_...>`) and an in-app QR scanner inside **Add/Edit Taiyaku Server**. Registering the `taiyaku` URL scheme lets users point the stock iOS Camera app directly at the QR code (or tap a connect link) and jump straight into Taiyaku with their server URL and API key prefilled and connection-tested.

---

## 2. Goals, Non-Goals, and Anti-Goals

### Goals
- **URL scheme registration:** Register `taiyaku` under `CFBundleURLTypes` in `clients/ios/App/Info.plist` (`CFBundleTypeRole: Viewer`, `CFBundleURLName: dev.taiyaku.connect`).
- **App-level URL intake:** Handle `.onOpenURL` in `TaiyakuApp` → `AppDependencies.handleIncomingURL(_:)` → `AppEnvironment.handleIncomingURL(_:)`, queueing a cold-launch URL in `AppDependencies` if storage initialization has not yet succeeded.
- **Strict parsing & error reporting:** Gate on the `taiyaku` scheme (silently ignoring non-`taiyaku` URLs) and parse with existing `TaiyakuConnectPayload.parse(_:)`. Malformed `taiyaku://` URLs display a clear error via `AppEnvironment.lastErrorMessage`.
- **Review before save (security boundary):** Never auto-save credentials or overwrite sources on URL arrival. Switch to `.sources`, dismiss any open reader session safely (deferring sheet presentation until the `fullScreenCover` finishes dismissing), and present `SourceEditorSheet` directly from `RootNavigationView` with fields prefilled and Test Connection running automatically.
- **Smart existing-server matching:** Match configured `.taiyaku` sources by normalized server URL (lowercase scheme and host, default port `80`/`443` stripped, trailing slashes stripped). If matched, open **Edit** for that source (preserving its name and rotating its API key on Save); otherwise open **Add Taiyaku Server** without touching any saved manual `SourceEditorDraft`.

### Non-Goals
- **No Rust server or `web/` changes:** `web/src/qr.ts` already encodes `taiyaku://connect?url=<encoded-origin>&key=<tyk_...>`.
- **No Universal Links / Associated Domains:** Requires a paid Apple Developer account.
- **No other deep-link routes:** Only `taiyaku://connect` is handled in this PR.

### Anti-Goals
- Auto-saving or modifying Keychain credentials from a custom URL scheme without explicit user confirmation via **Save**.
- Dropping cold-launch links or colliding with UIKit presentation while `ReaderPresentationView` (`fullScreenCover`) is dismissing.
- Matching an `.opds` source that happens to share an origin, or clobbering an unsaved manual Add-Taiyaku draft when cancelling a deep-link sheet.

---

## 3. Constraints

- **Platform floor:** iOS 17.0+, universal iPhone + iPad, Swift 6 strict concurrency, zero new dependencies, zero paid-team entitlements.
- **Verification:** `swift test --package-path clients/ios/Packages/TaiyakuKit` passes with 0 warnings; `xcodegen generate --spec clients/ios/project.yml` and iPhone/iPad Simulator `xcodebuild` succeed with 0 Swift warnings.

---

## 4. Approaches Considered

### Approach A: Root-Level `.onOpenURL` + `RootNavigationView` Sheet Presentation + Normalized Server Match (Selected)
- `TaiyakuApp` forwards `.onOpenURL` through `AppDependencies` to `AppEnvironment.handleIncomingURL(_:)`.
- `AppEnvironment` validates the URL, matches any existing `.taiyaku` source by normalized URL, and publishes `PendingConnectRequest` (deferring while `activeReaderSession != nil` until `fullScreenCover` `onDismiss`).
- `RootNavigationView` presents `SourceEditorSheet` directly, with `persistsDraft: false` and auto-running Test Connection on appear.
- **Why selected:** Works identically on cold launch, warm foreground, any active tab, or while reading; avoids UIKit fullScreenCover/sheet presentation collisions; and prevents duplicate servers when rotating API keys.

### Approach B: Auto-Save Source Immediately on Incoming URL (Rejected)
- Any webpage or third-party app on iOS can invoke a custom URL scheme, so auto-saving or replacing stored credentials without user review is a credential/server-hijack risk.

### Approach C: Route Incoming URL into `SourcesView` Local `@State` (Rejected)
- Cold-launch links arrive before the Sources tab has mounted, causing missed presentations and coupling tab-view lifecycle to URL delivery.

---

## 5. Decisions Made vs. Left to the Builder

### Decided
- Register `taiyaku` URL scheme in `clients/ios/App/Info.plist`.
- Never auto-save; always present `SourceEditorSheet` prefilled with automatic Test Connection.
- Match existing `.taiyaku` source by normalized server URL → Edit mode; otherwise Add mode without clobbering manual drafts.
- Defer sheet presentation until `activeReaderSession` finishes dismissing when a link arrives mid-reading.

### Left to the builder
- Exact internal type names (`PendingConnectRequest`, `SourceEditorInitialState`) and helper placement in `AppUI`.
- Unit test fixtures covering URL normalization, reader-dismiss deferral, draft isolation, and malformed links.
