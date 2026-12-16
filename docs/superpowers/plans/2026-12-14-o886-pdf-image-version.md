# O886: PDF Page and Tile Image Versioning Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make web-built `?v=` query parameters for PDF pages and strip tiles carry the server's render tag so they are cached as `immutable` like every other page and tile (closes O886).

**Architecture:** `taiyaku-serve` exposes its active extension-to-render-tag map from one table shared with `cover::render_tag` as `asset_versions.render_tags` on `GET /api/me`. `taiyaku-wasm` exposes `WasmSidecar::memberPath(edition, index)` via existing `Binding::slot_at` and `Edition::locate` without changing `taiyaku-core` or wire `MemberPage`. `web/src/assetVersion.ts` memoizes `{ prefix, path }` per `(resolver, edition, slot)` and appends `-${tag}` on an ASCII case-insensitive extension match, wired at all five call sites in `web/src/App.tsx`.

**Tech Stack:** Rust (`taiyaku-serve`, `taiyaku-wasm`, `wasm-pack`), TypeScript / React (`web/`), Vitest (`node`, `jsdom`, `browser`).

**Spec:** `docs/superpowers/specs/2026-12-14-o886-pdf-image-version-design.md`

## Global Constraints

- Do not modify `crates/taiyaku-core` or `docs/sidecar.md`; `MemberPage` (`At`) keeps `#[serde(deny_unknown_fields)]` with no `path` field.
- `GET /api/works/{work}` stays verbatim `taiyaku_core::Sidecar`.
- Extension matching on both server and web is ASCII case-insensitive suffix matching (`".pdf"` matches `"a.PDF"`, never `"a.pdf.cbz"` or `"pdf"`).
- In builds without `pdf-hayro` (default features), `render_tags()` omits `".pdf"` (never `null` or empty string).
- Every comment states *why* (invariant / reason / what breaks); never include history markers (`scripts/check-comments.mjs` checks added comments).
- Say "directory", never "folder", in UI text, docs, and new code.
- No AI/assistant attribution or coauthor trailers in commits or docs.
- Before trusting a new test, apply the defect it guards against by hand and watch it fail (`AGENTS.md`, `docs/ci.md`).
- Never push the branch or open a PR until the owner approves.

## Review Focus

1. **Mixed-format multi-member edition and non-suffix names:** A single edition holding both `.cbz` and `.PDF` members tags only the `.PDF` slots; names like `doc.pdf.cbz` or `pdf` stay untagged (pinned in Task 2 and Task 3).
2. **Absent `renderTags`, absent `memberPath`, or empty key/value in `renderTags`:** Never appends `-undefined` or bare `-`, never throws, and still returns the untagged `{sha256}-{offset}-{suffix}` (pinned in Task 3).
3. **Memoization and resolver replacement:** `memberPath` is called at most once per `(resolver, edition, slot)` alongside `memberPage` across page/tile lookups and re-renders, and refreshes cleanly when a new `Resolver` replaces the old one (pinned in Task 3).
4. **Builds without `pdf-hayro` (default features):** `cover::render_tags()` omits `".pdf"` while keeping `".epub"`, and `whoami_includes_asset_versions` passes under both `--all-features` and default features (pinned in Task 1).
5. **All five `App.tsx` image URL call sites + prefetch effect deps:** Single page, prefetch (including effect dependency on `renderTags`), compare companion, borrowed page, and filmstrip tile (normal and correction mode) all receive `renderTags` (pinned in Task 3).

---

### Task 1: Server `render_tags` table and `/api/me` exposure (`taiyaku-serve`)

**Files:**
- Modify: `crates/taiyaku-serve/src/cover.rs:105-155`
- Modify: `crates/taiyaku-serve/src/session.rs:1491-1518`
- Modify: `crates/taiyaku-serve/src/routes.rs:1080-1089`
- Test: `crates/taiyaku-serve/src/cover/tests.rs:2422-2445`
- Test: `crates/taiyaku-serve/src/session/tests.rs:4346-4380`
- Test: `crates/taiyaku-serve/src/routes/tests.rs:1695-1836`

