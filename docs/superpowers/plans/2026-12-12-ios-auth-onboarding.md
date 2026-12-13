# Taiyaku iOS Auth & Onboarding Polish Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add end-to-end QR code API key onboarding (`web/` inline SVG QR + iOS `AVFoundation` scanner), automatic `tyk_` API key minting via `POST /api/keys` on Taiyaku password login, and iOS password manager autofill.

**Architecture:** `web/` encodes `taiyaku://connect?url=<origin>&key=<tyk_...>` client-side via `uqr` wrapped in `web/src/qr.ts` and renders an inline `<svg>` beside `secretBox` in `Account.tsx` using fixed high-contrast CSS tokens. On iOS, `TaiyakuAPI` adds `TaiyakuConnectPayload` parsing and `TaiyakuClient.mintAPIKey(name:)`, while `AppUI` adds an `AVFoundation` QR scanner sheet, Device Key Name + auto-mint save flow for Taiyaku Basic auth, and `.textContentType` autofill modifiers.

**Tech Stack:** TypeScript, React 19, `uqr`, Vitest, Biome (`web/`); Swift 6, SwiftUI, AVFoundation, Swift Testing, XcodeGen (`clients/ios/`).

**Spec:** `docs/superpowers/specs/2026-12-12-ios-auth-onboarding-design.md`

## Global Constraints

- Zero Rust server changes (`crates/` must remain untouched).
- Platform floor: iOS 17.0+, universal iPhone + iPad, zero paid-team entitlements (no `webcredentials` / Associated Domains).
- All CSS colors in `web/src/` must be declared in `web/src/styles/tokens.css` (`colourLiterals.test.ts` enforces zero literals elsewhere).
- `web/` must pass `pnpm -C web run lint`, `pnpm -C web run typecheck`, `pnpm -C web run test:coverage`, and `node scripts/coverage-floor.mjs` (~91% per-file floor).
- `clients/ios/` must pass `swift test --package-path clients/ios/Packages/TaiyakuKit` (macOS, 0 warnings) and `xcodebuild` for iPhone 17 Pro + iPad Pro 13-inch (M5) simulators (0 Swift warnings).
- One-time `tyk_` secrets must never be persisted to `localStorage`, browser URLs, or logs; raw Taiyaku passwords must never be persisted to Keychain when auto-minting.

## Review Focus

1. **QR payload edge cases:** URLs with non-default ports (`http://100.64.0.1:8484`), subpath prefixes, trailing slashes, missing/invalid scheme (`javascript:`, `ftp:`), missing `key`, non-`tyk_` key, or bare `tyk_...` string with surrounding whitespace/newlines — `TaiyakuConnectPayload.parse(_:)` must accept valid http/https + `tyk_` payloads and bare `tyk_` strings, and reject everything else cleanly.
2. **Dark mode / reader panel QR scannability:** `.reader` forces `color-scheme: dark`; the QR SVG must render dark modules (`var(--qr-ink)`) on a bright quiet-zone background (`var(--qr-ground)`) in both `/account` and the reader Account panel without tripping `colourLiterals.test.ts`.
3. **Auto-mint failure isolation:** If `POST /api/keys` returns 401 (bad password), 400 (blank key name), 403 (using an API key instead of a password), or a network error, `SourceEditorSheet` must NOT save the source, must NOT store the raw password in Keychain, and must surface the error in `testStatus`.
4. **Edit-existing-source credential preservation:** Editing an existing Taiyaku source with `.apiKey` selected and empty key field must keep the saved `.apiKey`; switching to `.basic` with empty username/password must NOT attempt to mint a key; switching to `.basic` with username+password must mint a fresh `tyk_` key and replace the saved `.apiKey`.
5. **Camera permission denied / unavailable (e.g. Simulator or denied permission):** `QRScannerSheet` must check `AVCaptureDevice.authorizationStatus(for: .video)` and camera availability cleanly, presenting a non-crashing message with a link to Settings or manual entry fallback instead of a black frozen sheet.

---

## File Structure

