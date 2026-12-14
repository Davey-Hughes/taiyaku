# PDF reading PR 2: the system — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** a build with `pdf-hayro` admits PDF editions into a library: the scan counts each through a helper and reads its direction and page boxes, derive gives a new all-PDF work its direction and a PDF edition its spread flags, the caches and `ETag`s carry the renderer, a whole-edition download holding a PDF beside other members is refused, and PDFs are never fingerprinted.

**Architecture:** `taiyaku-read` gains one helper job, the layout (the catalog's `/Direction` and every page's box), run with the scan's count on the same helper. The scan stores the count and the layout (a new `scan_entry.layout` column, spread pages already decided by `taiyaku_core::spread_flags`); derive reads them as it reads `title`, so `derive::document` stays pure and no derive opens a PDF. The rest follows `Format::PAGED`, as RAR PR 2 (O391) did, but for fingerprints.

**Tech Stack:** Rust 1.100.0 (floor 1.92), hayro 0.10.0 behind `pdf-hayro`, SQLite through rusqlite, React/vitest for one sentence, cargo-nextest.

**Spec:** `docs/superpowers/specs/2026-12-09-pdf-reading-design.md` ("the spec"; PR 2's paragraph under "The two PRs", §5, §7–§11), as amended by `docs/superpowers/specs/2026-12-12-pdf-out-of-process-design.md` ("the O862 design"), and `docs/notes.md` "What PR 2 needs to know" and "The scan's wiring is PR 2's". O862's rulings: `~/.local/state/agents/taiyaku/pdf-reading-pr2/evidence/rulings.md`. Read the spec and this pre-flight before any task.

**Base:** `34c18f45` (#420), branch `pdf-reading-pr2`. The controller rebases onto `64c66b83` (#419, which touched `taiyaku-library/src/lib.rs` and `tests.rs` and `taiyaku-serve` tests) after this plan is committed, and onto `38847e4f` (#421, `web/` only: Vitest ^5.1.2; reinstall `web/node_modules` with `pnpm install --frozen-lockfile`); line numbers below are `34c18f45`'s.

## Pre-flight (2026-12-13)

### Code the spec cites, re-located on `34c18f45`

| Spec (`2a8b23f9`) | Now |
|---|---|
| `format.rs` `PAGED` L51, `is_readable` L118 | unchanged |
| `scan.rs` resolve L3604–3632, `pages_of` L4018, `held_for` L4147, the guard L3833 | resolve L3604–3632, `pages_of` L4019, `held_for` L4133, `record`'s pairing guard L3839 |
| `derive.rs` `spreads: Vec::new()` L2806, `reading` L2850, `median_page_height` L1526 | `document` L3112: `spreads` L3132, `reading` L3192; `measure_heights` L1627; `admit` L2422; `Entry` L1812, `Candidate` L1825, `ENTRY_COLUMNS` L2092 |
| `import.rs` L540–550, ~L955–980 | `update_work` L531 (Scan returns at L540); `replace_editions`' Scan flag carry L1188–1200, `held_page_flags` L1216 |
| `cover.rs` `page_key` L187, `tile_key` L146, `keyed_path` L160 | same, plus `cover_version` L205, `tile_version` L232, `page_version_suffix`/`tile_version_suffix` L218/L224 (since #366), `cache_path` L109, `thumb_cache_path` L121 |
| `cache_sweep.rs` `key()` L140–168 | L146–168 |
| `routes.rs` 404 L131 | `page_etag` L198 (full-size tag `{sha256}-p{offset}`), `image_cache_control` L397, `?v=` checks L1077 and L1289 |
| `download.rs` `prepare` L656 | `prepare` L666; `sent_as` L208; `advertised_type` L285; `prepare_member`'s directory refusal L1288 |
| `fingerprints.rs` `due()` filter L196 | L202; `paged_signatures` L118 |
| `rules/shape.rs` L66, L87, doc L14–19 | L77, L98, doc L14–19 |
| `finished.rs` L435 | L447 |
| `libraries.rs` `books` L353–380; `LibraryPage.tsx` L1314–1325 | unchanged; the list's JSON is `libraries_api.rs` L159–167 |
| `docs/status.md` L10047/L10074 | the paragraph ending "Fixed-layout EPUBs and PDFs are still counted as not yet readable" (~L10748) |

New since the spec: `taiyaku_read::count_member_pages` and `CountFailure` (`pages.rs` L1018–1070, O862); `book.rs` L237/L239 are the only callers of `archive_page_at`/`archive_page` outside `taiyaku-read`.

### Where the spec no longer fits

a. **Every PDF row is already stamped.** The spec says every PDF row has `counted_by` NULL, so the first scan with a PDF signature recounts them. Since #408 the container builds with `pdf-hayro`, so `reader_signature("pdf")` is `Some` while `PAGED` holds no PDF: every scan since has stored each PDF with `pages` NULL and `counted_by` set to the PDF signature (`scan.rs` L3629 with `pages_of`'s last arm). After PR 2, `held_for` sees no signature change, so those files would never be counted until they change. Departure 1.
b. **Derive cannot open a PDF where the spec puts the reading.** `document()` runs for every work on every derive (`unchanged`, O272), an early pass opens no file (O314), and `write_work` reads inside the work's write transaction. Departure 2.
c. **No API gives a PDF's page boxes or `/Direction`.** Both sit behind the helper (O862). Task 1 adds a layout job.
d. **The reader builds a page's and a tile's `?v=` itself** from `/api/me`'s `asset_versions` (#366, before the spec's base but not in its research). Departure 3.
e. **The full-size page `ETag` is not in the spec's list** of tagged keys, though a full-size PDF page is a render. Departure 4.
f. **`signature.rs`'s callers never meet an admitted PDF.** `duplicates` takes its copies from the command line and `inventory::walk` keeps only directories of page images; neither reads `PAGED`. Departure 5.
g. **About seventy test lines across `taiyaku-library` and `taiyaku-serve` use a stub PDF (`b"%PDF-1.7\n"`) to mean "a format nothing reads".** Once `PAGED` holds a PDF they would spawn helpers and change meaning. Departure 6, Task 3.
h. **Other crates' tests cannot start a helper yet** (the spec foresaw an installer); the scan tests also need a deadline or memory death on demand without touching process-wide limits, since mutants and the gate's fallback run `cargo test` on threads. Departure 7, Task 2.
i. **`samples/` is gone.** The real-material check reads copies of the owner's NAS PDFs (`scratch/nas-pdfs.tsv`; its separator is the two characters `\t`, not a tab).

### Closed decisions checked

Grepped every `[x]` row for direction, spread flags, cache keys and `ETag`s, the sweep, downloads, fingerprint `due`, books, `PAGED`/`admit`, the early pass, `counted_by`, and test helpers. None is reversed:

- O314 (an early pass opens no file) and O272 (a work left as it stands takes no write lock): kept, by reading the layout at the scan (departure 2).
- O320 (a changed file keeps the reading its works were written from): `held_layout` follows `held_title` everywhere.
- O106/O108 (a page's cache key is its `ETag`; a parameter added reaches both): the tag reaches both, and the full-size tag too (departure 4).
- O76/O121 (a slot names a page inside an edition's spread flags; "a scan writes no spread flag"): PR 2 has a scan write spread flags for a PDF edition holding none, as the spec says. A new edition gets them before anyone reads it. The import's documented residual applies to an existing PDF edition holding no spread flag whose file is replaced by one with spreads: its slots move. Not a reversal; stated for the owner.
- O90 (`is_readable`'s `false`s are decisions): PDFs are in scope by the owner's ruling of 2026-09-30; the doc comment changes with the code.
- O391 (RAR PR 2's pattern), O295 (a download's type follows the stored format), O267 (no server path in an answer: the refusal names a member by ordinal), O638 (`due` leaves an unreadable row), O713 and the owner's directory-shape rule (a directory holding several books is a series, so several PDFs in one directory make one): followed.
- O862's rulings F1, F6, F7 and the 10-minute forget: the scan counts through `count_member`, which opens afresh.

### Departures from the spec, for the owner

1. **A migration frees the PDF rows earlier builds stamped** (`UPDATE scan_entry SET counted_by = NULL WHERE format = 'pdf' AND pages IS NULL`), so the first scan after the upgrade counts them. *Recommend yes*: otherwise no PDF a #408-or-later build has scanned is admitted until its file changes.
2. **The layout is read at the scan, with the count, and stored** in `scan_entry.layout` (and `held_layout`), not read by derive. Spread flags are decided per file (`spread_flags` over that file's boxes), then offset by the pages of the members before it; the spec's per-edition baseline differs only for an edition of several PDFs. *Recommend yes*: no derive opens a PDF, the early pass and the write lock stay as they are, the first scan reads each file once rather than twice, and a busy machine's `TryLater` retries the layout with the count. Alternative (the spec as written): derive reads layouts before `write_work`'s transaction, `fill::early_writes` holds back any group holding a PDF, a failed read leaves a new work's flags unwritten for good, and no migration column; Tasks 5 and 6 change, the rest stand.
3. **A PDF page's or tile's client-built `?v=` will not match the server's tagged version**, so those images are sent `private, no-cache` and revalidated against the tagged `ETag` (never stale, one 304 a request). *Recommend accepting this in PR 2 and opening O886* (the web's `assetVersion` appends the tag `/api/me` would send, for a member whose name ends `.pdf`); the alternative is doing that web change here, and then Task 8's route test asserts the web's tagged `v` is kept rather than revalidated.
4. **The full-size page `ETag` carries the tag for a PDF** (`{sha256}-p{offset}-x{tag}`). *Recommend yes* (O106's rule).
5. **No change to `signature.rs`, `duplicates` or `inventory`**: admission does not reach them, and `duplicates` given a PDF already refuses it with `member_page_sizes`' sentence. *Recommend yes*; the docs correct "PR 2 must skip such a copy".
6. **Tests that used a stub PDF for "unreadable" get a 7-Zip stand-in** (Task 3), keeping their meaning in every build. *Recommend yes.*
7. **Two test hooks in `taiyaku-read`'s `test-support`**: an installer that makes the test binary the helper, and a per-directory open limit (deadline or memory) for the scan's rows, keyed by the test's own directory so concurrent tests are untouched. Within the O862 design's rule (a hook only test builds compile, the helper still real). *Recommend yes.*
8. **O861 is answered: no caller asks a PDF for an entry by name.** `book.rs`'s two calls run only after `book::read` has parsed the member as an EPUB, which a PDF fails. *Recommend closing O861*, held by Task 9's test.

Builder's choices the spec left open, reported: the download refusal is a 404, as the directory-member refusal is, with "member {ordinal} of `{edition}` is a PDF, and a PDF is not packed into a whole edition's download; download each member on its own instead"; OPDS keeps advertising such an edition's CBZ link. A file a busy machine left uncounted is listed under "Pages could not be counted" until the next scan counts it (the spec is silent; kept).

### Questions for the owner

**Answered by the owner, 2026-12-13: Q1 yes, Q2 accept no-cache in PR 2 and open O886, Q3 yes (close O861); executed subagent-driven. Every departure above is approved as recommended.**

- **Q1 (departure 2):** layout at the scan with a migration column? *Recommend yes.*
- **Q2 (departure 3):** accept no-cache for PDF pages in PR 2 and open O886, or do the web change here? *Recommend O886.*
- **Q3 (departure 8):** close O861? *Recommend yes.*

### O-numbers and the migration

Opens one, O886 (only if Q2 is answered as recommended). Closes one, O861 (only if Q3 is). One migration, `046_scan_layout.sql` (assigned by the coordinator 2026-12-13; `MIGRATIONS` is positional and 045 is claimed by content matching 5e-3, so if this PR merges first the controller renumbers it 045 at the rebase; `SCHEMA_VERSION` follows).

## Global Constraints

- `Format::PAGED` gains `#[cfg(pdf)] Self::Pdf`; `taiyaku-library`, `taiyaku-serve` and `taiyaku-cli` hold no `cfg` of their own. Tests branch on `taiyaku_read::Format::Pdf.is_readable()` and hold the refusal in a build without the feature, as the RAR tests do (`routes/tests.rs` ~L1568, `download/tests.rs` ~L1549, `derive/tests.rs` ~L5103).
- Every test that touches a PDF outside `taiyaku-read` runs real helpers through Task 2's installer, on a fresh copy of a fixture (so a stamp and `pdf_helpers_started` are the test's own). Stand-ins only for pure functions.
- `reader_signature("pdf")` stays `pdf:hayro-0.10.0:r1:jpeg90:1024-2400-4096:q256mp`; `fixtures/pdf/drawn.tsv`'s bytes test stays green.
- No fingerprints for PDFs (owner answer 1). No full-size page cache (D4, O879).
- Sentences fixed here: the scan's lines (Task 4), the download refusal (above), the Library page's words (Task 7).
- Comments say why, never history or measurements (`node scripts/check-comments.mjs`); a comment may name an O-number or a spec section. Say "directory", never "folder", in code, docs and UI.
- Every new test is watched red against its named defect, then restored; the failure line goes in the task's report and its log under `$EV/tN/`. One commit per task, never `--amend`. No attribution trailers. Do not touch the main checkout.

**Commands.** zsh with `noclobber` (start a log with `>|`); `cd` is zoxide, so pass paths (`--manifest-path`, `pnpm -C`, `env -C`). Before any build, the 1-minute load in `/proc/loadavg` must be under 32; wait otherwise.

```sh
WT=/home/davey/projects/taiyaku/.claude/worktrees/pdf-reading-pr2
EV=/home/davey/.local/state/agents/taiyaku/pdf-reading-pr2/evidence/pr2
SC=/home/davey/.local/state/agents/taiyaku/pdf-reading-pr2/scratch
export CARGO_TARGET_DIR=$SC/target NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8
# a crate whole, the per-task run (never a single file):
cargo nextest run --manifest-path $WT/Cargo.toml -p CRATE --all-features >| $EV/tN/CRATE.log 2>&1
echo "exit=$?" >| $EV/tN/CRATE.exit
# one test, for red and green:
cargo nextest run --manifest-path $WT/Cargo.toml -p CRATE --all-features -E 'test(=PATH::NAME)'
# CHECKS, every code task:
cargo fmt --manifest-path $WT/Cargo.toml --all -- --check
cargo clippy --manifest-path $WT/Cargo.toml --workspace --all-targets --all-features -- -D warnings
cargo clippy --manifest-path $WT/Cargo.toml --workspace --lib --bins --all-features -- -W clippy::pedantic -A clippy::too_many_lines -D warnings
node $WT/scripts/check-comments.mjs
# NOFEAT, tasks marked so (code that differs without pdf-hayro):
cargo clippy --manifest-path $WT/Cargo.toml --workspace --all-targets -- -D warnings
cargo clippy --manifest-path $WT/Cargo.toml --workspace --lib --bins -- -W clippy::pedantic -A clippy::too_many_lines -D warnings
cargo nextest run --manifest-path $WT/Cargo.toml -p CRATE >| $EV/tN/CRATE-nofeat.log 2>&1
# DOCLINKS, tasks adding public items:
RUSTDOCFLAGS="-D rustdoc::broken_intra_doc_links -A rustdoc::private_intra_doc_links" cargo doc --manifest-path $WT/Cargo.toml --workspace --no-deps --all-features --document-private-items
```

## Review Focus

1. **A store a #408-or-later build has scanned** (PDF rows with `counted_by` the PDF signature and `pages` NULL): after the migration the first scan counts each and derive admits it. Test in Task 5.
2. **A work holding a PDF edition and a CBZ edition** reads right to left; **an all-PDF work one of whose members does not declare `/R2L`** reads left to right. Tests in Task 6.
3. **An edition of several members**: each PDF member's spreads move by the pages of the members before it, and a non-PDF member adds none. Test in Task 6.
4. **A PDF named `.PDF`** is tagged; a PDF not named `.pdf` keeps untagged keys (the spec's accepted residual). Test in Task 8.
5. **Two copies of one PDF volume whose bytes differ**: derive measures both through helpers and leaves neither unmeasured. Test in Task 6.

---

## File structure

| File | What changes |
|---|---|
| `crates/taiyaku-read/fixtures/pdf/` | `make.py` writes `r2l.pdf`, `l2r.pdf`, `spreads.pdf` and their manifests |
| `crates/taiyaku-read/src/pdf.rs`, `pdf/hayro.rs`, `pdf/frames.rs`, `pdf/helper.rs`, `pdf/process.rs` | the layout job; the test hooks |
| `crates/taiyaku-read/src/pages.rs`, `src/lib.rs`, `src/format.rs` | `MemberLayout`, `Counted`, `count_member`; `PAGED` |
| `crates/taiyaku-read/src/test_support.rs` | installer, entry macro, `pdf_opens_under`, `pdf_helpers_started`, `copy_pdf_fixture` |
| `crates/taiyaku-library/src/schema/046_scan_layout.sql` (new), `schema.rs` | the two columns and the freeing `UPDATE` |
| `crates/taiyaku-library/src/layout.rs` (new), `layout/tests.rs` (new) | `Layout`, `edition_spreads`, `reading_of` |
| `crates/taiyaku-library/src/scan.rs`, `derive.rs`, `import.rs`, `libraries.rs`, `fingerprints.rs`, `rules/shape.rs` | the count, the layout, direction and spreads, books, `due` |
| `crates/taiyaku-serve/src/cover.rs`, `cache_sweep.rs`, `routes.rs`, `opds.rs`, `library_api.rs`, `download.rs`, `libraries_api.rs` | the tag, the sweep, the refusal, `reads_pdf` |
| `web/src/libraries.ts`, `web/src/LibraryPage.tsx`, `web/tests/LibraryPage.test.tsx` | the sentence |
| docs (Task 11) | the spec, `docs/status.md`, `docs/notes.md`, `README.md` |

---

### Task 1: A PDF's layout, read with its count (`taiyaku-read`) — NOFEAT, DOCLINKS

**Files:**
- Modify: `fixtures/pdf/make.py` (three builders and `main`); create `r2l.pdf`, `l2r.pdf`, `spreads.pdf` and their `.manifest`s (regenerate into an empty directory and copy, as the module doc says)
- Modify: `src/pdf/hayro.rs`, `src/pdf.rs`, `src/pdf/frames.rs`, `src/pdf/helper.rs`, `src/pdf/process.rs`, `src/pages.rs`, `src/lib.rs`
- Test: `src/pdf/process_tests.rs`, `src/pdf/tests.rs`

**Interfaces:**
- Produces (re-exported from `lib.rs`):
  - `pub struct MemberLayout { pub declares_right_to_left: bool, pub page_boxes: Vec<(u32, u32)> }` (`Debug, Clone, PartialEq, Eq`). `page_boxes`: each page's box as `Document::page_box` gives it (CropBox ∩ MediaBox, turned by `/Rotate`), in hundredths of a point, rounded, at least 1. `declares_right_to_left`: the catalog's `/ViewerPreferences` `/Direction` is the name `R2L` (the catalog is `xref().get::<Dict>(xref().root_id())`; hayro-syntax has `VIEWER_PREFERENCES` and `DIRECTION` keys).
  - `pub struct Counted { pub pages: u32, pub layout: Option<MemberLayout> }`
  - `pub fn count_member(path: &Path) -> Result<Counted, CountFailure>`: a PDF through `pdf::count`, `layout: Some`; anything else `member_pages`, `layout: None`, its error `Unreadable`. `count_member_pages` becomes `count_member(path).map(|c| c.pages)`.
- Internals, each mirroring `Height` at its layer (`grep -n "Height\|height" src/pdf.rs src/pdf/*.rs`): `Document::declares_right_to_left(&self) -> bool`; `Request::Layout`, tag `b'L'`, empty body; `Reply::Layout(MemberLayout)`, tag `b'L'`, body one byte (1 for R2L, 0 not) then each page's width and height as `u32` little-endian, a remainder after the byte that is not a multiple of 8 refused as malformed; `Reader::layout(&mut self, limits: &Limits) -> Result<MemberLayout, JobFailure>`; `Documents::count` returns `Result<(usize, MemberLayout), OpenFailure>`, running one layout job on the reader it loaded, a job failure becoming `OpenFailure::TryLater` with the job's sentence and nothing remembered; `pdf::count(path, stamp) -> Result<(usize, MemberLayout), OpenFailure>`. The stand-in readers in `pdf/tests.rs` answer a fixed layout.

**Fixtures** (one flat, distinct colour per page; manifests as `make.py` writes the others):
- `r2l.pdf`: three 600 × 800 pt pages; the catalog holds `/ViewerPreferences << /Direction /R2L >>`.
- `l2r.pdf`: the same pages with `/Direction /L2R`.
- `spreads.pdf`: seven pages. Pages 1, 2, 4 and 7 are 600 × 800 pt; page 3 is 1200 × 800 pt; page 5 is 2400 × 800 pt; page 6 has a MediaBox of 800 × 1200 pt and `/Rotate 90`. Its boxes are (60000, 80000), (60000, 80000), (120000, 80000), (60000, 80000), (240000, 80000), (120000, 80000), (60000, 80000), and `spread_flags` flags indices 2 and 5 only (page 5 doubles 4.0 times, outside 1.7–2.8).

- [ ] **Step 1: Write the failing tests.**
  - `process_tests::a_pdf_counts_with_its_layout`: on fresh copies, `count_member(spreads)` is `Ok(Counted { pages: 7, layout: Some(MemberLayout { declares_right_to_left: false, page_boxes: <the seven pairs> }) })`; `r2l` gives 3 pages and `true`; `l2r` and `colours.pdf` give `false`.
  - `process_tests::the_count_and_the_layout_take_one_helper`: after `count_member` of a fresh copy of `colours.pdf`, `helpers_started` for it is 1.
  - `process_tests::a_member_that_is_no_pdf_counts_with_no_layout`: `test_support::cbz_pages(dir, "a.cbz", 3, 1)` gives `Counted { pages: 3, layout: None }`.
  - `tests::a_layout_frame_reads_back`: `Request::Layout` and `Reply::Layout` with two boxes and `true` round-trip; an `L` reply whose body is 1 + 7 bytes is `InvalidData`.
  - `every_fixture_is_the_file_its_manifest_names` expects 25.
  - In a build without the feature, `count_member` of a fresh `colours.pdf` copy is `Err(CountFailure::Unreadable(s))` with `s` naming `pdf-hayro`.
- [ ] **Step 2: Run** `taiyaku-read` with `--all-features`: the new tests fail to compile or fail.
- [ ] **Step 3: Implement** the interfaces above.
- [ ] **Step 4: Run** the crate with and without features; `taiyaku-library`, `taiyaku-serve` and `taiyaku-cli` with `--all-features` still pass (`count_member_pages`' callers are unchanged).
- [ ] **Step 5: Watch red.** A rotated page's box left unturned → `a_pdf_counts_with_its_layout` fails at page 6; any `/Direction` read as R2L → fails on `l2r`; `declares_right_to_left` always `false` → fails on `r2l`; the layout taken through a second load after the count → `the_count_and_the_layout_take_one_helper` sees 2. Restore each.
- [ ] **Step 6: CHECKS, NOFEAT (`-p taiyaku-read`), DOCLINKS. Commit** `Read a PDF's direction and page boxes with its count`.

### Task 2: Other crates' tests run PDF helpers — NOFEAT

**Files:**
- Modify: `crates/taiyaku-read/src/test_support.rs`, `src/pdf/process.rs`, `src/lib.rs`
- Modify: `crates/taiyaku-library/src/tests.rs`, `crates/taiyaku-serve/src/tests.rs` (each invokes the entry macro; #419 changed both files, so work on their state after the rebase)

**Interfaces:**
- Produces, in `taiyaku_read::test_support` (present in both builds, inert without `cfg(pdf)`):
  - `pub fn use_this_test_binary_as_pdf_helper()`: once per process, the helper command becomes this binary (`/proc/self/exe`) with `--exact tests::pdf_helper_process --ignored --nocapture --test-threads=1 -q` and `TAIYAKU_PDF_HELPER_TEST=1`; `process::helper_command()` returns it where set, under `cfg(feature = "test-support")`, else the shipped command.
  - `#[macro_export] macro_rules! pdf_helper_entry`: `#[test] #[ignore = …] fn pdf_helper_process()` that calls `$crate::run_pdf_helper()` where the variable is set. A crate invokes it in its `src/tests.rs`, the module the arguments name.
  - `pub enum PdfOpens { AsUsual, TimeOut, RunOutOfMemory }` and `pub fn pdf_opens_under(dir: &Path, opens: PdfOpens)`: `start_reader` gives a file under a registered directory, `TimeOut`, an open deadline of zero (base and per GiB); `RunOutOfMemory`, the limits `process_tests::an_open_that_dies_of_memory_is_unreadable_at_the_count` uses; `AsUsual` unregisters. Compiled only with `test-support`.
  - `pub fn pdf_helpers_started(path: &Path) -> usize`: `process.rs`' `STARTED` count for the path, `STARTED` compiled under `any(test, feature = "test-support")`.
  - `pub fn copy_pdf_fixture(file: &str, to: &Path) -> PathBuf`: copies `fixtures/pdf/{file}` to `to` (parents made) and calls the installer.

- [ ] **Step 1: Write the failing tests.**
  - `taiyaku-library` `tests::a_pdf_reads_through_this_test_binarys_helper`, and the same in `taiyaku-serve`: a copy of `colours.pdf` by `copy_pdf_fixture`; where `Format::Pdf.is_readable()`, `taiyaku_read::member_pages` is `Ok(5)` and `pdf_helpers_started` 1; else an `Err` naming `pdf-hayro`.
  - `taiyaku-library` `tests::a_directory_can_time_out_or_starve_its_pdf_opens`: two directories each with a `colours.pdf` copy, only the first registered. `TimeOut`: `count_member` of the first is `Err(TryLater(_))`; `RunOutOfMemory`: `Err(Unreadable(s))` with `s` ending "opening it needed more memory than taiyaku allows"; `AsUsual`: 5 pages. The second counts 5 throughout. (Without the feature: every count `Unreadable`, naming `pdf-hayro`.)
- [ ] **Step 2: Run**: FAIL (no such items).
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the three crates with and without features.
- [ ] **Step 5: Watch red.** Skip the installer in `copy_pdf_fixture` → the first tests fail with an open's `TryLater` sentence; ignore the directory in `pdf_opens_under` (apply it to every path) → the second directory's count fails. Restore.
- [ ] **Step 6: CHECKS, NOFEAT (`-p taiyaku-library -p taiyaku-serve`). Commit** `Let other crates' tests run PDF helpers`.

### Task 3: A 7-Zip stand-in for "a format nothing reads" in tests

**Files:** each test hit of `grep -rnE '\.pdf|"pdf"|%PDF' crates/taiyaku-library/src crates/taiyaku-serve/src crates/taiyaku-cli` (mostly `scan/tests.rs`, `derive/tests.rs`, `rules/shape/tests.rs`, `rules/tests.rs`, `proposals/tests.rs`). No production file.

- [ ] **Step 1: Sort the hits.** Where the PDF only stands for a file of a format no build reads (`notes.pdf`, `guide.pdf`, `Klara.pdf` and the like), it becomes a 7-Zip stand-in: the six bytes `37 7A BC AF 27 1C` and a newline, named `.7z`, its token `7z`. The test that writes `%PDF` (one byte short of the signature, `scan/tests.rs` ~L644–658) writes the first five of those six bytes. Where a PDF is the subject (its download type, `libraries::books`, `proposals::edition_formats` naming `pdf`, `download_name`), leave it: Tasks 4, 7 and 9 own those. List both kinds in the task's report.
- [ ] **Step 2: Change** the first kind; messages and comments that said PDF say 7-Zip.
- [ ] **Step 3: Run** `taiyaku-library`, `taiyaku-serve` and `taiyaku-cli` with and without features: all pass, and `git diff --stat` shows test files only.
- [ ] **Step 4: Watch red** on two changed tests (one scan, one derive): make `Format::SevenZip.is_readable()` answer `true` by hand and see each fail where it counts the refusal; restore.
- [ ] **Step 5: CHECKS. Commit** `Stand a 7-Zip file in for the format no build reads`.

### Task 4: Admission, and the scan's count — NOFEAT

**Files:**
- Modify: `crates/taiyaku-read/src/format.rs` (`PAGED`, `is_readable`'s doc), `format/tests.rs`
- Modify: `crates/taiyaku-library/src/scan.rs` (`pages_of`, the resolve loop L3604–3632), `rules/shape.rs` (module doc L14–19: a PDF is a book in a build that reads PDFs)
- Test: `scan/tests.rs`, `derive/tests.rs`, the subject-PDF tests Task 3 listed that admission changes (branch on `Format::Pdf.is_readable()`), `crates/taiyaku-cli/tests/cli.rs`

**Interfaces:**
- Consumes: `count_member`, `CountFailure` (Task 1); `copy_pdf_fixture`, `pdf_opens_under`, `pdf_helpers_started` (Task 2).
- Produces: `Format::PAGED` holds `Pdf` under `cfg(pdf)`. `pages_of` counts every `PAGED` file with `count_member` (pages and title; the layout waits for Task 5) and fails with `CountFailure`. `fn uncounted_line(failure: &CountFailure) -> String`: `Unreadable(why)` gives `taiyaku: the scan left a file uncounted: {why}`, `TryLater(why)` gives `taiyaku: the scan will try a file again next time: {why}`. A `TryLater` resolves with `pages` and `counted_by` `None`, so the next scan counts the file (`held_for`); an `Unreadable` keeps `counted_by` as now.

- [ ] **Step 1: Write the failing tests.**
  - `format/tests.rs`: the `Pdf` row reads `cfg!(pdf)`, and `PAGED.contains(&Format::Pdf) == cfg!(pdf)`.
  - `derive/tests.rs` `a_scanned_pdf_derives_a_work_of_its_pages` (spec row 1): `Series/Series v01.pdf` (`colours.pdf`) scanned and derived: one work, one edition, one member of 5 pages. Without the feature: `by_format` `{"pdf": 1}` and no work.
  - `scan/tests.rs` `a_pdf_is_counted_by_one_helper_at_the_scan` (row 16 at the scan): the row has `pages` 5 and `counted_by` `reader_signature("pdf")`, and `pdf_helpers_started` is 1. Without the feature: `pages` and `counted_by` NULL.
  - `scan/tests.rs` `the_scan_says_which_files_it_will_try_again`: `uncounted_line`'s two sentences, exactly.
  - `scan/tests.rs` `an_open_killed_at_its_deadline_is_counted_by_the_next_scan` (row 17): `TimeOut` under the library: `pages` and `counted_by` NULL; `AsUsual`, scan again: 5 and the signature.
  - `scan/tests.rs` `an_open_that_dies_of_memory_waits_for_its_file_to_change` (row 18): `RunOutOfMemory`: `pages` NULL, `counted_by` the signature; `AsUsual`, scan again: still NULL; set the file's mtime forward (`File::set_modified`), scan: 5.
  - `cli.rs` `library_scan_counts_a_pdf_through_the_shipped_helper`: the shipped binary scans and derives a directory holding `Series/Series v01.pdf`; the store's member has 5 pages (feature build), or the derive counts the PDF refused.
  - Rows 17 and 18 assert only where `Format::Pdf.is_readable()`.
- [ ] **Step 2: Run**: FAIL.
- [ ] **Step 3: Implement**; fix the subject-PDF tests admission changes.
- [ ] **Step 4: Run** `taiyaku-read`, `taiyaku-library`, `taiyaku-serve`, `taiyaku-cli` with and without features.
- [ ] **Step 5: Watch red.** Drop the `PAGED` entry → rows 1 and 16 fail; store a `TryLater` as unreadable (`counted_by` kept) → row 17's second scan leaves `pages` NULL; treat a memory death as `TryLater` → row 18's second scan counts 5; swap the two sentences → the line test fails. Restore each.
- [ ] **Step 6: CHECKS, NOFEAT (`-p taiyaku-read -p taiyaku-library -p taiyaku-cli`). Commit** `Admit PDFs and count them at the scan`.

### Task 5: The layout column

**Files:**
- Create: `crates/taiyaku-library/src/schema/046_scan_layout.sql`; modify `schema.rs` (`MIGRATIONS`, `SCHEMA_VERSION`), `schema/tests.rs`
- Create: `src/layout.rs`, `src/layout/tests.rs`; `lib.rs` gains `mod layout`
- Modify: `scan.rs` (`Resolved`, `pages_of`, `record`'s three statements, the move to an outer holder ~L1686–1733), `derive.rs` (the two statements that clear the held reading, ~L3003 and ~L5657)
- Test: `scan/tests.rs`

**The migration** (with a header comment saying why each statement is there):

```sql
ALTER TABLE scan_entry ADD COLUMN layout TEXT;
ALTER TABLE scan_entry ADD COLUMN held_layout TEXT;
UPDATE scan_entry SET counted_by = NULL WHERE format = 'pdf' AND pages IS NULL;
```

**Interfaces:**
- Consumes: `Counted.layout` (Task 1).
- Produces, in `crate::layout`: `pub(crate) struct Layout { pub(crate) right_to_left: bool, pub(crate) spreads: Vec<u32> }` with `fn of(read: &taiyaku_read::MemberLayout) -> Self` (`spreads`: the indices `taiyaku_core::spread_flags` flags over `page_boxes`) and `fn to_column(&self) -> String`, JSON exactly `{"rtl":false,"spreads":[2,5]}`. `pages_of` hands up `Counted.layout` as `Layout::of(..).to_column()`, and `scan_entry.layout` holds it for a counted PDF and is NULL otherwise; `held_layout` is written, moved and cleared wherever `held_title` is (`grep -n held_title crates/taiyaku-library/src`).

- [ ] **Step 1: Write the failing tests.**
  - `schema/tests.rs` `the_layout_migration_frees_the_pdf_rows_earlier_builds_stamped`: at the version before, rows `a.pdf` (`pdf`, `pages` NULL, `counted_by` the PDF signature), `b.cbz` (`zip`, `pages` NULL, a zip signature), `c.pdf` (`pdf`, `pages` NULL, `counted_by` NULL); after: `a`'s `counted_by` NULL, `b`'s unchanged, both columns present and NULL. (The per-migration tests there use `migrate_with(conn, &MIGRATIONS[..n])`.)
  - `scan/tests.rs` `a_pdf_earlier_builds_left_uncounted_is_counted_after_the_upgrade` (Review Focus 1): a store at the version before, a root, and the row a #408 build writes for a real copy of `colours.pdf` (its size and mtime, `pdf`, `pages` NULL, `counted_by` the signature); migrate and scan: `pages` 5, `layout` set.
  - `scan/tests.rs` `a_scan_stores_a_pdfs_layout`: `spreads.pdf` gives `{"rtl":false,"spreads":[2,5]}`, `r2l.pdf` `{"rtl":true,"spreads":[]}`, a CBZ NULL. Without the feature every `layout` is NULL.
  - `scan/tests.rs`: the held-reading test that lists `held_title` (~L156) lists `held_layout` too; a changed PDF's held reading carries its old layout.
  - `layout/tests.rs` `a_files_spreads_are_what_spread_flags_flags`: `spreads.pdf`'s seven boxes give `[2, 5]`; three boxes of (120000, 80000) give `[0, 1, 2]`; `to_column` is exactly the JSON above.
- [ ] **Step 2: Run**: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `taiyaku-library` with and without features; `taiyaku-serve` with `--all-features`.
- [ ] **Step 5: Watch red.** Drop the `UPDATE` → the migration test and Review Focus 1 fail; store no spreads → `a_scan_stores_a_pdfs_layout` fails; `right_to_left` always `false` → it fails on `r2l`; leave `held_layout` out of the changed-file statement → the held test fails; number spreads from 1 → the layout test fails. Restore each.
- [ ] **Step 6: CHECKS, DOCLINKS. Commit** `Store a PDF's layout with its count (migration 046)`.

### Task 6: Direction and spreads in derive and import

**Files:**
- Modify: `crates/taiyaku-library/src/layout.rs`, `derive.rs` (`Entry`, `ENTRY_COLUMNS`, the held read ~L2191, `Candidate`, `document` L3112–3205), `import.rs` (`replace_editions`' `Scope::Scan` arm, L1188–1200)
- Test: `layout/tests.rs`, `derive/tests.rs`, `import/tests.rs`

**Interfaces:**
- Consumes: `scan_entry.layout`, `held_layout`, `Layout` (Task 5).
- Produces, in `crate::layout`: `fn from_column(text: &str) -> Option<Layout>`; `fn edition_spreads(members: &[(u32, Option<&Layout>)]) -> Vec<u32>`, each member's spreads moved by the pages of the members before it, in member order; `fn reading_of<'a>(members: impl IntoIterator<Item = (taiyaku_read::Format, Option<&'a Layout>)>) -> taiyaku_core::Direction`: right to left unless every member is a PDF, and then right to left only where every one's layout reads right to left; none at all is right to left. `Candidate` carries `layout: Option<Layout>` from `Entry` (from `held_layout` where the held reading stands for the row). `document` sets `work.reading` from `reading_of` over every edition's candidates and each edition's `spreads` from `edition_spreads` over its members in `in_page_order`; it stays pure, and `import::update_work` still writes no `reading` under a scan, so only a new work takes it. Under `Scope::Scan`, `replace_editions` writes the document's `spreads` for an edition whose held flags hold no `spread` row, and carries every held flag as now.

- [ ] **Step 1: Write the failing tests.**
  - `layout/tests.rs`: with `l` a `Layout` whose `spreads` are `[2, 5]`, `edition_spreads(&[(5, None), (7, Some(&l))])` is `[7, 10]` and `edition_spreads(&[(7, Some(&l)), (5, None)])` is `[2, 5]` (Review Focus 3); `reading_of`: all PDFs all right to left → `RightToLeft`; all PDFs, one not → `LeftToRight`; a PDF and a zip → `RightToLeft`; nothing → `RightToLeft`; `from_column` of `to_column` round-trips and of `"{"` is `None`.
  - `derive/tests.rs` `a_pdf_work_reads_left_to_right_unless_its_pdfs_declare_right_to_left` (row 9): series directories `A/A v01.pdf` (`colours`), `B/B v01.pdf` (`r2l`), `C/C v01.pdf` (`l2r`), `D/D v01.cbz`: `work.reading` is `ltr`, `rtl`, `ltr`, `rtl`.
  - `derive/tests.rs` `a_work_of_a_pdf_and_a_cbz_edition_reads_right_to_left` (Review Focus 2): two roots with different edition keys (`UPDATE root SET edition_key`), `X/X v01.pdf` (`colours`) in one and `X/X v01.cbz` in the other, make one work of two editions: `rtl`. Two roots with `r2l` and `colours` copies: `ltr`.
  - `derive/tests.rs` `a_pdf_editions_landscape_pages_are_spreads_on_the_scan_that_admits_it` (row 10): `S/S v01.pdf` (`spreads`) gives `page_flag` spread rows 2 and 5 on its edition; a CBZ beside it none.
  - `derive/tests.rs` `a_scan_leaves_a_pdf_works_direction_as_it_stands`: after the first derive set `work.reading = 'rtl'` by hand, overwrite the file with `l2r.pdf`'s bytes, scan and derive: still `rtl`.
  - `derive/tests.rs` `two_copies_of_a_pdf_volume_are_both_measured` (Review Focus 5): `P/P v01.pdf` in two directories, one a copy of `colours.pdf` and one of `spreads.pdf`, so the bytes differ: `copies::heights` holds both digests and `unreadable.unmeasured` is empty. (Mirror a copy-set test in `derive/copy_sets/tests.rs`.)
  - `import/tests.rs` `a_scan_writes_a_pdf_editions_spreads_only_where_it_holds_none`: a scan document whose edition has `spreads: [1]`. A new work: spread flag 1. An edition holding spread flag 3: only 3. An edition holding only credit flag 0: spread 1 and credit 0.
  - Rows 9, 10 and Review Focus 2 and 5 assert their PDF facts only where `Format::Pdf.is_readable()`.
- [ ] **Step 2: Run**: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `taiyaku-library` with and without features; `taiyaku-serve` with `--all-features`.
- [ ] **Step 5: Watch red.** `reading` kept at `RightToLeft` → row 9 fails on `A` and `C`; at `LeftToRight` → on `B` and `D`; `reading_of` passing over non-PDF members → Review Focus 2's mixed work fails; `spreads` left empty → row 10 fails; no offset in `edition_spreads` → its test fails; `update_work` writing `reading` under a scan → the direction-stands test fails; the import writing the document's spreads always → the spread-3 edition holds 1 and 3; never → the new work holds none; "holds none" read as no flag of any kind → the credit edition gets no spread; `median_page_height` refusing a PDF by hand → Review Focus 5 fails. Restore each.
- [ ] **Step 6: CHECKS. Commit** `Give a PDF work its direction and a PDF edition its spreads`.

### Task 7: The Library page's count and sentence, and fingerprints

**Files:**
- Modify: `crates/taiyaku-library/src/libraries.rs` (`books`, its doc), `fingerprints.rs` (`due`, L202), `crates/taiyaku-serve/src/libraries_api.rs` (L159–167), `web/src/libraries.ts` (L25), `web/src/LibraryPage.tsx` (L1314–1325)
- Test: `libraries/tests.rs`, `fingerprints/tests.rs`, `libraries_api/tests.rs` (its `a1.pdf` rows ~L304), `web/tests/LibraryPage.test.tsx`

**Interfaces:**
- Produces: `books` counts `pdf` only while `!Format::Pdf.is_readable()`. Each library in the list's JSON gains `"reads_pdf": Format::Pdf.is_readable()`; `Library.reads_pdf: boolean` in `libraries.ts`. The sentence's count words are `'fixed-layout EPUB file'`/`'fixed-layout EPUB files'` where `reads_pdf`, else as now. `due` passes over `Format::Pdf` beside the `PAGED` test.

**Setup:** the worktree has no `web/node_modules`: `pnpm -C $WT/web install --frozen-lockfile` (a real install, never a symlink); if a test needs `crates/taiyaku-wasm/pkg`, build it as `README.md` says.

- [ ] **Step 1: Write the failing tests.**
  - `libraries/tests.rs` `books_counts_a_pdf_only_where_this_build_reads_none`: a directory holding one PDF row and one `epub-fixed` row: `books` is 1 where PDFs are read, 2 otherwise.
  - `libraries_api/tests.rs`: each library's `reads_pdf` equals `Format::Pdf.is_readable()`; the existing `books` expectations over `a1.pdf`… follow it.
  - `fingerprints/tests.rs` `a_pdf_unit_is_never_due` (spec row 13): a library matching by content holding a scanned PDF and a zip: `due` lists the zip and not the PDF.
  - `LibraryPage.test.tsx`: with `works: 0, books: 2, reads_pdf: true` the page reads "its scans found 2 fixed-layout EPUB files"; with `reads_pdf: false`, "2 PDF or fixed-layout EPUB files".
- [ ] **Step 2: Run**: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `taiyaku-library` and `taiyaku-serve` with and without features; `pnpm -C $WT/web run lint`, `pnpm -C $WT/web run typecheck`, and `LibraryPage.test.tsx` alone through `./node_modules/.bin/vitest run --reporter=default` in `web`.
- [ ] **Step 5: Watch red.** `books` counting `pdf` always → its test fails in a PDF build; the `due` filter dropped → `a_pdf_unit_is_never_due` fails; the sentence ignoring `reads_pdf`, both ways → each web case fails once. Restore each.
- [ ] **Step 6: CHECKS. Commit** `Count and name only the books a build cannot read, and fingerprint no PDF`.

### Task 8: The render tag in keys and `ETag`s, and the sweep

**Files:**
- Modify: `crates/taiyaku-serve/src/cover.rs` (the tag; `cache_path`, `thumb_cache_path`, `page_cache_path`, `tile_key`, `page_key`, `cover_version`, `tile_version` and their `_at` forms take it), `routes.rs` (`page_etag` and its callers, the `?v=` checks at L1077 and L1289), `opds.rs` (`stream_page`, covers), `library_api.rs` (`cover_address`), `cache_sweep.rs` (`key`), and every other caller the compiler names
- Test: `cover/tests.rs`, `cache_sweep/tests.rs`, `routes/tests.rs`

**Interfaces:**
- Consumes: Task 2's installer; `PAGED` (Task 4).
- Produces: `pub(crate) fn render_tag(member_path: &str) -> Option<String>` and `fn render_tag_at(member_path: &str, signature: Option<&str>) -> Option<String>`: `Some("x" + the first 8 lowercase hex digits of the signature's sha256)` where the path ends `.pdf` in any case and the signature is `Some`; `render_tag` passes `taiyaku_read::reader_signature("pdf")`. Each key function above gains a last parameter `tag: Option<&str>` and, where `Some`, ends its name or version with `-{tag}`, before `.jpg` for a file; `page_etag(sha256, offset, long_edge, variant, tag)` too, its full-size form included (`{sha256}-p{offset}-x…`). `page_version_suffix` and `tile_version_suffix` stay untagged. Callers take the tag from the member they located (`render_tag(&member.path)`). The sweep's `key` reads a `.jpg` stem ending `-x` and 8 lowercase hex digits as the stem without it.

- [ ] **Step 1: Write the failing tests.**
  - `cover/tests.rs` `a_pdf_members_keys_carry_its_renderers_tag` (row 11, first half): `render_tag_at("v/a.pdf", Some("s1")) != render_tag_at("v/a.pdf", Some("s2"))`, each `x` and 8 hex digits; `v/a.PDF` is tagged; `v/a.cbz`, a PDF named `v/a.bin` (Review Focus 4) and a `None` signature are not; each key and version with a tag ends with it and differs from the untagged one.
  - `cache_sweep/tests.rs` `the_sweep_reads_a_tagged_name` (row 11, second half): tagged page, tile and cover names give their digest; a stem ending `-xZZZZZZZZ` gives `None`; untagged names as before.
  - `routes/tests.rs` `a_pdf_page_is_served_as_its_page_under_a_tagged_etag` (row 2 at the route; mirror the RAR page test ~L1568): a scanned work of `colours.pdf`. For every page, a fitted page's centre pixel is that page's manifest colour; its `ETag` is `page_key(.., Some(tag))` quoted; the full-size `ETag` ends with the tag; a `v` built as the web builds it (`{sha256}-{offset}-{page_version_suffix()}`) is answered `private, no-cache`, the server's tagged `cover_version` the immutable policy. Without the feature: the work is not derived and the test holds the refusal as the RAR test does.
- [ ] **Step 2: Run**: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `taiyaku-serve` with and without features.
- [ ] **Step 5: Watch red.** `render_tag` always `None` → the cover and route tests fail; the sweep's tagged arm dropped → the sweep test fails; the full-size `ETag` left untagged → the route test fails; two pages swapped in `pages.rs`' PDF arm → the route test names the page. Restore each.
- [ ] **Step 6: CHECKS. Commit** `Tag a PDF's cached pages and their ETags with its renderer`.

### Task 9: Downloads, and O861's answer

**Files:**
- Modify: `crates/taiyaku-serve/src/download.rs` (`prepare` L666; the format lookup in `sent_as` L208 becomes `fn format_of(library, path) -> Option<Format>`, used by both)
- Test: `download/tests.rs`, `opds/tests.rs`, `book/tests.rs`

**Interfaces:**
- Produces: `prepare` refuses an edition of several members one of which is a PDF (by `format_of`), after the pass-through check and before any member is described, with `crate::routes::not_found` and the sentence in the pre-flight, `{ordinal}` the member's number in the member route.

- [ ] **Step 1: Write the failing tests.**
  - `download/tests.rs` `a_whole_edition_holding_a_pdf_beside_another_member_is_refused_before_its_body` (row 12): an edition of a CBZ and a PDF member (a document work as `one_member_work` ~L1453 builds one, with two members): 404 with the sentence, no body; the member route still sends the PDF whole as `application/pdf`.
  - `download/tests.rs` `a_one_member_pdf_edition_downloads_as_its_pdf`: a scanned `colours.pdf` work: the edition route sends the file's bytes as `application/pdf`; `opds/tests.rs`: its feed entry's acquisition link is `application/pdf` and `pse:count` is 5 (PDF build; otherwise no work).
  - `book/tests.rs` `the_book_route_refuses_a_pdf_before_reading_any_entry_by_name` (O861): the book image route over a scanned `colours.pdf` work answers the book route's refusal, and `pdf_helpers_started` for the file stays 0.
- [ ] **Step 2: Run**: FAIL (the first) or PASS (the third; record it as the answer O861 asked for).
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `taiyaku-serve` with and without features.
- [ ] **Step 5: Watch red.** The edition planned anyway → the refusal test fails; `sent_as`'s `Pdf` arm dropped → the one-member and feed tests fail; `archive_page` called before `read` in `book.rs` → the O861 test sees a helper start. Restore each.
- [ ] **Step 6: CHECKS. Commit** `Refuse a whole-edition download that would hold a PDF`.

### Task 10: Checks on real material

**Not committed.** Evidence under `$EV/t10/`; copies and server under `$SC/pr2-library/` and `$SC/pr2-server/`. `/mnt/daveynet/nfs/media 1` is read-write: only read it, with `cp`, never `ln`, never a scan or a server over it.

- [ ] **Step 1: Material.** Copy from the NAS (paths from `$SC/nas-pdfs.tsv`, whose separator is the two characters `\t`): `Comics/Collected/Calvin and Hobbes/The Complete Calvin & Hobbes.pdf` (the largest, 604 MiB), `Comics/Webcomics/xkcd/xkcd-volume0-high.pdf` (near-square pages), both `Comics/Collected/Interdimensional/` volumes (a series of two), `Books/Game Art & Companions/Ulrich Merkl/Dinomania (Fantagraphics Books)/…` (an art book), `Books/Programming Books/Git/ProGit.pdf` (born digital), one Nintendo Power player's guide of 100–130 MiB; then the fixtures `r2l.pdf` and `spreads.pdf`, and a second `ProGit.pdf` in another directory with one byte appended after `%%EOF` (a copy set whose bytes differ). `$EV/t10/material.md`: each file's sha256, size and NAS path. Look for `/R2L` with `qpdf --json` over the copies and record the answer; the fixture stands in where none declares it.
- [ ] **Step 2: Server.** Load under 32; `cargo build --release --manifest-path $WT/Cargo.toml -p taiyaku-cli --features rar-libarchive,pdf-hayro`, the binary copied into `$SC/pr2-server/`; the web built into `$SC/pr2-server/dist`; a copy of `/home/davey/temp/manga-test/library.db` (its account `local`, password `pw`; root 1 paused), as the memory "UI work: prototype on a live server" gives the recipe. `library scan --add $SC/pr2-library --root $SC/pr2-library`, timed, its stderr kept. Check the port before `serve` on 127.0.0.1:4399 (another if taken); log in with an `origin` header.
- [ ] **Step 3: Read.** At 1440 × 900 and 390 × 844, through the chrome-devtools MCP: every work opens and pages turn; the strip's tiles draw; the Library grid's covers, timed from cold; a spread shown whole in two-page mode (`spreads.pdf`, xkcd, Dinomania); `r2l.pdf` read right to left; one page of three files beside `pdftoppm`'s render of it, by eye; how the directories became series. A one-member download by `curl`: its sha256 is the file's, its type `application/pdf`. The copy set: the derive report names nothing unmeasured, and both digests have a height.
- [ ] **Step 4: Time and memory.** On the Calvin and Hobbes copy: a cold first page (no helper yet) and a warm next page, the time to a fitted page's last byte. A poller every 200 ms over the server and its helpers (`/proc/<pid>/status` `VmRSS`, `VmHWM`), while paging it and two other files: peak at the default budget, then again after a restart with `--pdf-memory 256M` (that file's helper then exceeds the budget, so each turn reloads it, O860: time a turn).
- [ ] **Step 5:** `$EV/t10/measurements.md`: every figure with the log or screenshot it comes from, and anything surprising as a finding. Stop the server by PID (`ss -lptn 'sport = :4399'`, then `/proc/<pid>/exe`), and check the port is free.

### Task 11: The docs, and the final gate

**Files:** the spec, `docs/status.md`, `docs/notes.md`, `README.md`. Every figure written here comes from `$EV/t10/measurements.md` or a gate log.

- [ ] **Step 1: The spec.** For each departure the owner approved: §5 (the full-size tag; the client-built `v`), §8 (the layout read with the count and stored; spreads per file), §11 (`reads_pdf`), "Left to the builder" (`signature.rs`'s callers; the refusal's status and words), and "The two PRs", PR 2 as built.
- [ ] **Step 2: `docs/status.md`.** Close O861 in five parts if Q3 was yes (row, annotation, its bullet, the "N are now closed — leaving M" sentence regenerated from the table, the "What remains" line); open O886 if Q2 was answered so (row, bullet, count words), sited at `web/src/assetVersion.ts`'s `assetVersion` and `session.rs`' `me_body`. The paragraph ending "Fixed-layout EPUBs and PDFs are still counted as not yet readable" says a build with `pdf-hayro` reads PDFs as page images. Recount with `grep -c '^| O[0-9]' docs/status.md` and `grep -c '^| O[0-9]* | \[x\]' docs/status.md`; every edited row has six `|`. Set both test-count sites from a full `cargo nextest run --workspace --all-features` log (`grep -nE '[0-9]{4} tests|of the [0-9]{4}' docs/status.md`).
- [ ] **Step 3: `docs/notes.md`**, a section "PDF reading PR 2: the system (2026-12-…)": the departures as ruled, the migration and the stamp it frees, the test hooks, Task 10's figures each with its log, and the correction to "What PR 2 needs to know" (`signature.rs`).
- [ ] **Step 4: `README.md`.** "Members may be…" (L556): a PDF, in a build with `pdf-hayro` (the container image is one), read as page images; a PDF member downloads whole, and an edition holding one beside other members downloads member by member. The PDF paragraph (L718) changes only where Task 10 contradicts it.
- [ ] **Step 5: The gate.** Wait until no other taiyaku heavy job runs (`pgrep -a cargo-mutants`, another worktree's `check-all.sh`) and the load is under 32. `env -C $WT -u TAIYAKU_CORPUS scripts/check-all.sh >| $EV/t11/gate.log 2>&1`, then on its own line `echo "exit=$?" >| $EV/t11/gate.exit`; never through `tail`. Quote the `all green` line and the exit status, or name what is NOT MEASURED. A browser-project case on the known-flaky list: rerun that project whole before suspecting the branch.
- [ ] **Step 6: Commit** `Docs for PDF reading PR 2` (with `closes O861` in the PR title only if Q3 was yes).

## Tests that fail first (PR 2's rows of the spec's table)

| Test | Defect | Task |
|---|---|---|
| A scan of a directory holding a generated PDF derives a work with the right page count | drop the `PAGED` entry | 4 |
| Page *n* is served as an image of page *n*'s colour, for every *n* (at the route) | swap two pages | 8 |
| A PDF work reads left to right; one whose members declare `/R2L` reads right to left | keep the constant | 6 |
| A PDF edition's landscape pages are flagged spreads on the scan that admits it | leave `spreads` empty | 6 |
| A tagged cache key differs between two reader signatures, and the sweep parses it | drop the tag; drop the `key()` arm | 8 |
| A multi-member download holding a PDF is refused before the body | let it plan | 9 |
| A PDF unit is not due for fingerprinting | drop the filter | 7 |
| The page count at scan comes from a helper | leave PDFs uncounted at the scan (O862 proved "open in process" at `count_member_pages`) | 4 |
| An open killed at its deadline is not stored as uncounted, and the next scan counts the file | store it as unreadable | 4 |
| An open that dies of memory is stored as unreadable | treat it as passing | 4 |