**Interfaces:**
- Consumes: `taiyaku_read::reader_signature` (`"pdf"`, `"epub-reflow"`), `cover::cover_version`, `cover::tile_version`, `cover::page_version_suffix`, `cover::tile_version_suffix`.
- Produces:
  - `pub(crate) fn render_tags() -> std::collections::BTreeMap<&'static str, String>` in `crates/taiyaku-serve/src/cover.rs`.
  - `GET /api/me` JSON field `asset_versions.render_tags`: object mapping lowercase dot-prefixed extensions (e.g. `".epub"`, and `".pdf"` when `pdf-hayro` is enabled) to their `x<8hex>` render tag string.

- [ ] **Step 1: Write failing tests in `cover/tests.rs`, `session/tests.rs`, and `routes/tests.rs`**

  1. In `crates/taiyaku-serve/src/cover/tests.rs`, add test `render_tags_match_render_tag_and_complete_reader_versions`:
     - Calls `let tags = render_tags();`
     - Asserts `tags.contains_key(".epub")`.
     - Asserts `tags.contains_key(".pdf") == taiyaku_read::reader_signature("pdf").is_some()`.
     - For every `(ext, tag)` in `&tags`:
       - Asserts `render_tag(&format!("v/a{ext}")).as_deref() == Some(tag.as_str())`.
       - Asserts `render_tag(&format!("v/a{}", ext.to_uppercase())).as_deref() == Some(tag.as_str())`.
       - Asserts `format!("abc-7-{}-{tag}", page_version_suffix()) == cover_version("abc", 7, Some(tag))`.
       - Asserts `format!("abc-7-{}-{tag}", tile_version_suffix()) == tile_version("abc", 7, Some(tag))`.
  2. In `crates/taiyaku-serve/src/session/tests.rs`, update `whoami_includes_asset_versions` to include `"render_tags": crate::cover::render_tags()` in the expected `json["asset_versions"]`.
  3. In `crates/taiyaku-serve/src/routes/tests.rs`, update `a_pdf_page_is_served_as_its_page_under_a_tagged_etag`:
     - Update doc comment at line 1698 (remove stale "revalidated (O886)" phrasing; state that reader-built tagged `v` is kept for good and untagged `v` is revalidated).
     - Build `let pdf_tag = crate::cover::render_tags().get(".pdf").cloned().expect("pdf render tag");`
     - Assert `let untagged = format!("{sha}-{offset}-{}", crate::cover::page_version_suffix());` gets `PAGE_CACHE_CONTROL`.
     - Assert `let as_the_reader_builds = format!("{sha}-{offset}-{}-{pdf_tag}", crate::cover::page_version_suffix());` gets `COVER_CACHE_CONTROL`.
     - Also assert on page 0's tile (`/api/works/{slug}/{key}/pages/0/thumb?w={edge}&v=...` with `edge = crate::cover::TILE_LONG_EDGES[0]`): untagged `{sha}-0-{tile_version_suffix()}` gets `PAGE_CACHE_CONTROL`, and reader-built `{sha}-0-{tile_version_suffix()}-{pdf_tag}` gets `COVER_CACHE_CONTROL`.

- [ ] **Step 2: Run the targeted tests to verify they fail**

  Run: `cargo nextest run -p taiyaku-serve --all-features render_tags_match_render_tag_and_complete_reader_versions whoami_includes_asset_versions a_pdf_page_is_served_as_its_page_under_a_tagged_etag`
  Expected: FAIL (`render_tags` not defined).

- [ ] **Step 3: Implement shared render-tag table in `cover.rs`, wire `session.rs`, update comment in `routes.rs`**

  1. In `crates/taiyaku-serve/src/cover.rs`:
     - Define a helper (or `LazyLock` table) holding `[(".pdf", taiyaku_read::reader_signature("pdf")), (".epub", taiyaku_read::reader_signature("epub-reflow"))]` and computing `tag_for_signature(signature: &str) -> String` (`x{:02x}{:02x}{:02x}{:02x}` of `Sha256::digest`).
     - Implement `pub(crate) fn render_tags() -> BTreeMap<&'static str, String>` returning every `(ext, tag)` whose signature is `Some`.
     - Implement `render_tag(member_path: &str) -> Option<String>` by finding the matching extension in the same table via `has_ascii_extension` (keeping `render_tag_at` unchanged for tests).
  2. In `crates/taiyaku-serve/src/session.rs`:
     - Update `me_body` to add `"render_tags": crate::cover::render_tags()` inside `"asset_versions"`.
     - Update `whoami`'s doc comment to mention `render_tags` (`cover::render_tags`).
  3. In `crates/taiyaku-serve/src/routes.rs`:
     - Update the stale comment at `serve_page` (~L1084-L1085) that says a PDF page's `v` has no render tag (O886).

