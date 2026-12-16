# O886: PDF Page and Tile Image Versioning Design

**Date:** 2026-12-14
**Closes:** O886
**Status:** Approved (A+1, 2026-12-14)

## Intent and Why

Since PDF reading PR 2 (#432), every cache key, `ETag`, `cover_version`, and `tile_version` for a `.pdf` member carries a render tag (`-x<8hex>`, derived from `reader_signature("pdf")`). The web reader builds page and filmstrip-tile `?v=` query parameters itself (`web/src/assetVersion.ts`) from `GET /api/me`'s `asset_versions`, which currently sends no render tag. As a result, a PDF page or tile's `?v=` never matches the server's tagged version, so the server answers `Cache-Control: private, no-cache` and the browser revalidates with a `304` on every request (433 revalidations in PR 2's Task 10 real-material drive: 76 pages and 357 strip tiles). Covers already carry the tag because the server builds their URLs.

Adding the server's active render tags to `GET /api/me` and having the web append the matching tag lets PDF pages and strip tiles receive `Cache-Control: private, max-age=31536000, immutable` like every other page and tile.

## Goals, Non-Goals, and Anti-Goals

- **Goals:**
  - Web-built `?v=` for PDF pages and strip tiles matches `cover::cover_version` and `cover::tile_version` so the server sends `COVER_CACHE_CONTROL` (`private, max-age=31536000, immutable`).
  - Keep a single server-side source of truth for extension-to-render-tag mapping (shared by `cover::render_tag` and `GET /api/me`'s `asset_versions.render_tags`, covering `.pdf` when `pdf-hayro` is built and `.epub` from #439).
  - Preserve `GET /api/works/{work}` as verbatim `taiyaku_core::Sidecar` (so `PATCH /alignments` `If-Match` stays against `sidecar_etag`), keep `MemberPage` (`At`) wire-clean (`#[serde(deny_unknown_fields)]`), and keep first paint free of extra requests.
- **Non-goals:**
  - Tagging PDFs not named `.pdf` (stays untagged, the PDF spec's accepted residual).
  - Changing book-image versioning (`book_image_version`) or cover URL generation.
  - Changes to `clients/ios/` (does not read `/api/me`'s `asset_versions`).
- **Anti-goals:**
  - Never emit `immutable` for a `?v=` that does not match the server's tagged version (a stale `?v=` after a renderer upgrade must still fall back to `private, no-cache` and revalidate).
  - Never add `path` to `taiyaku_core::MemberPage` / `At`, which is serialized on the wire for progress and notes.
  - Never re-implement sidecar member/page-count arithmetic in TypeScript.

## Constraints

- Server matches extensions ASCII case-insensitively (`cover::has_ascii_extension`); the web helper must match the same rule so `.PDF` and `.pdf` produce identical tags and non-suffix matches like `foo.pdf.cbz` get none.
- In builds without `pdf-hayro` (`--no-default-features` / default features), `taiyaku_read::reader_signature("pdf")` is `None`, so `".pdf"` must be absent from `asset_versions.render_tags` (never `null` or empty).
- `Resolver.memberPath` is optional on the TypeScript interface so existing test doubles that do not care about member paths stay valid; `wasmResolver` always implements it.
- Memoize member path alongside member page per `(resolver, edition, slot)` in `assetVersion`'s `WeakMap<Resolver, ...>` so rendering does not add extra WASM crossings per re-render and cache entries drop automatically when a resolver is replaced.
- No changes to `taiyaku-core` or `docs/sidecar.md`.

## Approaches Considered

1. **Approach A+1 (Picked): `asset_versions.render_tags` map on `/api/me` + `Resolver.memberPath` via `taiyaku-wasm`**
   - *Server:* Share one extension-to-signature table in `cover.rs` between `render_tag` and a new `render_tags() -> BTreeMap<&'static str, String>`, exposed as `asset_versions.render_tags` in `session::me_body`.
   - *WASM + Web:* Add `Binding::member_path` / `WasmSidecar::memberPath` using existing `slot_at` and `Edition::locate`, expose optional `memberPath?` on `Resolver`, cache `{ prefix, path }` in `assetVersion.ts`, and pass `gate?.who.asset_versions?.render_tags` at all five `assetVersion` call sites in `App.tsx`.
   - *Why picked:* Additive to `/api/me` (already awaited before any work opens), leaves `GET /api/works/{work}` and `MemberPage` untouched, shares one extension table on the server so web never hardcodes `.pdf` vs `.epub`, and keeps `Resolver` as the single source of truth for slot-to-member lookup with zero `Session`/`correction.ts` plumbing.
2. **Approach A+2 (Rejected): `render_tags` on `/api/me` + parse `members[].{path, sha256}` in JS from sidecar JSON**
   - Avoids a WASM rebuild, but either double-parses sidecar JSON in `wasmResolver` or plumbs a second member map through `Session`, `openWork`, `correction.ts`, and `App.tsx`.
3. **Approach B-flat (Rejected): flat `asset_versions.pdf` string on `/api/me`**
   - Simpler JSON, but duplicates the `.pdf` extension check in TypeScript, ignores `.epub` (already in `cover::render_tag` since #439), and requires another web PR whenever a new rendered format gains a tag.
4. **Approach C (Rejected): server sends per-member full version strings**
   - Cannot live in `GET /api/works/{work}` (breaks verbatim `Sidecar` / `If-Match`), cannot live in `WorkDetail` (fetched in the background after first paint in `App.tsx`), and still cannot be one static string per member because `{offset}` varies per page and `page` vs `tile` use different format versions.

## Decided Details

- `GET /api/me` `asset_versions` gains `"render_tags": { ".epub": "x…", ".pdf": "x…" }` (`.pdf` present iff `reader_signature("pdf")` is `Some`).
- `taiyaku-wasm` exposes `WasmSidecar::memberPath(edition: &str, index: u32) -> Option<String>`.
- `web/src/assetVersion.ts` accepts `renderTags?: Record<string, string>` as a fifth argument and appends `-${tag}` when the slot's member path ends with a non-empty key in `renderTags` (ASCII case-insensitive) whose value is non-empty.
- `crates/taiyaku-serve/src/routes/tests.rs`'s `a_pdf_page_is_served_as_its_page_under_a_tagged_etag` asserts that reader-built tagged page and tile `?v=` values receive `COVER_CACHE_CONTROL` (`immutable`) while untagged `?v=` values receive `PAGE_CACHE_CONTROL`.

## Left to the Builder

- Exact helper naming inside `cover.rs` and `assetVersion.ts` (matching existing file style).
- Exact structure of the unit and integration tests beyond the behaviors pinned in the plan.
- Wording of the O886 closure row, `docs/notes.md` entry, and §5 update in `docs/superpowers/specs/2026-12-09-pdf-reading-design.md`.
