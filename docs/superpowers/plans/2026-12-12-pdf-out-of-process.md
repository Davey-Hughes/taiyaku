# Drawing PDF pages out of process (O862) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** every call into hayro runs in a helper process, one per open PDF, under a memory and a time limit, with the server keeping the budget, and with every page's bytes and the reader signature unchanged.

**Architecture:** the helper is a function in `taiyaku-read` that the `taiyaku` binary runs under a hidden subcommand, `__pdf-helper`. The server side (`pdf/process.rs`) starts one per file, speaks length-prefixed frames over its stdin and stdout, kills it at a deadline and reads why it died. The document cache keeps its rules but holds a `Reader` per entry, a helper process in production, and adds footprint reservations, a cap of 16 helpers, 4 pages at once and a bounded memory of refusals. `pages.rs` and `page_height.rs` keep their signatures; `count_member_pages` is added for PR 2's scan.

**Tech Stack:** Rust 1.100.0 (floor 1.92), std threads and `std::process`, hayro 0.10.0, `rlimit` 0.12.0 (new, optional, Linux), cargo-nextest, Python 3 standard library for fixtures.

**Spec:** `docs/superpowers/specs/2026-12-12-pdf-out-of-process-design.md` (approved by the owner 2026-12-12), which amends `docs/superpowers/specs/2026-12-09-pdf-reading-design.md` ("the PDF spec") §4, §4.1 and §7. Read both before any task.

**Base:** `835f135a` plus the design's commit `1a5269d0`, branch `pdf-out-of-process`.

## Global Constraints