- [ ] **Step 4: Run tests under both `--all-features` and default features, plus hand-mutation check**

  Run:
  - `cargo nextest run -p taiyaku-serve --all-features render_tags_match_render_tag_and_complete_reader_versions a_pdf_members_keys_carry_its_renderers_tag render_tag_tags_epub_and_passes_cache_sweep whoami_includes_asset_versions a_pdf_page_is_served_as_its_page_under_a_tagged_etag`
  - `cargo nextest run -p taiyaku-serve render_tags_match_render_tag_and_complete_reader_versions whoami_includes_asset_versions a_pdf_page_is_served_as_its_page_under_a_tagged_etag`
  - Hand-mutation check: temporarily omit `".pdf"` from `render_tags()` (or omit `"render_tags"` from `me_body`), run the targeted tests and confirm failure, then revert cleanly.
  - `cargo clippy -p taiyaku-serve --all-targets --all-features -- -D warnings` and `cargo clippy -p taiyaku-serve --all-targets -- -D warnings`.
  Expected: All PASS, 0 warnings.

- [ ] **Step 5: Commit**

  ```bash
  git add crates/taiyaku-serve/src/cover.rs crates/taiyaku-serve/src/cover/tests.rs crates/taiyaku-serve/src/session.rs crates/taiyaku-serve/src/session/tests.rs crates/taiyaku-serve/src/routes.rs crates/taiyaku-serve/src/routes/tests.rs
  git commit -m "Expose active render tags on /api/me asset_versions"
  ```

---

### Task 2: WASM `member_path` / `memberPath` (`taiyaku-wasm`)

**Files:**
- Modify: `crates/taiyaku-wasm/src/binding.rs:194-206`
- Modify: `crates/taiyaku-wasm/src/lib.rs:158-170`
- Test: `crates/taiyaku-wasm/src/binding/tests.rs`
- Test: `crates/taiyaku-wasm/src/lib.rs` (`mod tests`)

**Interfaces:**
- Consumes: `Binding::slot_at`, `taiyaku_core::Edition::locate`.
- Produces:
  - `Binding::member_path(&self, edition: &str, index: u32) -> Option<String>` in `crates/taiyaku-wasm/src/binding.rs`.
  - `WasmSidecar::member_path(&self, edition: &str, index: u32) -> Option<String>` exported to JS as `memberPath(edition: string, index: number): string | undefined` in `crates/taiyaku-wasm/src/lib.rs`.

- [ ] **Step 1: Write failing tests in `binding/tests.rs` and `lib.rs`**

  1. In `crates/taiyaku-wasm/src/binding/tests.rs`, add test `member_path_names_the_member_holding_each_slot`:
     - Build a sidecar JSON with an edition whose members are:
       - `0`: `{ "path": "ch01.cbz", "sha256": "aa", "pages": 2 }`
       - `1`: `{ "path": "empty.cbz", "sha256": "bb", "pages": 0 }` (verifies zero-page member is stepped over via `Edition::locate`)
       - `2`: `{ "path": "ch02.PDF", "sha256": "cc", "pages": 2 }` with spread on page 2 (`"spreads": [2]`, so slots are: 0→p0 `ch01.cbz`, 1→p1 `ch01.cbz`, 2→p2R `ch02.PDF`, 3→p2L `ch02.PDF`, 4→p3 `ch02.PDF`, 5→`None`).
     - Assert `b.member_path("e", slot)` for slots 0..=5 and for unknown edition `"nope"`.
  2. In `crates/taiyaku-wasm/src/lib.rs`'s `mod tests`, add an assertion verifying `WasmSidecar::member_path` returns the same `Option<String>` as `Binding::member_path` for valid, out-of-range, and unknown-edition slots.