- `web/package.json` & `web/pnpm-lock.yaml` — add `uqr` dependency.
- `web/src/qr.ts` (Create) — `connectUri(origin, secret)` and `qrSvgPaths(text)` returning `{ size, path }` via `uqr`.
- `web/src/styles/tokens.css` (Modify) — define `--qr-ground` and `--qr-ink` fixed contrast tokens.
- `web/src/styles/admin.css` & `web/src/styles/reader.css` (Modify) — layout/styling for `.secret-qr` in both page and panel placements.
- `web/src/Account.tsx` (Modify) — render inline `<svg>` QR code beside `secretBox` when `shown !== null`, using `props.catalogOrigin ?? window.location.origin`.
- `web/tests/qr.test.ts` (Create) & `web/tests/Account.test.tsx` (Modify) — unit + component tests pinning QR URI formatting, SVG rendering, quiet zone, and revocation/close clearing.
- `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuConnectPayload.swift` (Create) — pure-Swift `TaiyakuConnectPayload` parser for `taiyaku://connect?url=...&key=...` and bare `tyk_...`.
- `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift` (Modify) — add `mintAPIKey(name: String) async throws -> String` calling `POST /api/keys`.
- `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift` (Modify) — TDD tests for `TaiyakuConnectPayload.parse` and `TaiyakuClient.mintAPIKey`.
- `clients/ios/Packages/TaiyakuKit/Sources/AppUI/QRScannerSheet.swift` (Create) — `AVFoundation` QR scanner (`UIViewControllerRepresentable`) + SwiftUI permission/error wrapper sheet.
- `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift` (Modify) — add `mintTaiyakuAPIKey(baseURL:username:password:deviceName:)` on `AppEnvironment` + `deviceKeyName` field on `SourceEditorDraft`.
- `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SourcesView.swift` (Modify) — add **Scan QR Code** button (Taiyaku default), Device Key Name field + auto-mint on Basic save, and `.textContentType(.URL / .username / .password)` autofill.
- `clients/ios/App/Info.plist` (Modify) — add `NSCameraUsageDescription`.
- `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift` (Modify) — TDD tests for `mintTaiyakuAPIKey`, auto-mint error isolation (no password stored), and QR draft prefill helper.

---

### Task 1: Web QR Helper (`web/src/qr.ts` + `uqr`)

**Files:**
- Modify: `web/package.json`, `web/pnpm-lock.yaml`
- Create: `web/src/qr.ts`
- Test: `web/tests/qr.test.ts`

**Interfaces:**
- Produces in `web/src/qr.ts`:
  - `export function connectUri(origin: string, secret: string): string`
  - `export interface QrMatrixSvg { size: number; path: string }`
  - `export function qrSvg(text: string): QrMatrixSvg` (uses `uqr` `encode(text, { ecc: 'M', border: 4 })` and emits a single compact SVG `<path d="...">` string covering all dark modules, with `size = matrix.size` including the 4-module quiet zone).

- [ ] **Step 1: Install `uqr` in `web/`**

Run: `pnpm -C web add uqr`
Expected: `uqr` added to `web/package.json` dependencies and `web/pnpm-lock.yaml` updated with zero extra transitive dependencies.

- [ ] **Step 2: Write the failing unit test in `web/tests/qr.test.ts`**

Test assertions:
- `connectUri('https://taiyaku.example.com/', 'tyk_abc123')` returns `'taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_abc123'` (strips trailing slashes from origin).
- `connectUri('http://100.64.0.1:8484', 'tyk_xyz')` preserves port and encodes `url` and `key` query params cleanly.
- `qrSvg(connectUri('https://taiyaku.example.com', 'tyk_abc123'))` returns `size >= 29` (version >= 2 + 8 quiet-zone modules) and non-empty `path` containing `M` / `h1v1h-1z` commands with all coordinates inside `[4, size - 5]` (verifying the 4-module quiet zone around all edges).

- [ ] **Step 3: Run test to verify it fails**

Run: `pnpm -C web exec vitest run --project node tests/qr.test.ts`
Expected: FAIL because `../src/qr` does not exist.

- [ ] **Step 4: Implement `web/src/qr.ts`**