- `unsafe_code = "forbid"`: the memory limit is set through the `rlimit` crate's safe `setrlimit`.
- One shipped binary, `taiyaku`, run as `99:100` under `debian:trixie-slim`, no cgroup.
- Constants, not settings: drawing allowance **1 GiB**, page deadline **30 s**, concurrent pages **min(available_parallelism, 4)**, helpers **16**. The process base, the parse overhead and the open deadline's formula are provisional until Task 8 measures them.
- Pixels do not change: every fixture page's JPEG is the bytes main drew (Task 1's `drawn.tsv`), and `reader_signature("pdf")` stays `pdf:hayro-0.10.0:r1:jpeg90:1024-2400-4096:q256mp`.
- No caller of `pages.rs`' public functions or `median_page_height` changes; `pdf::open`, `Held::page_count`, `Held::page` and `pdf::page_height` keep their signatures.
- Every test of a limit, a death, a refusal, isolation between files, a count or the pixels runs real helper processes. The cache's bookkeeping tests (budget, waiting, sharing, eviction order, the helper cap, the permits) may use stand-in readers.
- Every test in the design's "Tests that fail first" table, and every Review Focus test, is watched red against its hand-applied defect, then restored; the failure line goes in the task's report and its log in `$EV/tN/`.
- The three page sentences are the design's: "{path}: page {n} took longer than {s} s to draw, so taiyaku stopped it", "{path}: page {n} needed more memory than taiyaku allows a page, so taiyaku stopped it", "{path}: page {n} stopped its reader unexpectedly". `{s}` is the deadline's `as_secs_f64()` with `{}` (30 → `30`, 0.2 → `0.2`).
- A build without `pdf-hayro` has no helper and refuses a PDF as main does; `taiyaku-cli` holds no `cfg` of its own.
- Comments hold the why: no dates, commits, PR numbers or history (`node scripts/check-comments.mjs` fails them, caps a comment block at 8 lines and holds each crate's comment share to `scripts/comment-budget.json`). A comment may name an O-number or a spec section.
- No attribution trailers. One commit per task, never `--amend`. Do not touch the main checkout at `/home/davey/projects/taiyaku`.

**Commands.** The shell is zsh with `noclobber` (start a log with `>|`), and `cd` is zoxide: pass paths, never `cd`. Check `/proc/loadavg` before a build; other lanes share the machine.

```sh
WT=/home/davey/projects/taiyaku/.claude/worktrees/pdf-out-of-process
EV=/home/davey/.local/state/agents/taiyaku/pdf-reading-pr2/evidence
export CARGO_TARGET_DIR=/home/davey/.local/state/agents/taiyaku/pdf-reading-pr2/scratch/target
export NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8
# one crate, whole, as the per-task check (never a single file):
cargo nextest run --manifest-path $WT/Cargo.toml -p taiyaku-read --all-features >| $EV/tN/read.log 2>&1
echo "exit=$?" >| $EV/tN/read.exit
# one test, for red/green:
cargo nextest run --manifest-path $WT/Cargo.toml -p taiyaku-read --all-features -E 'test(=pdf::process_tests::NAME)'
cargo clippy --manifest-path $WT/Cargo.toml --workspace --lib --bins --all-features -- -W clippy::pedantic -A clippy::too_many_lines -D warnings
node $WT/scripts/check-comments.mjs
```

## Decisions this plan makes (the design left them to the builder)

1. **How tests find a real helper.** A unit test's helper is its own test binary, re-executed: `current_exe()` with `--exact pdf::process_tests::helper_process --ignored --nocapture --test-threads=1 -q` and `TAIYAKU_PDF_HELPER_TEST=1`, where `helper_process` is an `#[ignore]`d test that runs the helper when the variable is set. Under `cfg(test)` this is `taiyaku-read`'s default helper command. libtest prints `\nrunning 1 test\n` first, so the server reads past at most 4096 bytes before the helper's hello line. `taiyaku-cli`'s integration tests run the shipped binary, `env!("CARGO_BIN_EXE_taiyaku") __pdf-helper`, which also proves jemalloc under the limit. No `taiyaku-library` or `taiyaku-serve` test reaches a PDF page in this PR (`Format::PAGED` holds no PDF until PR 2); PR 2 adds a `test_support` installer and an entry macro on the same re-exec (Task 9 records this in the PDF spec's PR 2 list). The spike (`scratch/SPIKES.md`, `spike-reexec`) showed the re-exec works under `cargo test` and `cargo nextest run`; that `--lib` runs build no `[[bin]]`; that `CARGO_BIN_EXE_*` is unset at a unit test's runtime; and that cargo 1.100 puts the test binary under `target/debug/build/<pkg>/<hash>/out/`, so a path guessed beside it fails. A helper reached this way runs the code under test, never a stale binary.
2. **The memory limit is `RLIMIT_DATA`, set by the `rlimit` crate** (0.12.0, MIT, depends on `libc` only, already locked), optional under `pdf-hayro` and called only on Linux. `spike-rlimit` showed both `RLIMIT_DATA` and `RLIMIT_AS` abort an over-limit allocation in a jemalloc binary with background threads (exit 134, SIGABRT, stderr `memory allocation of N bytes failed`); `RLIMIT_DATA` starts lower (26.9 MB idle against 39.8 MB of address space) and counts only writable private memory, and jemalloc keeps `VmData` at its peak, so a helper's `VmData` reads as its high-water mark. No licence page entry (the page lists fonts, hayro with the works it carries and libarchive, not ordinary MIT crates such as `tikv-jemallocator`), and no `deny.toml` change: the advisories workflow checks the new crate on CI (`cargo-deny` is not installed here).
3. **Frames** (below, Task 2), the subcommand name `__pdf-helper`, and a hello line carrying the build's version and reader signature, so a helper from another build is refused rather than misread.
4. **Telling deaths apart.** Killed by the server at a deadline: time. Exited on SIGABRT with `memory allocation of ` in the last 4 KiB of its stderr: memory. Anything else: other. The helper's stderr is piped, forwarded line by line to the server's stderr as `taiyaku: PDF reader for {path}: {line}`, and its tail kept.
5. **The open deadline**: `30 s + 64 s per GiB of file` until Task 8 measures; the spawn, the hello and the open all count against it.
6. **A failed open is remembered for page reads only.** `count_member_pages` (the count PR 2's scan will call) always tries again and forgets the memory when it succeeds, so in a running server the next scan counts a file a busy disk failed. Without this, the design's in-memory memory of failed opens would keep the next scan failing until a restart.
7. **The scan's wiring is PR 2's.** This PR adds `taiyaku_read::count_member_pages` and `CountFailure { Unreadable, TryLater }` and proves the design's three scan rows at that call; `scan::pages_of` cannot reach a PDF until `PAGED` admits one, so a `TryLater` branch there would be untestable. Task 9 adds it to the PDF spec's PR 2 list.
8. **Fixtures for slow and large on demand**: `slow.pdf` (5,000,000 `q Q` pairs on page 2) and `heavy.pdf` (one 4096 × 4096 image on page 2), with each test lowering its own cache's limit. No test-only hook. A page deadline of 0.2 s against page 2's ~5 s in a debug build, and an allowance of 64 MiB against heavy page 2's ~380 MB, leave margins of about 25× and 6× (`spike-rlimit`: 3.3 s for 3,000,000 pairs, and 380 MB for the image page; Task 1 measures the fixtures themselves).

## Review Focus

1. **A helper killed by something other than taiyaku** (the host's OOM killer, an abort that is not an allocation failure) gets "stopped its reader unexpectedly", never the memory or the time sentence. Test in Task 3.
2. **Requests queued behind the page that kills its helper** are served by a fresh helper for the same file, which opens it again; they are not refused. Test in Task 6.
3. **A file renamed over between the server's stamp and the helper's open** is refused for that request as `TryLater`, nothing is remembered, and a request under the new stamp reads the new file. Test in Task 3.
4. **A helper that cannot start, never says hello, or says another build's hello** fails the open as `TryLater` within the open deadline, and nothing hangs. Test in Task 3.
5. **A library with many bad pages** keeps the remembered refusals bounded: past the bound the oldest is forgotten first. Test in Task 7.

---

## File structure

| File | Responsibility |
| --- | --- |
| `crates/taiyaku-read/src/pdf.rs` | the page rules (unchanged), `Limits`, `draw_page` and `measure_height` (moved out of `Held`), the `Reader` trait, `Documents` with footprints, the helper cap, per-instance permits and the remembered refusals, `Held`, `open`, `count`, `page_height` |
| `crates/taiyaku-read/src/pdf/frames.rs` (new) | the hello line and the frames, both directions |
| `crates/taiyaku-read/src/pdf/helper.rs` (new) | the helper process: limit, open, job loop, exit on stdin's end |
| `crates/taiyaku-read/src/pdf/process.rs` (new) | the server's side of one helper: `HelperCommand`, `Helper`, deadlines, deaths, stderr; `HelperReader` |
| `crates/taiyaku-read/src/pdf/remembered.rs` (new) | the bounded memory of refused pages and failed opens |
| `crates/taiyaku-read/src/pdf/tests.rs` | existing tests; cache bookkeeping over stand-in readers; frames' round trip |
| `crates/taiyaku-read/src/pdf/process_tests.rs` (new) | real-helper tests and the `helper_process` entry |
| `crates/taiyaku-read/src/index_cache.rs` | `FileStamp::to_bytes`, `FileStamp::from_bytes` |
| `crates/taiyaku-read/src/pages.rs`, `src/lib.rs` | `count_member_pages`, `CountFailure`, `run_pdf_helper` |
| `crates/taiyaku-read/src/test_support.rs` | `draw_pdf_page_with` |
| `crates/taiyaku-read/fixtures/pdf/` | `make.py` gains `heavy.pdf` and `slow.pdf`; `drawn.tsv` (main's page bytes) |
| `crates/taiyaku-read/Cargo.toml`, `Cargo.lock` | `rlimit` |
| `crates/taiyaku-cli/src/main.rs`, `tests/cli.rs` | the hidden subcommand and its tests |
| docs (Task 9) | the PDF spec, `docs/status.md`, `README.md`, `docs/notes.md` |

---

### Task 1: Fixtures, and main's pages on record

**Files:**
- Modify: `crates/taiyaku-read/fixtures/pdf/make.py` (two builders beside `over_cap`, and `main`)
- Create: `crates/taiyaku-read/fixtures/pdf/heavy.pdf`, `slow.pdf`, their `.manifest`s, `drawn.tsv`
- Test: `crates/taiyaku-read/src/pdf/tests.rs`

**Interfaces:**
- Produces: `heavy.pdf` and `slow.pdf` through `test_support::pdf_fixture`; `drawn.tsv`, lines `<file>\t<page from 1>\t<sha256 hex>` or `<file>\t<page>\trefused\t<text after "{path}: ">`, covering every page of the 20 fixtures main has; `fn drawn_on_main() -> Vec<(String, usize, Drawn)>` in `pdf/tests.rs`, `enum Drawn { Jpeg(String), Refused(String) }`.

- [ ] **Step 1: Record main's pages.** On the unchanged tree, with a throwaway test (not committed) that calls `member_page` for every page of every fixture, write `drawn.tsv` sorted by file then page. Run it twice; the two files must be byte-identical (`cmp`), or stop and report which page differs.
- [ ] **Step 2: Add the fixtures to `make.py`.** `heavy.pdf`: three 600 × 800 pt pages; pages 1 and 3 draw an 8 × 8 Flate RGB image of one colour over the whole page (served 768 × 1024); page 2 is 1000 × 1000 pt and draws a 4096 × 4096 Flate image of one colour over the whole page (served 4096 × 4096, 16,777,216 pixels, under the cap). `slow.pdf`: pages 1 and 3 as `heavy.pdf`'s; page 2, 1000 × 1000 pt, a Flate content stream of `q Q\n` 5,000,000 times then one small filled rectangle (served 2400 × 2400). Manifests give `pages 3`, each page's `size`, and the colours of pages 1 and 3 (give the two pages different colours, so a swap shows). Regenerate into an empty directory and copy, as the module's doc says.
- [ ] **Step 3: Write the tests.** `every_fixture_is_the_file_its_manifest_names` expects 22. New `every_fixture_page_is_the_jpeg_main_drew`: for each `drawn.tsv` line, `member_page(path, page - 1)`'s sha256 equals the recorded hex, or its error equals `format!("{}: {text}", path.display())`; assert the file lists at least one page per fixture main had, and run the fixtures on four threads so the test stays under nextest's 30 s mark. New `heavy_and_slow_read_at_their_manifest_sizes`: pages 1 and 3 of each read at their size and colour (page 2 is left to Tasks 3 and 6, since drawing it whole takes seconds in a debug build).
- [ ] **Step 4: Run and watch red.** Run the crate; all pass. Hand-apply "swap two pages in `member_page`" (read `i ^ 1` in `Held::page`'s caller in `pages.rs`): `every_fixture_page_is_the_jpeg_main_drew` fails naming a page; restore; `git diff --stat` shows only this task's files. Log the debug time of heavy page 2 and slow page 2 in process (a throwaway run) to `$EV/t1/times.log`: Decision 8's margins hold if each is ≥ 3 s.
- [ ] **Step 5: Commit** `Record main's PDF pages and add slow and heavy fixtures`.

### Task 2: Frames, the stamp, and the helper process

**Files:**
- Create: `src/pdf/frames.rs`, `src/pdf/helper.rs`, `src/pdf/process.rs`, `src/pdf/process_tests.rs`
- Modify: `src/pdf.rs` (`Held::page`'s body and `page_height`'s measuring move into `draw_page` and `measure_height`; `mod` lines), `src/index_cache.rs`, `src/lib.rs`, `crates/taiyaku-read/Cargo.toml`, `Cargo.lock`
- Test: `src/pdf/tests.rs` (frames), `src/pdf/process_tests.rs`

**Interfaces:**
- Consumes: Task 1's fixtures and `drawn_on_main()`.
- Produces:
  - `pdf::Limits { page_deadline: Duration, open_deadline_base: Duration, open_deadline_per_gib: Duration, drawing_allowance: u64, process_base: u64, parse_overhead_percent: u64, helpers: usize, pages_at_once: usize }`, `Limits::DEFAULT` = 30 s, 30 s, 64 s, 1 GiB, 48 MiB, 25, 16, 4; `fn footprint(&self, size: u64) -> u64` (= size + size × percent / 100 + process_base, saturating), `fn memory_limit(&self, size: u64) -> u64` (= footprint + drawing_allowance), `fn open_deadline(&self, size: u64) -> Duration`, `fn permits(&self) -> usize` (= min(available_parallelism, pages_at_once), at least 1).
  - `pdf::draw_page(doc: &dyn Document, path: &Path, index: usize) -> Result<Vec<u8>, String>` (the JPEG, or the page's own refusal sentence, as `Held::page` made them, with no permit); `pdf::measure_height(doc: &dyn Document, index: usize) -> Option<u32>`.
  - `FileStamp::to_bytes(&self) -> Vec<u8>`, `FileStamp::from_bytes(bytes: &[u8]) -> Option<FileStamp>` (`cfg(pdf)`).
  - `frames::{Request, Reply, NotOpened, hello, write_request, read_request, write_reply, read_reply, MAX_FRAME}`.
  - `helper::run() -> !`; `taiyaku_read::run_pdf_helper() -> !` (`#[doc(hidden)]`; without `cfg(pdf)` it prints "taiyaku: this build of taiyaku reads no PDF (it was built without the pdf-hayro feature)" to stderr and exits 1).
  - `process::HelperCommand::{shipped() (current_exe() + "__pdf-helper"), new(program: PathBuf, args: Vec<OsString>), this_test_binary() (cfg(test))}`, `process::helper_command() -> HelperCommand` (`this_test_binary` under `cfg(test)`, else `shipped`).
  - `process::Helper::open(command: &HelperCommand, path: &Path, stamp: FileStamp, limits: &Limits) -> Result<(Helper, usize), OpenFailure>`, `Helper::page(&mut self, path: &Path, index: usize, deadline: Duration) -> Result<Vec<u8>, JobFailure>`, `Helper::height(&mut self, path: &Path, index: usize, deadline: Duration) -> Result<Option<u32>, JobFailure>`, `Helper::pid(&self) -> u32`; `enum OpenFailure { Unreadable(String), TryLater(String) }`, `enum JobFailure { Refused(String), Stopped(String) }`; `#[cfg(test)] process::helpers_started(path: &Path) -> usize`.

**The frames** (this plan is their first statement). After the hello, each frame is a `u32` little-endian length N (at most `MAX_FRAME`, 64 MiB), then N bytes: a tag byte and its body. Integers are little-endian.

| Direction | Tag | Body |
| --- | --- | --- |
| helper → server, first | hello | the line `taiyaku-pdf-helper {taiyaku-read's CARGO_PKG_VERSION} {pdf::signature()}\n`, not framed |
| server → helper | `O` open | `u64` memory limit (0: none), `u32` stamp length, `FileStamp::to_bytes`, then the path's bytes (`OsStr` as bytes) |
| server → helper | `P` page | `u32` index from 0 |
| server → helper | `H` height | `u32` index from 0 |
| helper → server | `C` opened | `u32` page count |
| helper → server | `N` not opened | `u8` kind (1 password, 2 unreadable, 3 no pages, 4 changed), then the sentence, UTF-8, with its path |
| helper → server | `J` drawn | the JPEG |
| helper → server | `R` refused | the page's sentence, UTF-8 |
| helper → server | `Y` height | `u8` 0 or 1, then `u32` |

**The helper** writes the hello, then its main thread only reads frames from stdin and hands them to one worker thread; at stdin's end it calls `std::process::exit(0)` at once, mid-job if need be. The worker takes the open first: it sets `RLIMIT_DATA` (soft and hard) to the memory limit on Linux before it reads the file, opens the path, answers `N` kind 4, "{path}: changed while taiyaku opened it", when `FileStamp::of_file` differs from the stamp sent, reads the file whole, opens it through `backend()` inside `guarded` and answers `C` or `N` with the sentences `Documents::hold` gives now. Then `P` → `draw_page` (`J` or `R`), `H` → `measure_height` (`Y`), one at a time.

**The server's side** spawns the command with stdin, stdout and stderr piped and the environment inherited (coverage profiles ride on it), reads past at most 4096 bytes before the hello, refuses a hello other than its own `frames::hello()`, sends `O` with `limits.memory_limit(stamp.len())`, and reads replies on a reader thread that forwards frames over a channel. `Drop` closes stdin and waits up to 5 s before `kill` and `wait`: a helper that exits on its own writes its coverage profile, and a killed one does not.

- [ ] **Step 1: Write the failing tests.** In `pdf/tests.rs`: `every_frame_reads_back_as_written` (each `Request` and `Reply` variant, a stamp from a real file, a path with a non-UTF-8 byte; a frame over `MAX_FRAME` is an error) and `a_stamp_reads_back_from_its_bytes` (two files' stamps differ, each round-trips, a cut byte string is `None`). In `process_tests.rs`: the `helper_process` entry; `a_helper_counts_and_draws_as_main_did` (`Helper::open` on `colours.pdf` → 5; every page's sha256 equals `drawn_on_main()`'s; `height` of each page equals the manifest's served height; `helpers_started` rose by 1); `a_helper_exits_when_its_stdin_closes_mid_draw` (send `P` for `slow.pdf` page 2, wait 100 ms, drop the server's side: the process is gone within 1 s, checked by `/proc/{pid}` vanishing; a debug draw takes ~5 s).
- [ ] **Step 2: Run them**: compile errors or FAIL for each.
- [ ] **Step 3: Implement** the interfaces above, `rlimit = { version = "0.12.0", optional = true }` added to `pdf-hayro`'s list, and `Held::page` and `page_height` calling `draw_page` and `measure_height` in process for now (the permit stays in `Held`).
- [ ] **Step 4: Run the crate**: all pass. Print a helper's `VmData` after `C` (read `/proc/{pid}/status`) for `colours.pdf` in this debug test binary to `$EV/t2/test-helper-base.log`; Tasks 3 and 6 size their limits on it.
- [ ] **Step 5: Watch red.** "Exit only between jobs" (the main thread waits for the worker before `exit`): `a_helper_exits_when_its_stdin_closes_mid_draw` fails. "Swap `P`'s index by one in the helper": `a_helper_counts_and_draws_as_main_did` fails. Restore each.
- [ ] **Step 6: Clippy (pedantic), `check-comments.mjs`, commit** `Run PDF pages in a helper process`.

### Task 3: Deadlines, deaths and failed opens

**Files:**
- Modify: `src/pdf/process.rs`
- Test: `src/pdf/process_tests.rs`

**Interfaces:**
- Consumes: Task 2's `Helper`, `Limits`, fixtures.
- Produces: `Helper::page`/`height` return `JobFailure::Stopped(sentence)` when the helper dies or is killed, and the `Helper` is spent; `Helper::open` returns `OpenFailure::Unreadable` for a password, a parse failure, no pages and a memory death ("{path}: not a readable PDF: opening it needed more memory than taiyaku allows"), and `OpenFailure::TryLater` for a changed file, a deadline kill ("{path}: took longer than {s} s to open, so taiyaku stopped it"), any other death ("{path}: stopped its reader unexpectedly while it opened"), a command that will not start ("{path}: taiyaku could not start its PDF reader: {cause}") and a foreign hello ("{path}: the PDF reader taiyaku started is from another build").

- [ ] **Step 1: Write the failing tests**, each on its own `Helper` with `Limits` lowered as named. Size `process_base` in these tests from `$EV/t2/test-helper-base.log` so that a small page fits with at least 4× room:
  - `a_page_past_its_deadline_is_stopped_with_the_time_sentence`: `slow.pdf` page 2, deadline 0.2 s → `Stopped("{path}: page 2 took longer than 0.2 s to draw, so taiyaku stopped it")`.
  - `a_page_past_the_memory_limit_is_stopped_with_the_memory_sentence`: `heavy.pdf`, `drawing_allowance` 64 MiB → page 1 reads, page 2 → the memory sentence.
  - `a_helper_killed_from_outside_stopped_unexpectedly` (Review Focus 1): during `slow.pdf` page 2 the test runs `kill -KILL {pid}`, and on a second helper `kill -ABRT {pid}`; both → "{path}: page 2 stopped its reader unexpectedly".
  - `an_open_past_its_deadline_is_try_later`: `open_deadline_base` and `_per_gib` zero → `TryLater` with the open-time sentence.
  - `an_open_out_of_memory_is_unreadable`: a copy of `colours.pdf` with 8 MiB of spaces appended, `process_base`, `parse_overhead_percent` and `drawing_allowance` zero → `Unreadable` with the memory cause; the same copy under `Limits::DEFAULT` opens with 5 pages (the control).
  - `a_file_changed_before_the_helper_opened_it_is_try_later` (Review Focus 3): stamp a copy, overwrite it with `boxes.pdf`'s bytes, open with the old stamp → `TryLater("{path}: changed while taiyaku opened it")`; with the new stamp it opens with `boxes.pdf`'s count.
  - `a_reader_that_will_not_start_or_greet_is_try_later` (Review Focus 4): `HelperCommand::new("/nonexistent/taiyaku")`; `sh -c 'cat >/dev/null'` with a 1 s open deadline (returns within 3 s); `sh -c 'printf "taiyaku-pdf-helper 0.0.0 other\n"; cat >/dev/null'`: each `TryLater` with its sentence.
- [ ] **Step 2: Run them**: FAIL.
- [ ] **Step 3: Implement** the deadline (a `recv_timeout` on the reply channel; at the deadline `kill`, `wait`, and the time sentence), the stderr forwarder with its 4 KiB tail, and the classification of Decision 4. A `TryLater`'s sentence names no cause the user could act on wrongly: a deadline or start failure is the machine's, not the file's.
- [ ] **Step 4: Run the crate**: all pass.
- [ ] **Step 5: Watch red.** "No deadline" (never time out) → the time test fails. "No rlimit in the helper" (skip the `setrlimit` call) → the memory test fails. "Every SIGABRT is memory" → the outside-kill test fails at `-ABRT`. "Treat a memory death at open as passing" (`TryLater`) → the open-memory test fails. "Store a deadline kill at open as unreadable" → the open-deadline test fails. "No stamp check in the helper" → the changed-file test fails. Restore each.
- [ ] **Step 6: Clippy, comments, commit** `Stop a PDF helper at its limits and say why`.

### Task 4: The shipped binary runs the helper

**Files:**
- Modify: `crates/taiyaku-cli/src/main.rs` (`main`, first lines), `crates/taiyaku-read/src/test_support.rs`
- Test: `crates/taiyaku-cli/tests/cli.rs`

**Interfaces:**
- Consumes: `run_pdf_helper`, `process::Helper`, `Limits`.
- Produces: `taiyaku __pdf-helper`; `test_support::draw_pdf_page_with(program: &Path, args: &[&str], pdf: &Path, index: usize, drawing_allowance: u64) -> Result<Vec<u8>, String>` (`cfg(pdf)`: `Helper::open` with that command and `Limits::DEFAULT` but the allowance, then one page; any failure's sentence as the `Err`).

- [ ] **Step 1: Write the failing tests** in `cli.rs`, `#[cfg(feature = "pdf-hayro")]` unless named: `the_binary_draws_a_pdf_page_as_main_did` (`colours.pdf` page 1 through `CARGO_BIN_EXE_taiyaku __pdf-helper` has `drawn.tsv`'s sha256); `the_binary_holds_a_page_to_its_memory_limit` (`heavy.pdf` page 2 at a 64 MiB allowance → the memory sentence, under jemalloc); `the_helper_starts_whatever_the_pdf_budget_says` (with `TAIYAKU_PDF_MEMORY=0`, the binary still writes the hello line); `the_usage_never_names_the_helper` (no arguments and `--help`: no `__pdf-helper` on stdout or stderr; every build); `#[cfg(not(feature = "pdf-hayro"))] a_build_without_pdf_runs_no_helper` (exit 1, the refusal on stderr).
- [ ] **Step 2: Run** `cargo nextest run -p taiyaku-cli --all-features -E 'test(/pdf|helper|usage/)'`: FAIL.
- [ ] **Step 3: Implement**: `main` calls `taiyaku_read::run_pdf_helper()` when the first argument is `__pdf-helper`, before `jxl::register`, the `--help` check and the budget check; usage untouched.
- [ ] **Step 4: Run** `taiyaku-cli` whole with `--all-features`, and once without features: all pass.
- [ ] **Step 5: Watch red.** "Dispatch after the budget check" → the budget test fails. "Drop the `setrlimit` call" → the memory test fails (proving the limit holds under jemalloc). Restore each.
- [ ] **Step 6: Commit** `Run the PDF helper from the taiyaku binary`.

### Task 5: The cache holds readers

**Files:**
- Modify: `src/pdf.rs` (`Documents`, `State`, `Entry`, `Held`, the render limit), `src/pdf/tests.rs` (the stand-in `Blank` becomes a `Reader`)

**Interfaces:**
- Consumes: `Limits`, `JobFailure`, `OpenFailure`, `draw_page`, `measure_height`.
- Produces:
  - `pdf::Reader: Send { fn page_count(&self) -> usize; fn page(&mut self, index: usize) -> Result<Vec<u8>, JobFailure>; fn height(&mut self, index: usize) -> Result<Option<u32>, JobFailure>; }`.
  - `type Opener<'a> = dyn Fn(&Path, FileStamp, &Limits) -> Result<Box<dyn Reader>, OpenFailure> + 'a`.
  - `Documents::new(budget: u64, limits: Limits)`, `hold(self: &Arc<Self>, path: &Path, stamp: FileStamp, opener: &Opener<'_>) -> Result<Held, OpenFailure>`, `set_budget`, `set_limits(&self, limits: Limits)`; test accessors `len`, `waiting`, `oversized_waiting`.
  - `Held` keeps `page_count` and `page(path, index) -> Result<Page, String>`; adds `height(&self, index: usize) -> Option<u32>`. A job locks its entry's reader first, then takes one of the cache's own `limits.permits()` permits (the process-wide `limit()` goes).
  - A temporary `Inline` reader (a parsed `Document` driven by `draw_page` and `measure_height`) keeps production in process until Task 6 removes it.

Rules: a load reserves `limits.footprint(size)`, not the size; an entry, loading or loaded, counts as a helper, and a load that would make more than `limits.helpers` stops the least recently used idle entry or waits; the rest of `hold` and `release` stand. Readers let go are dropped after the state lock is released, since dropping a helper waits for it to exit.

- [ ] **Step 1: Write the failing tests** (stand-ins whose `Drop` logs their name to a shared list, and whose `page` counts how many run at once):
  - `a_load_reserves_its_footprint`: budget 100, `parse_overhead_percent` 25, `process_base` 20; a 40-byte file holds 70; a second 40-byte file waits until the first is let go.
  - `over_the_budget_the_least_recent_idle_reader_is_stopped_and_a_busy_one_is_not`: hold a, b, c (footprint = size); let go b then a; keep c; a load that needs one stopped stops b alone (`Drop` log `["b"]`), and the next stops a.
  - `the_seventeenth_file_stops_an_idle_reader`: 16 files held and let go in order 1..16; the 17th stops file 1 and `len()` stays 16; with all 16 in use the 17th waits until one is let go.
  - `no_more_than_four_pages_draw_at_once`: 8 threads on 8 files; the highest count at once equals `min(available_parallelism, 4)`.
  - The seven existing cache tests run on `Limits { process_base: 0, parse_overhead_percent: 0, ..Limits::DEFAULT }`, their assertions unchanged.
- [ ] **Step 2: Run**: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the crate**: all pass, `every_fixture_page_is_the_jpeg_main_drew` included.
- [ ] **Step 5: Watch red.** "Reserve the size" → the footprint test fails. "Evict a busy entry" and "evict the most recent idle entry" → the eviction test fails, each. "No helper cap" → the seventeenth test fails. "Permits from `available_parallelism`" → the four-at-once test fails (this machine has 32 cores). Restore each.
- [ ] **Step 6: Commit** `Hold PDF readers under a footprint budget and a helper cap`.

### Task 6: Pages and counts through helpers

**Files:**
- Modify: `src/pdf/process.rs` (`HelperReader`), `src/pdf.rs` (the global opener; `Inline` removed; `open`, `page_height`)
- Test: `src/pdf/process_tests.rs`, `src/pdf/tests.rs`

**Interfaces:**
- Consumes: Tasks 2, 3 and 5.
- Produces: `process::HelperReader` implementing `Reader`: it holds the path, the stamp, the command, the limits and `Option<Helper>`; a job with no live helper opens a fresh one first, and a `Stopped` drops the helper. The global `documents()` opens through `HelperReader` with `helper_command()`. `pdf::open` maps `OpenFailure` to its sentence. `#[cfg(test)] Documents::in_job(&self, path: &Path) -> bool`, true while a job on that file runs.

- [ ] **Step 1: Write the failing tests** on a private `Documents` with `HelperReader` (rows 1 to 3, 10 and 11 of the design's table):
  - `a_page_past_the_time_limit_is_refused_and_the_next_page_reads`: `slow.pdf`, page deadline 0.2 s: page 2 → the time sentence; then `set_limits(Limits::DEFAULT)`: pages 3 and 1 read at their manifest size.
  - `a_page_past_the_memory_limit_is_refused_and_its_neighbours_read`: `heavy.pdf`, allowance 64 MiB: pages 1 and 3 read, page 2 → the memory sentence.
  - `a_page_that_stops_one_helper_leaves_another_files_helper_alive`: read `colours.pdf` page 1 (`helpers_started` 1, note its pid); `heavy.pdf` page 2 dies; `colours.pdf` page 2 reads with `helpers_started` still 1 and the same pid.
  - `a_page_queued_behind_a_dying_page_reads_from_a_fresh_helper` (Review Focus 2): thread A asks `heavy.pdf` page 2; once `in_job` says A's job runs, thread B asks page 1; A gets the memory sentence, B reads, `helpers_started(heavy)` is 2.
  - `every_fixture_page_is_the_jpeg_main_drew` (Task 1) also asserts `helpers_started` ≥ 1 for each fixture.
  - `the_count_comes_from_a_helper`: `member_pages` of a fresh copy of `colours.pdf` is 5 and `helpers_started` for it is 1.
- [ ] **Step 2: Run**: FAIL (the `Inline` reader starts no helper and stops nothing).
- [ ] **Step 3: Implement**, removing `Inline`.
- [ ] **Step 4: Run** the crate, then `taiyaku-library`, `taiyaku-serve` and `taiyaku-cli` whole with `--all-features` into their own logs: all pass.
- [ ] **Step 5: Watch red.** "No deadline" → the time test fails; "no rlimit in the helper" → the memory test fails; "stop every helper on a death" (drop every entry's helper when one dies) → the isolation test fails; "refuse queued jobs once the helper died" → the queued test fails; "open in process" (the global opener back to `Inline`) → the count test and the fixture test's helper assertion fail. Restore each.
- [ ] **Step 6: Commit** `Draw and count PDF pages through helper processes`.

### Task 7: Remembered refusals, and the count's kinds

**Files:**
- Create: `src/pdf/remembered.rs`
- Modify: `src/pdf.rs` (`Documents` holds a `Remembered`; `Held::page`, `Held::height`, `hold`; new `count`), `src/pages.rs`, `src/lib.rs`
- Test: `src/pdf/process_tests.rs`, `src/pdf/tests.rs`

**Interfaces:**
- Produces:
  - `remembered::Remembered::new(bound: usize)`; `page(&self, path, stamp, index) -> Option<String>`, `remember_page(&mut self, path, stamp, index, count, sentence)`, `count(&self, path, stamp) -> Option<usize>`, `open(&self, path, stamp) -> Option<String>`, `remember_open(&mut self, path, stamp, sentence)`, `forget_open(&mut self, path, stamp)`. Pages and opens share one bound, 4096, oldest forgotten first.
  - `Documents::count(self: &Arc<Self>, path, stamp, opener) -> Result<usize, OpenFailure>` and `pdf::count(path: &Path, stamp: FileStamp) -> Result<usize, OpenFailure>` on the global cache.
  - `pub enum CountFailure { Unreadable(String), TryLater(String) }` with `pub fn message(&self) -> &str` and `From<OpenFailure>` (`cfg(pdf)`); `pub fn count_member_pages(path: &Path) -> Result<u32, CountFailure>`: a PDF through `pdf::count`, anything else `member_pages`' error as `Unreadable`. Re-exported from `lib.rs`.

`Opener` gains a last parameter, `known: Option<usize>`: a count `Remembered` holds for the key, and a `HelperReader` given one starts no helper until a job needs one.

Rules: a job that ends `Stopped` remembers (path, stamp, page) with the sentence and the page count; `Held::page` and `height` answer a remembered page at once, and `hold` answers a key with a remembered count and no entry with a `Held` whose reader starts nothing until a page that is not remembered is asked for. A `TryLater` open is remembered for `hold`, which answers it at once; `count` always opens afresh and forgets it on success. A new stamp is a new key.

- [ ] **Step 1: Write the failing tests:**
  - `a_refused_page_is_refused_again_without_starting_a_helper`: `heavy.pdf` at a 64 MiB allowance; page 2 dies; ask again with the entry idle, and again on a cache whose budget is below the file's footprint (so the entry goes with its last user): the same sentence each time, `helpers_started` unchanged.
  - `a_new_stamp_forgets_a_remembered_refusal`: after the above, rewrite the copy with the same bytes (new stamp): page 2 is tried again (`helpers_started` +1).
  - `an_open_killed_at_its_deadline_is_tried_again_by_the_next_count`: open deadline zero: `count` → `TryLater`; a page read then is refused at once with `helpers_started` unchanged; `set_limits(DEFAULT)`: `count` → 5, and a page reads.
  - `an_open_that_dies_of_memory_is_unreadable_at_the_count`: Task 3's padded copy and zero limits: `count` → `Unreadable`; `count_member_pages(not-a-pdf.pdf)` → `Unreadable` with `member_pages`' sentence; `CountFailure::from(OpenFailure::TryLater(s))` is `TryLater(s)`.
  - `remembered_refusals_forget_the_oldest_past_their_bound` (Review Focus 5): bound 2, three pages remembered: the first is forgotten, the other two kept.
- [ ] **Step 2: Run**: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the crate; then `taiyaku-library`, `-serve`, `-cli` with `--all-features`: all pass.
- [ ] **Step 5: Watch red.** "No memory of refusals" → the first test fails; "key without the stamp" → the second; "store it as unreadable" (a deadline kill at open as `Unreadable`) → the third; "treat it as passing" (a memory death at open as `TryLater`) → the fourth; "unbounded" → the fifth. Restore each.
- [ ] **Step 6: Commit** `Remember the PDF pages that stopped their helper`.

### Task 8: Measure the samples and set the constants

**Material.** The Duet samples are gone: the owner deleted them on 2026-12-12 and says they were copies from the NAS library, so this task reads PDFs from there instead. `scratch/nas-pdfs.tsv` lists every PDF under `/mnt/daveynet/nfs/media 1/{Books,Comics,Magazines,Manga}` with its size (made 2026-12-13). Choose about 25 that cover what the samples did: JPEG 2000 comics, JBIG2 and CCITT scans, born-digital text, TeX with Type 3 fonts, calibre output, a rotated page, CJK text, a magazine, and the largest PDF there is. Copy them with `cp` into `scratch/realpdfs/` and record their sha256 and NAS paths in `$EV/t8/material.md`. That NFS mount is read-write: only ever read from it, never write, touch or scan there. Every step below reads `scratch/realpdfs/`, never the NAS. Where this task says "samples", it means these files.

**Files:**
- Modify: `src/pdf.rs` (`Limits::DEFAULT`'s `process_base`, `parse_overhead_percent`, `open_deadline_base`, `open_deadline_per_gib`)
- Evidence (not committed): `$EV/t8/`, `scratch/realcheck/`

- [ ] **Step 1: Build two release harnesses** in `scratch/realcheck/`, each a small binary with jemalloc as its allocator that dispatches `__pdf-helper` to `taiyaku_read::run_pdf_helper()` and otherwise prints, per sample, its `member_pages` count and each page's sha256 and time: one against main (`git worktree add --detach` at `835f135a` under `scratch/`), one against this branch. Cap each run with `systemd-run --user --scope -p MemoryMax=8G`, and check `/proc/loadavg` first.
- [ ] **Step 2: Same bytes.** Run both over every sample; `diff` of the two outputs (counts, hashes, refusals) is empty. Record pages compared.
- [ ] **Step 3: Footprints.** With a poller reading `/proc/<pid>/status` (`VmData`, `VmHWM`) of the harness and each child every 50 ms, and the harness pausing 500 ms after each count: an idle helper's `VmData` after `colours.pdf`'s count (the base); per sample, `VmData` after the count minus the base minus the file's size (the parse overhead); the largest `VmData` rise during pages (the drawing need); the harness's own `VmHWM`, main against branch.
- [ ] **Step 4: Times.** Each sample's open time; the slowest page; a cold first page and a warm page on the largest file, main against branch.
- [ ] **Step 5: Set the constants.** `process_base`: the base × 1.25, rounded up to 16 MiB. `parse_overhead_percent`: the largest overhead ÷ size over samples of 1 MiB or more, × 1.25, rounded up to a whole percent. Open deadline: base 30 s; per GiB the larger of 64 s and 10 × the slowest open's seconds per GiB. Drawing allowance and page deadline stay (owner's ruling and the design) unless the largest drawing need passes 512 MiB or the slowest page 3 s: then stop and ask the owner.
- [ ] **Step 6: Write `$EV/t8/measurements.md`**: every figure Task 9 will cite, each with the log it comes from. Run the crate; commit `Set the PDF helper's limits from the samples`.

### Task 9: The docs, and the final gate

**Files:** `docs/superpowers/specs/2026-12-09-pdf-reading-design.md`, `docs/status.md`, `README.md`, `docs/notes.md`, `crates/taiyaku-read/src/pdf.rs` (`PIXEL_CAP`'s doc)

Every figure written here comes from `$EV/t8/measurements.md` or a gate log; quote nothing else.

- [ ] **Step 1: The PDF spec.** Goals: the bounded-memory bullet loses "only once both run out of process (O862, §4)" and says the page limits bound measuring and drawing. §4: the cache reserves each file's footprint and owns a helper per file; 16 helpers; the render limit is min(`available_parallelism`, 4); "No time or memory cap on a page" becomes the limits, pointing at the O862 design. §4.1: "reserves its file's size" becomes the footprint. §7: the design's three rows; "A page that is slow" reads "served late, up to the page deadline"; the paragraph after the table gains that, once PR 2 wires the scan, an open stopped by its deadline or by a death other than memory is not stored, so the next scan counts the file. "The two PRs", PR 2: `scan::pages_of` calls `count_member_pages` and stores a `TryLater` as nothing the next scan trusts (`counted_by` NULL makes the next scan recount it); the design's three scan rows; `taiyaku-library` and `taiyaku-serve` tests run helpers by re-executing their test binary, through a `test_support` installer and entry macro added then.
- [ ] **Step 2: `docs/status.md`.** Close O862 in five parts (row, annotation, its bullet under "What comes next", the "N are now closed — leaving M" sentence, the "What remains" line); open O879 from the design's Non-goals (a full-size page cache and a fast path copying out a scanned page's one image, decision D4 standing), with a row, a bullet and the section's count word; site O879 by `pdf::Held::page` and `pdf::draw_page`. Recompute every count with the sweep: `grep -c '^| O[0-9]' docs/status.md`, `grep -c '^| O[0-9]* | \[x\]' docs/status.md`, `grep -n -A1 '^What remains:' docs/status.md`. Then grep the bare `O862` across `docs/` and `crates/` and read every hit; reword `PIXEL_CAP`'s doc; leave closed rows' and notes' history as written. Check every edited row has exactly six `|`.
- [ ] **Step 3: `README.md`'s `--pdf-memory` paragraph**: each open PDF is a helper process, the budget counts each helper whole (file, parse, process), and the limits: a page may take 30 s and its drawing 1 GiB, 4 pages at once, 16 helpers.
- [ ] **Step 4: `docs/notes.md`**, a section "O862: PDF pages out of process (2026-12-…)": the decisions above in a line each, the spikes' figures (`scratch/SPIKES.md`) and Task 8's, each with its log.
- [ ] **Step 5: The test count.** Run `cargo nextest run --workspace --all-features` into a log, read the count, and set both sites (`grep -nE '[0-9]{4} tests|of the [0-9]{4}' docs/status.md`).
- [ ] **Step 6: The gate.** Check the load; then `env -u TAIYAKU_CORPUS scripts/check-all.sh >| $EV/t9/gate.log 2>&1` and, on its own line, `echo "exit=$?" >| $EV/t9/gate.exit`; never through `tail`. Quote the `all green` line (or name what is NOT MEASURED). If a browser-project case from the known-flaky list fails, rerun that project whole before suspecting the branch.
- [ ] **Step 7: Commit** `Docs for drawing PDF pages out of process (closes O862)`.