- [ ] **Step 2: Run tests to verify they fail**

  Run: `cargo test -p taiyaku-wasm`
  Expected: FAIL (`no method named member_path`).

- [ ] **Step 3: Implement `Binding::member_path` and `WasmSidecar::member_path`**

  1. In `crates/taiyaku-wasm/src/binding.rs`:
     `pub fn member_path(&self, edition: &str, index: u32) -> Option<String>` — resolve `slot = self.slot_at(edition, index)?`, locate `(position, _) = ed.locate(slot.page)?`, return `Some(ed.members[position].path.clone())`.
  2. In `crates/taiyaku-wasm/src/lib.rs`:
     `#[wasm_bindgen(js_name = memberPath)] pub fn member_path(&self, edition: &str, index: u32) -> Option<String>` forwarding to `self.inner.member_path(edition, index)`.

- [ ] **Step 4: Run tests, clippy, hand-mutation check, and build the WASM package**

  Run:
  - `cargo test -p taiyaku-wasm`
  - `cargo clippy -p taiyaku-wasm --all-targets -- -D warnings`
  - Hand-mutation check: temporarily return `ed.members[0].path.clone()` instead of `ed.members[position].path.clone()`, watch `member_path_names_the_member_holding_each_slot` fail, revert cleanly.
  - `./scripts/build-wasm.sh` and confirm `crates/taiyaku-wasm/pkg/taiyaku_wasm.d.ts` declares `memberPath(edition: string, index: number): string | undefined;`.
  Expected: All PASS.

- [ ] **Step 5: Commit**

  ```bash
  git add crates/taiyaku-wasm/src/binding.rs crates/taiyaku-wasm/src/binding/tests.rs crates/taiyaku-wasm/src/lib.rs
  git commit -m "Expose memberPath on taiyaku-wasm sidecar binding"
  ```

---

### Task 3: Web `render_tags`, `Resolver.memberPath`, `assetVersion`, and `App.tsx` wiring (`web/`)

**Files:**
- Modify: `web/src/api.ts:180-190`
- Modify: `web/src/resolver.ts:69-103,183-199`
- Modify: `web/src/assetVersion.ts:1-49`
- Modify: `web/src/App.tsx:1364-1367,1996-2031,2782-2790,3410-3425,3476-3485,3795-3802`
- Modify: `web/tests/support/fixtures.ts:1-58`
- Test: `web/tests/assetVersion.test.ts`
- Test: `web/tests/resolver.test.ts`
- Test: `web/tests/App.test.tsx:416-439,4330-4415`

**Interfaces:**
- Consumes:
  - `GET /api/me` `asset_versions.render_tags?: Record<string, string>` (Task 1).
  - `WasmSidecar.memberPath(edition: string, index: number): string | undefined` (Task 2).
- Produces:
  - `AssetVersions.render_tags?: Record<string, string>` in `web/src/api.ts`.
  - `Resolver.memberPath?(edition: string, index: number): string | undefined` in `web/src/resolver.ts`.
  - `assetVersion(resolver: Resolver, edition: string, slot: number, suffix: string | undefined, renderTags?: Record<string, string>): string | undefined` in `web/src/assetVersion.ts`.