Implement `connectUri(origin: string, secret: string): string` (trimming trailing `/` from `origin`) and `qrSvg(text: string): QrMatrixSvg` using `encode(text, { ecc: 'M', border: 4 })` from `uqr`.

- [ ] **Step 5: Run test, lint, typecheck**

Run: `pnpm -C web exec vitest run --project node tests/qr.test.ts && pnpm -C web run lint && pnpm -C web run typecheck`
Expected: PASS, 0 lint/type errors.

- [ ] **Step 6: Commit**

```bash
git add web/package.json web/pnpm-lock.yaml web/src/qr.ts web/tests/qr.test.ts
git commit -m "feat(web): add client-side QR helper for Taiyaku connect URIs"
```

---

### Task 2: Web Account QR Code UI (`web/src/Account.tsx` + CSS Tokens)

**Files:**
- Modify: `web/src/styles/tokens.css`
- Modify: `web/src/styles/admin.css`
- Modify: `web/src/styles/reader.css`
- Modify: `web/src/Account.tsx`
- Test: `web/tests/Account.test.tsx`

**Interfaces:**
- Consumes from Task 1: `connectUri`, `qrSvg` from `./qr`
- Produces: Inline `<svg className="secret-qr-svg" ...>` inside a `.secret-qr` container rendered beside `secretBox` whenever `shown !== null` (in both `'page'` and `'panel'` placements), disappearing when the key is revoked or the panel closes.

- [ ] **Step 1: Add failing component tests in `web/tests/Account.test.tsx`**

Add tests asserting:
- Creating a key on `/account` (`placement="page"`, `catalogOrigin="https://taiyaku.example.com"`) renders an inline `<svg role="img" aria-label="QR code for connecting Taiyaku iOS">` with a non-empty `<path d="...">` alongside the secret box.
- Creating a key in the reader Account panel (`placement="panel"`) also renders the QR `<svg>`.
- Closing the panel or revoking the newly created key removes both the secret box and the QR `<svg>`.
- `colourLiterals.test.ts` still passes with zero new color literals outside `tokens.css`.

- [ ] **Step 2: Run tests to verify failure**

Run: `pnpm -C web exec vitest run --project jsdom tests/Account.test.tsx`
Expected: FAIL on missing QR `role="img"` element.

- [ ] **Step 3: Add CSS tokens and styles + render QR in `Account.tsx`**

- In `web/src/styles/tokens.css`: add `--qr-ground: #ffffff;` and `--qr-ink: #000000;` (fixed light-ground / dark-ink values for camera scannability in both themes).
- In `web/src/styles/admin.css` and `web/src/styles/reader.css`: style `.secret-qr` (flex/block container with `background: var(--qr-ground)`, fixed square `width`/`height` ~160–180 px, subtle border/radius matching each placement) and `.secret-qr-svg path { fill: var(--qr-ink); }`.
- In `web/src/Account.tsx`: resolve `qrOrigin = (props.placement === 'page' ? props.catalogOrigin : undefined) ?? (typeof window !== 'undefined' ? window.location.origin : '')`; when `shown !== null && qrOrigin !== ''`, compute `qrSvg(connectUri(qrOrigin, shown.secret))` and render the inline `<svg>` + short caption `"Scan in Taiyaku iOS to connect."` next to `secretBox` (never putting the secret in an `aria-live` region or `aria-label`).

- [ ] **Step 4: Run full web verification suite**

Run: `pnpm -C web run lint && pnpm -C web run typecheck && pnpm -C web run test:coverage && node scripts/coverage-floor.mjs`
Expected: ALL tests pass (including `colourLiterals.test.ts`), 0 lint/type errors, coverage floor check passes.

- [ ] **Step 5: Commit**

```bash
git add web/src/styles/tokens.css web/src/styles/admin.css web/src/styles/reader.css web/src/Account.tsx web/tests/Account.test.tsx
git commit -m "feat(web): display scannable QR code for newly created API keys"
```

---

