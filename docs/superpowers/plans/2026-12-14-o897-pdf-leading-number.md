# O897: a PDF's leading number is its volume — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A PDF named `N - Title.pdf` takes N as its volume, exactly as an EPUB named that way does.

**Architecture:** `naming::leading_number` (`crates/taiyaku-read/src/naming.rs`) is the only place the rule tests an extension; it takes `.pdf` beside `.epub`, any case. Everything else (the volume rule, the shape rule's "numbered" test, the O836 re-read) reaches it through `naming::volume_number_marked`, and every scan ends in a full derive, so existing libraries re-read names at their next scan with no version stamp. Docs close O897, open O901, and widen O868 and O822.

**Tech Stack:** Rust (taiyaku-read, taiyaku-library), cargo-nextest; docs in Markdown.

**Spec:** O897's row in `docs/status.md`; the owner's rulings of 2026-12-14 (below); the pre-flight report `~/.local/state/agents/taiyaku/o897-pdf-leading-number/evidence/preflight.md` (sections 1, 3, 4, 7 name every site).

## Owner's rulings (2026-12-14)

1. ~07:40Z: a PDF named `N - Title.pdf` takes N as its volume number, as an EPUB named that way does (the same rule for both book formats; Dungeon Crawler Carl's PDFs are volumes).
2. ~08:54Z: this PR ships the rule only. It opens **O901**: a reflowable EPUB and a PDF of one volume form one copy set, and the pick compares the EPUB's block count with the PDF's page count, so the PDF becomes a hidden spare (the PDF spec's future-work aim, `2026-12-09-pdf-reading-design.md` "a PDF can join that book's work as an edition", is an edition). Not fixed here.
3. ~08:54Z: **O868 stays open**; its wording widens to cover PDFs.

## Global Constraints

- The rule, verbatim: one to three ASCII digits at the very start of the name, then exactly ` - `, in a name ending `.epub` or `.pdf` in any case. No other extension; a marker still wins over it; it reads no range.
- No migration, no scorer or fingerprint version bump, no web change.
- Code comments say why only, never history (AGENTS.md). The UI and docs word is "directory", never "folder".
- Tests pass in both builds: `--all-features` (with `pdf-hayro`) and default features (without). A library-level PDF test states both builds' outcomes, branching at run time on `taiyaku_read::Format::Pdf.is_readable()` as its neighbours do; no `cfg` gate.
- Work in `.claude/worktrees/o897-pdf-leading-number` on branch `o897-pdf-leading-number`; `CARGO_TARGET_DIR=~/.local/state/agents/taiyaku/o897-pdf-leading-number/scratch/target`; `--test-threads=8` (or `NEXTEST_TEST_THREADS=8`); run whole crates, never named test files alone; new commits only (never `--amend`); do not push. No `check-all.sh` here: the gate is the controller's, in the coordinator's turn.
- Shell: the Bash tool is zsh with noclobber (start a log with `>|`); `grep` is a function (use `rg`); `cd` is zoxide (use absolute paths and `git -C`).

## Review Focus

1. A comic's `01 - Chapter.pdf` now reads volume 1 (the ruling reaches every library by extension; no live comic PDF has a leading number). Pinned in Task 1's naming test as an explicit `Some(1.0)` case beside the `.cbz` `None` cases.
2. `.PDF` in capitals reads like `.pdf`. Pinned in Task 1's naming test.
3. A marker in a PDF's name wins over its leading number (`3 - Title v05.pdf` is volume 5). Pinned in Task 1's naming test.
4. A build without `pdf-hayro` must not change: the PDF stays uncounted and is refused under `pdf`. Pinned by the no-backend branch of each Task 1 library-level test.
5. An EPUB and a PDF of one volume in one directory group as one work, the EPUB shown and the PDF a spare (O901's subject). Pinned in Task 1's DCC derive test, with a comment naming O901, so O901's fix shows up as a deliberate test change.

---

### Task 1: The rule reads a PDF's leading number

**Files:**
- Modify: `crates/taiyaku-read/src/naming.rs` (`leading_number`'s extension check and its doc; `volume_number_marked`'s doc, "or an EPUB's `leading_number`"; `volume_range_marked`'s doc, "An EPUB's leading number reads no range")
- Test: `crates/taiyaku-read/src/naming/tests.rs` (`an_epubs_leading_number_is_its_volume`, `a_leading_number_reads_only_at_the_start_of_an_epubs_name`, and the doc of `volume_number_marked_does_not_fall_back_to_a_bare_digit_run`)
- Test: `crates/taiyaku-library/src/rules/shape/tests.rs` (beside `one_numbered_book_makes_a_series_directory`)
- Test: `crates/taiyaku-library/src/derive/tests.rs` (beside `a_scanned_pdf_derives_a_work_of_its_pages`)

**Interfaces:**
- Consumes: nothing new. Test helpers already there: `a_book` (derive/tests.rs, an EPUB with a `dc:title`), `taiyaku_read::test_support::copy_pdf_fixture("colours.pdf", …)`, `scanned_root`, the shape tests' `file(path, kind)`.
- Produces: `naming::volume_number_marked` unchanged in signature; it now answers for `.pdf` names.

- [ ] **Step 1: Write the failing tests**

  1. Rename `an_epubs_leading_number_is_its_volume` to `a_books_leading_number_is_its_volume` and add `.pdf` cases: `"1 - Dungeon Crawler Carl (Dandy House).pdf"` → 1.0, `"012 - X.PDF"` → 12.0, `"3 - Title v05.pdf"` → 5.0, `"01 - Chapter.pdf"` → 1.0 (Review Focus 1). Each still asserts `(Some(volume), None)` against `(volume_number_marked, volume_range_marked)`.
  2. Rename `a_leading_number_reads_only_at_the_start_of_an_epubs_name` to `a_leading_number_reads_only_at_the_start_of_a_books_name`; add `"1000 - X.pdf"`, `"2001 - A Space Odyssey.pdf"`, `"1 -X.pdf"`, `"Book 1 - X.pdf"` to its `None` list. Keep `"1 - X.cbz"` and `"01 - Chapter.cbz"`: they are the guard on the extension check. Reword both tests' docs to say an EPUB's or a PDF's name.
  3. Shape: `one_numbered_pdf_makes_a_series_directory`, the twin of `one_numbered_book_makes_a_series_directory` with `file("P/1 - X.pdf", "pdf")`. Expect a series directory where `Format::Pdf.is_readable()`, and the same outcome the neighbouring tests give a directory holding no book where it is not.
  4. Derive, lone PDF (the Livy shape): `a_numbered_pdf_beside_a_numbered_epub_is_the_volume_it_names`. `Livy/1 - The Rise of Rome.pdf` (`copy_pdf_fixture`) beside `Livy/2 - Italian Wars.epub` (`a_book`). With a backend: two works, both in series `Livy`, the PDF's volume 1 and the EPUB's volume 2. Without: the PDF is refused under `pdf` and the EPUB's work is series `Livy`, volume 2.
  5. Derive, same volume (the DCC shape): `a_pdf_and_an_epub_with_one_leading_number_are_one_volume`. `Carl/1 - First.epub` (`a_book`) beside `Carl/1 - First (Dandy House).pdf` (`copy_pdf_fixture`). With a backend: one work, series `Carl`, volume 1, holding both files as copies of one edition, the EPUB its shown member and the PDF a spare. A one-line comment names O901 as the reason the PDF is a spare. Without: the PDF is refused under `pdf`; the EPUB's work is series `Carl`, volume 1.

- [ ] **Step 2: Watch them fail against the defect**

  Run `cargo nextest run -p taiyaku-read --all-features` and `cargo nextest run -p taiyaku-library --all-features` into log files under the task's `scratch/`.
  Expected: the `.pdf` cases of step 1.1 fail (`None` for the PDF names), and step 1.3-1.5 fail in the `--all-features` build (the PDF has no volume and is a work of its own). Record each failing test's name and assertion line in the task report.

- [ ] **Step 3: Implement**

  In `leading_number`, accept `epub` or `pdf`, any case (`eq_ignore_ascii_case` each). Reword the three docs: the rule is a book's, an EPUB's or a PDF's; keep the why that stays true (a comic archive's `01 - Chapter.cbz` numbers a chapter, so archives are left out; three digits because a year opens `2001 - …`; a marker wins).

- [ ] **Step 4: Run both builds, whole crates**

  `cargo nextest run -p taiyaku-read -p taiyaku-library --all-features` and the same without `--all-features`; `cargo clippy -p taiyaku-read -p taiyaku-library --all-targets --all-features -- -D warnings` and without `--all-features`; `cargo fmt --check`.
  Expected: every run exit 0; the new tests pass in both builds.

- [ ] **Step 5: Watch the guards catch their mutations** (hand-apply, run, revert; `git diff` empty after each)

  1. Revert the extension check to `epub` only: step 1.1's `.pdf` cases and steps 1.3-1.5 (`--all-features`) fail.
  2. Drop the extension check: the `.cbz` cases fail.
  3. Accept `pdf` case-sensitively: the `012 - X.PDF` case fails.

- [ ] **Step 6: Commit**

  `git -C <worktree> add` the four files; commit "Read a PDF's leading number as its volume (O897)".

### Task 2: Docs: close O897, open O901, widen O868 and O822

**Files:**
- Modify: `docs/status.md` (the O897, O901, O868 and O822 rows; the `taiyaku-read` crate row's sentence on `volume_number_marked`; the open-items count word, "leaving N" sentence and "What remains" line; the Rust test count at both of its sites)
- Modify: `docs/notes.md` (the O897 bullet under the PDF reading PR 2 bullets: say it closed; the O868 bullet: widen; a new short section for this PR, holding the ruling, the live names it reaches when the Books exclusions lift, and O901's bullet)
- Modify: `docs/superpowers/specs/2026-12-02-books-with-no-series-design.md` (mark its "read for EPUBs only" sentence, line ~36, with an italic note that the owner extended the rule to PDFs on 2026-12-14, O897; the sentence itself stays as written)

**Interfaces:**
- Consumes: Task 1's test names; the Rust test count measured on Task 1's head.
- Produces: nothing code reads.

- [ ] **Step 1: Run the open-items sweep before editing** (the four greps of the open-items ritual: rows, closed rows, test counts, "What remains" with the line after it) and record the figures.
- [ ] **Step 2: Close O897** as a five-part edit (checkbox, row text says what was done, its notes bullet, the counts, the "What remains" line); its site stays `naming::leading_number`. Closed on the Pacific merge day.
- [ ] **Step 3: Open O901** with a row (site: `copy_sets::copies_of`; the pick in `copy_sets`), a notes bullet, and the count word. What it says: owner's ruling 2 above. What would close it: the owner's ruling on whether a reflowable EPUB and a paged copy of one volume are two editions. Opened by this PR's pre-flight.
- [ ] **Step 4: Widen O868 and O822** to an EPUB's or a PDF's leading number (open rows: reword in place), and the crate row's ".epub" sentence. Then grep the bare `O897`, `O868`, `O901`, `leading_number` and `leading number` across `docs/` and `crates/` and read every hit.
- [ ] **Step 5: Measure the Rust test count** with `scripts/status-test-count.mjs` the way `scripts/check-all.sh` runs it, on the all-features nextest JUnit report, and set both sites. Check every edited table row has exactly six `|` (a `|` inside backticks still splits a cell).
- [ ] **Step 6: Run the sweep again** and check head, "leaving N" and "What remains" agree with the row counts (total +1, closed +1, open unchanged).
- [ ] **Step 7: Commit** "Docs: close O897, open O901".

## After the tasks (controller)

Whole-branch review; the full gate (`env -u TAIYAKU_CORPUS scripts/check-all.sh`, both builds) in the coordinator's heavy-job turn; the claim check over status.md, notes.md and the PR body; findings to the owner; the slot ask. After merge: offer the owner the Books `*.pdf` exclusion lift as its own step, with the "each copy an edition" switch for Literature named.