- [ ] **Step 1: Write failing tests in `assetVersion.test.ts`, `resolver.test.ts`, and `App.test.tsx`**

  1. In `web/tests/assetVersion.test.ts`:
     - Update/extend helper to support mixed members (e.g. `aaa` as `ch01.cbz`, `bbb` as `ch02.PDF`, plus a `doc.pdf.cbz` and `pdf` case) with a `memberPath` spy.
     - Test: appends `-${tag}` when member path ends with a key in `renderTags` (matching `.pdf` against both `.pdf` and `.PDF`), leaving `.cbz`, `doc.pdf.cbz`, and `pdf` untagged.
     - Test: returns untagged version when `renderTags` is `undefined`, `{}` or lacks the extension, when `resolver.memberPath` is omitted, or when `renderTags` holds an empty key `""` or empty tag `""`.
     - Test: calls both `memberPage` and `memberPath` once per `(resolver, edition, slot)` across repeated page/tile lookups, and calls them afresh on a replaced `Resolver`.
  2. In `web/tests/resolver.test.ts`:
     - Add `memberPath` mock to `fakeSidecar` and add a `describe('memberPath', ...)` block verifying `wasmResolver` forwards `(edition, index)` to `sc.memberPath` and returns the path or `undefined`.
  3. In `web/tests/App.test.tsx`:
     - Update `versioned` account (or add a `versionedWithTags` fixture alongside it, keeping existing assertions green) with `render_tags: { '.pdf': 'xdeadbeef' }`.
     - Add tests under `describe('a page’s address, kept for good', ...)` for a PDF member (`memberPath` returning `'book.pdf'` or `'BOOK.PDF'`):
       - Main page URL ends with `&v=raw-2-2-j1-xdeadbeef`.
       - Compared companion URL carries the tag for the PDF edition and leaves a `.cbz` edition untagged.
       - Filmstrip tile URLs (both normal and correction mode) end with `&v=<ed>-<page>-1-j1-xdeadbeef` for a PDF edition.
       - Prefetch image URL carries the tag (and updates if `renderTags` changes).
       - `memberPath` is asked at most once per slot across re-renders (mirroring the `memberPage` spy test).

- [ ] **Step 2: Run the targeted web tests to verify they fail**

  Run: `pnpm -C web exec vitest run --project node tests/assetVersion.test.ts tests/resolver.test.ts` and `pnpm -C web exec vitest run --project jsdom tests/App.test.tsx -t "kept for good"`
  Expected: FAIL.

- [ ] **Step 3: Implement the web changes**

  1. `web/src/api.ts`: add `render_tags?: Record<string, string>` to `AssetVersions` and update its doc comment.
  2. `web/src/resolver.ts`: add optional `memberPath?(edition: string, index: number): string | undefined` to `Resolver`; implement `memberPath: (edition, index) => sc.memberPath(edition, index)` in `wasmResolver`.
  3. `web/src/assetVersion.ts`:
     - Add ASCII case-insensitive suffix helper `hasAsciiExtension(path: string, suffix: string): boolean` (returns `false` when `suffix.length === 0 || path.length < suffix.length`; compares trailing bytes ASCII case-insensitively to match `cover::has_ascii_extension`).
     - Update `memberPages` WeakMap value to `{ prefix: string; path: string | undefined } | null`.
     - On cache miss, call `resolver.memberPage(edition, slot)` and (when present) `resolver.memberPath?.(edition, slot)`.
     - Resolve matching tag from `renderTags` (ignoring empty keys and empty/undefined values) and return `${prefix}-${suffix}-${tag}` or `${prefix}-${suffix}`.
  4. `web/src/App.tsx`:
     - Define `const renderTags = gate?.who.asset_versions?.render_tags`.
     - Pass `renderTags` to all 5 `assetVersion(...)` call sites (prefetch ~L2004, `pageAt` ~L2788, `companionPage` ~L3417, `borrowedView` ~L3481, `Filmstrip` `tileVersion` ~L3799).
     - Add `renderTags` to the prefetch `useEffect` dependency array (~L2023).
  5. `web/tests/support/fixtures.ts`:
     - Add optional `memberPaths: Record<string, string> = {}` (5th parameter, keyed by edition) to `fakeResolver` implementing `memberPath: (edition, index) => slots[edition]?.[index] ? memberPaths[edition] : undefined`.

- [ ] **Step 4: Run web tests, typecheck, lint, and hand-mutation check**

  Run:
  - `pnpm -C web exec vitest run --project node tests/assetVersion.test.ts tests/resolver.test.ts`
  - `pnpm -C web exec vitest run --project jsdom tests/App.test.tsx -t "kept for good"`
  - `pnpm -C web exec tsc --noEmit`
  - `pnpm -C web run lint` (or `biome check`)
  - Hand-mutation check: temporarily drop `renderTags` from one `App.tsx` call site or drop case-insensitive matching in `assetVersion.ts`, watch the new test fail, then revert cleanly.
  Expected: All PASS.