### Task 3: iOS `TaiyakuConnectPayload` Parser & `TaiyakuClient.mintAPIKey` (`TaiyakuAPI`)

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuConnectPayload.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift`

**Interfaces:**
- Produces in `TaiyakuAPI`:
  - `public struct TaiyakuConnectPayload: Sendable, Equatable { public let serverURL: URL?; public let apiKey: String }`
  - `public enum TaiyakuConnectPayloadError: Error, LocalizedError, Equatable { case unsupportedPayload; case invalidServerURL; case invalidAPIKey }`
  - `public static func TaiyakuConnectPayload.parse(_ raw: String) throws -> TaiyakuConnectPayload`
  - `TaiyakuClient.mintAPIKey(name: String) async throws -> String` (sends `POST /api/keys` with `Content-Type: application/json`, body `{"name": trimmedName}`, using the client's `Authorization: Basic` credentials; returns decoded `secret` after validating it starts with `tyk_`; throws `TaiyakuAPIError.unauthorized` on 401 and `.httpStatus` on 400/403/5xx).

- [ ] **Step 1: Write failing tests in `TaiyakuAPITests.swift`**

Add tests for:
- `TaiyakuConnectPayload.parse`:
  - Parses `taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_secret123` (extracts `serverURL` + `apiKey`).
  - Parses HTTP LAN/Tailscale URL with port (`http://100.64.0.1:8484`) and subpath (`https://host/taiyaku`).
  - Parses bare `tyk_secret123` (with surrounding whitespace/newline) -> `serverURL == nil`, `apiKey == "tyk_secret123"`.
  - Rejects non-http/https `url` scheme (`javascript:alert(1)`, `ftp://host`), missing `key`, non-`tyk_` key, and arbitrary random QR strings.
- `TaiyakuClient.mintAPIKey(name:)`:
  - Sends `POST /api/keys` with `Authorization: Basic base64(user:pass)`, `Content-Type: application/json`, body `{"name":"Taiyaku iPad"}`, and returns `"tyk_minted..."`.
  - Rejects empty/whitespace key name before sending (or propagates 400).
  - Throws `.unauthorized` on 401 and `.httpStatus(403, ...)` when called with an API key instead of password.

- [ ] **Step 2: Run tests to verify failure**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter TaiyakuAPITests`
Expected: FAIL (symbols not found).

- [ ] **Step 3: Implement `TaiyakuConnectPayload.swift` and `TaiyakuClient.mintAPIKey(name:)`**

- Implement `TaiyakuConnectPayload.parse(_:)` validating `taiyaku` scheme + `connect` host + http/https `url` + `tyk_`-prefixed `key`, plus trimmed bare `tyk_` fallback.
- Implement `mintAPIKey(name:)` on `TaiyakuClient` encoding `{"name": trimmed}` and decoding `{ "secret": String }`.

- [ ] **Step 4: Run `TaiyakuAPITests` to verify pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter TaiyakuAPITests`
Expected: ALL pass, 0 warnings.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/ clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/
git commit -m "feat(ios): add Taiyaku connect QR parser and POST /api/keys minting"
```

---

### Task 4: iOS QR Scanner Sheet, Auto-Mint Save Flow, and Autofill (`AppUI` + `App/`)

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/QRScannerSheet.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/SourcesView.swift`
- Modify: `clients/ios/App/Info.plist`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift`

**Interfaces:**
- Consumes from Task 3: `TaiyakuConnectPayload.parse(_:)`, `TaiyakuClient.mintAPIKey(name:)`
- Produces in `AppUI`:
  - `SourceEditorDraft.deviceKeyName: String` (default empty -> placeholder `"Taiyaku iPad"` / `"Taiyaku iPhone"` / `"Taiyaku iOS"`).
  - `SourceEditorDraft.applyingConnectPayload(_ payload: TaiyakuConnectPayload) -> SourceEditorDraft` (pure-Swift testable helper: sets `authMode = .apiKey`, sets `apiKey = payload.apiKey`, updates `urlText` when `payload.serverURL != nil`, fills `name` from `serverURL.host` only if `name` is currently blank).
  - `AppEnvironment.mintTaiyakuAPIKey(baseURL: URL, username: String, password: String, deviceName: String) async throws -> String`
  - `QRScannerSheet(onScanned: @escaping (String) -> Void)` (`#if canImport(UIKit) && canImport(AVFoundation)`).

