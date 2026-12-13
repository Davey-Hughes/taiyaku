# Taiyaku iOS Auth & Onboarding Polish Design (Track 2)

Date: 2026-12-12
Status: Approved by user
Location: `clients/ios/` and `web/` (zero Rust server changes)

---

## 1. Intent and Why

Eliminate friction and improve security when connecting the native iOS app to a `taiyaku serve` instance:
1. **Scan once from taiyaku web** — when creating an API key on `/account` or in the reader's Account panel, show a scannable QR code carrying both the server origin and the one-time `tyk_` secret so iPhone/iPad setup takes one camera scan instead of manually typing a URL and copying a long token.
2. **Never store raw passwords for Taiyaku** — when signing in with username and password in iOS, automatically mint a dedicated device `tyk_` API key via `POST /api/keys` and persist only the minted `.apiKey` in Keychain (faster SHA-256 server auth instead of Argon2 per request, and individually revocable per device from `/account`).
3. **Native iOS password manager autofill** — wire `.textContentType` modifiers on URL, username, and password fields so iCloud Keychain / 1Password / Bitwarden autofill works naturally.

---

## 2. Goals, Non-Goals, and Anti-Goals

### Goals
- **QR payload format:** `taiyaku://connect?url=<percent-encoded-origin>&key=<tyk_...>` (iOS parser also accepts a bare `tyk_...` string as fallback).
- **Web QR rendering (`web/src/Account.tsx` + `web/src/qr.ts`):** Render an inline `<svg>` QR code beside the one-time secret box in both `/account` (`placement="page"`) and the reader Account panel (`placement="panel"`), always using fixed dark-on-light contrast tokens (`--qr-ground`, `--qr-ink` in `web/src/styles/tokens.css`) with a proper quiet zone so iOS cameras scan reliably in light and dark themes.
- **iOS QR scanner (default Taiyaku onboarding flow):** Prominent **Scan QR Code** button at the top of Add/Edit Taiyaku Server using native `AVFoundation` (`AVCaptureSession` + `AVCaptureMetadataOutput` for `.qr`, plus `NSCameraUsageDescription` in `clients/ios/App/Info.plist`). Scanning pre-fills URL, API key, switches auth mode to `.apiKey`, suggests a host-based Name if blank, and triggers a connection test so the user can confirm and tap **Save**.
- **Auto-mint `tyk_` key (`TaiyakuClient.mintAPIKey` + `SourceEditorSheet`):** Saving a Taiyaku source with Username & Password calls `POST /api/keys` with HTTP Basic `username:password` and a device key name (default `"Taiyaku iPad"` / `"Taiyaku iPhone"` / `"Taiyaku iOS"`, editable in a Device Key Name field), then stores **only** the minted `.apiKey(secret)` in Keychain. OPDS `.basic` auth stays unchanged.
- **Password manager autofill:** Add `.textContentType(.URL)`, `.textContentType(.username)`, and `.textContentType(.password)` on source editor inputs.

### Non-Goals
- **No Rust server changes:** `POST /api/keys` already accepts HTTP Basic `username:password` and returns `{"secret":"tyk_..."}` (`crates/taiyaku-serve/src/session.rs`).
- **No Associated Domains (`webcredentials`) entitlement:** Requires a paid Apple Developer account; deferred until a paid team is active.
- **No auto-save on QR scan:** Pre-fill + connection check so the user can review/rename the server before saving.
- **No URL-scheme deep-link registration yet:** The `taiyaku://connect?...` format leaves room for future universal/custom URL opening without needing to register a custom scheme in v1.

### Anti-Goals
- Persisting the one-time `tyk_` secret in `localStorage`, browser URL history, or logs.
- Falling back silently to storing the user's raw password when `POST /api/keys` fails.
- Breaking `web/`'s `colourLiterals.test.ts` (all colors must live in `web/src/styles/tokens.css`) or ~91% per-file Vitest coverage floor.

---

## 3. Constraints

- **Platform floor:** iOS 17.0+, universal iPhone + iPad, zero paid-team entitlements.
- **Web constraints:** `pnpm -C web run lint`, `pnpm -C web run typecheck`, `pnpm -C web run test:coverage`, and `node scripts/coverage-floor.mjs` must all pass; color literals live exclusively in `web/src/styles/tokens.css`.
- **iOS constraints:** `swift test --package-path clients/ios/Packages/TaiyakuKit` (pure-Swift macOS execution without booting Simulator) + `xcodegen generate` + iPhone/iPad Simulator `xcodebuild` must pass with 0 Swift warnings.

---

## 4. Approaches Considered

### Approach A: Client-Side `uqr` SVG in `web/` + Native iOS `AVFoundation` Scanner + `POST /api/keys` Auto-Mint (Selected)
- Add `uqr` (zero transitive dependencies, ~4 kB ESM/TS) wrapped in a thin `web/src/qr.ts` helper returning an SVG path + viewBox, rendered inline inside `Account.tsx` whenever `shown !== null`.
- Use `AVCaptureSession` + `AVCaptureMetadataOutput` (`.qr`) in `AppUI` so scanning works on all iOS 17+ devices without VisionKit `DataScannerViewController` hardware/simulator restrictions.
- Add `TaiyakuClient.mintAPIKey(name:)` calling existing `POST /api/keys`.
- **Why selected:** Works end-to-end immediately with zero Rust changes, keeps `web/src/qr.ts` tiny and trivially 100%-covered under the coverage floor, and keeps the one-time secret strictly client-side.

### Approach B: Hand-Rolled ISO 18004 QR Encoder in `web/src/` (Rejected)
- Adds ~300+ lines of Reed-Solomon / Galois-field / masking math to maintain and cover under `web/`'s per-file coverage floor for zero user benefit over a tiny zero-dep library.

### Approach C: Server-Rendered QR Endpoint in `taiyaku-serve` (Rejected)
- Requires Rust changes and would either re-transmit the one-time secret back to the server or couple `POST /api/keys` response shape to SVG rendering.

---

## 5. Decisions Made vs. Left to the Builder

### Decided
- Option A end-to-end (`web/` QR + iOS scanner + auto-mint + autofill) in one isolated worktree (`.worktrees/ios-auth-onboarding`, branch `feat/ios-auth-onboarding`).
- Payload format: `taiyaku://connect?url=<encoded-origin>&key=<tyk_...>` (plus bare `tyk_...` fallback in iOS parser).
- QR scan pre-fills the form and triggers connection test rather than auto-saving.
- Username & Password on Taiyaku always auto-mints a `tyk_` key and never stores the raw password; OPDS `.basic` stays unchanged.

### Left to the builder
- Exact visual spacing and responsive layout of the QR code beside `secretBox` in `web/src/styles/admin.css` and `web/src/styles/reader.css`.
- Camera permission denied/restricted fallback UI copy inside the iOS QR scanner sheet.
- Exact unit test fixtures for `TaiyakuConnectQRParser`, `TaiyakuClient.mintAPIKey`, and `web/tests/qr.test.ts` + `web/tests/Account.test.tsx`.