- [ ] **Step 5: Commit**

  ```bash
  git add web/src/api.ts web/src/resolver.ts web/src/assetVersion.ts web/src/App.tsx web/tests/support/fixtures.ts web/tests/assetVersion.test.ts web/tests/resolver.test.ts web/tests/App.test.tsx
  git commit -m "Append server render tags in web assetVersion"
  ```

---

### Task 4: Update docs and close O886 (`docs/`)

**Files:**
- Modify: `docs/status.md` (O886 row, O886 bullet under PDF reading PR 2, "are now closed ... leaving" sentence, "What remains: the N open items", and Rust/web test counts verified from the gate run)
- Modify: `docs/superpowers/specs/2026-12-09-pdf-reading-design.md:430-439`
- Modify: `docs/notes.md` (new O886 section at the end)

**Interfaces:**
- Consumes: Final test counts from Task 1–3 and the local gate run.
- Produces: Accurate closure record for O886 passing `scripts/status-test-count.mjs` and `scripts/check-comments.mjs`.

- [ ] **Step 1: Update `docs/superpowers/specs/2026-12-09-pdf-reading-design.md` and `docs/notes.md`**

  1. In `docs/superpowers/specs/2026-12-09-pdf-reading-design.md` §5 ("As built (PR 2)"), add a sentence noting that O886 closed with `/api/me` `asset_versions.render_tags`, `taiyaku-wasm` `memberPath`, and `web/src/assetVersion.ts` appending the tag so PDF pages and strip tiles are sent `immutable`.
  2. In `docs/notes.md`, append a concise section `## O886: PDF page and tile image versioning (2026-12-14)` recording the API shape (`asset_versions.render_tags`), `taiyaku-wasm`'s `memberPath`, what was verified (including hand-mutations and live-library check if run), and the accepted residual (PDFs not named `.pdf`).

- [ ] **Step 2: Close O886 in `docs/status.md` and recount totals**

  1. Rewrite the O886 row (`[x]`, what was done, what remains — PDFs not named `.pdf` remain untagged, the spec's accepted residual; keep six `|` columns).
  2. Update the O886 bullet (~L8870) from `Open.` to `Closed 2026-12-14.` with a one-sentence summary.
  3. Regenerate the "are now closed ... leaving" sentence (~L1563) and counts from the table (`grep -c '^| O[0-9]' docs/status.md` and `grep -c '^| O[0-9]* | \[x\]' docs/status.md`) — 412 closed, 268 open (total 680 unchanged).
  4. Update "What remains: the two hundred and sixty-eight open items" (~L9443).
  5. Update the Rust test count (lines ~185 and ~275) and web test counts (line ~185) once measured by `scripts/check-all.sh` (verify with `node scripts/status-test-count.mjs`).

- [ ] **Step 3: Run doc checks and commit**

  Run: `node scripts/check-comments.mjs` and `node scripts/status-test-count.mjs`
  Expected: Both exit 0.

  ```bash
  git add docs/status.md docs/notes.md docs/superpowers/specs/2026-12-09-pdf-reading-design.md docs/superpowers/specs/2026-12-14-o886-pdf-image-version-design.md docs/superpowers/plans/2026-12-14-o886-pdf-image-version.md
  git commit -m "Close O886 in status, PDF spec, and notes"
  ```

---

### Final Verification (after Task 4, before PR)

- [ ] Run `scripts/check-all.sh` (checking machine load < 32 and no other taiyaku heavy job first; log to `~/.local/state/agents/taiyaku/o886-pdf-image-version/scratch/gate.log`, never pipe `check-all.sh` through `tail`). Update `docs/status.md` counts if any count differs and re-verify `status-test-count.mjs`.
- [ ] Run whole-branch code review (fresh subagent over full `origin/main..HEAD` diff) and fix any findings.
- [ ] Verify every claim added to `docs/status.md`, `docs/notes.md`, and the PR description against the code and measured logs.
- [ ] Do **not** push or open the PR until Davey says go.