- [ ] **Step 1: Write failing tests in `AppUITests.swift`**

Add tests for:
- `SourceEditorDraft.applyingConnectPayload(_:)` sets `.apiKey`, populates URL & key, fills blank name from host, preserves user-typed name, and preserves existing URL on bare `tyk_` scan.
- `AppEnvironment.mintTaiyakuAPIKey` calls `POST /api/keys` with Basic `username:password` and returns minted `tyk_` secret.
- Auto-mint save helper (`AppEnvironment.saveTaiyakuSourceWithAutoMint` or equivalent):
  - When `authMode == .basic` with username+password on `.taiyaku`, calls `POST /api/keys`, persists **only** `.apiKey(mintedSecret)` in `CredentialProvider` (never `.basic`!), and saves the source.
  - When `POST /api/keys` fails (401 or 500), throws error, saves NO source, and stores NO credentials in `CredentialProvider`.
  - When editing an existing `.taiyaku` source with `.apiKey` and empty key field, preserves existing `.apiKey` without calling `/api/keys`.

- [ ] **Step 2: Run tests to verify failure**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter AppUITests`
Expected: FAIL.

- [ ] **Step 3: Implement `AppRouter.swift`, `QRScannerSheet.swift`, `SourcesView.swift`, and `Info.plist`**

- Add `NSCameraUsageDescription` (`"Taiyaku uses the camera to scan API key QR codes from your Taiyaku server."`) to `clients/ios/App/Info.plist`.
- Add `QRScannerSheet.swift` using `AVCaptureSession` + `AVCaptureMetadataOutput` (`.qr`), handling `.notDetermined`, `.authorized`, `.denied`/`.restricted`, and no-camera (Simulator) states cleanly, firing `onScanned` once per scan with haptic feedback and dismissing.
- Update `AppRouter.swift` with `SourceEditorDraft.deviceKeyName`, `applyingConnectPayload`, `mintTaiyakuAPIKey`, and `saveTaiyakuSourceWithAutoMint` (defaulting blank `deviceKeyName` to `"Taiyaku \(UIDevice.current.model)"` on iOS / `"Taiyaku iOS"` on macOS).
- Update `SourcesView.swift` (`SourceEditorSheet`):
  - For `kind == .taiyaku`, add a prominent **Scan QR Code** section/button at the top of the form opening `QRScannerSheet`; on scan, parse via `TaiyakuConnectPayload.parse`, apply to form fields, and automatically call `runConnectionTest()`. Invalid QR payloads show a clear red message in `testStatus`.
  - Add `.textContentType(.URL)` on the URL field, `.textContentType(.username)` on Username, and `.textContentType(.password)` on Password.
  - When `kind == .taiyaku && authMode == .basic`, show an optional `TextField("Device Key Name (e.g. Taiyaku iPad)", text: $deviceKeyName)` and concise footer `"Signing in mints a revocable API key; your password is never stored."`; on Save, mint via `saveTaiyakuSourceWithAutoMint` (never saving raw password). Keep OPDS `.basic` unchanged.

- [ ] **Step 4: Run full iOS & Web verification**

Run:
```bash
swift test --package-path clients/ios/Packages/TaiyakuKit
xcodegen generate --spec clients/ios/project.yml
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -derivedDataPath "${TMPDIR:-/tmp}/taiyaku-auth-sim" build
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' -derivedDataPath "${TMPDIR:-/tmp}/taiyaku-auth-sim" build
rm -rf "${TMPDIR:-/tmp}/taiyaku-auth-sim"
pnpm -C web run lint && pnpm -C web run typecheck && pnpm -C web run test:coverage && node scripts/coverage-floor.mjs
```
Expected: ALL Swift tests pass (0 warnings), both iOS Simulator builds succeed (0 Swift warnings), all web lint/typecheck/coverage checks pass, zero Rust files touched.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/App/Info.plist clients/ios/Packages/TaiyakuKit/
git commit -m "feat(ios): add QR onboarding scanner, auto-mint API key, and autofill"
```
