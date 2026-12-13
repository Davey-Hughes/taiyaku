# Drawing PDF pages out of process (O862)

**Status:** design, 2026-12-12. Approach (b1) chosen by the owner on
2026-12-12. Amends the PDF reading spec
(`2026-12-09-pdf-reading-design.md`, "the PDF spec" below), §4 and §7.

## Why

PDF reading PR 1 (#408) draws PDF pages through hayro inside the server
process. hayro offers no way to stop a render, a thread cannot be killed,
and the pixel cap counts what a page's images declare, not the memory or
time drawing the page takes. The owner ruled on PR 1's fifth review
(2026-12-11) that PDF rendering runs out of process with memory and time
limits, before or with PR 2, the PR that lets a PDF into a library, and that
this step covers `measure` too (O862).

This is that step, as its own PR ahead of PR 2. It changes no visible
behaviour on its own: nothing admits a PDF until PR 2. PR 2 then admits PDFs
onto a server that already bounds what one page can cost.

## Goals

- Every call into hayro runs in a helper process, never in the server:
  opening a file (reading it, parsing it, its page count, its page boxes,
  the file's largest image), `measure`, `page_height`, `render`, and the
  JPEG encode after it.
- One helper per open PDF file. A page that runs past its time limit or its
  memory limit stops its own file's helper and nothing else. Other files'
  helpers, their parsed documents and their pages in flight are untouched.
- The page that stopped a helper is refused alone, with a sentence of its
  own, as a page over the pixel cap is refused today. Every other page of
  the file still reads.
- What PDFs can make the server's side hold is bounded: the files held stay
  within the budget by the PDF spec's rules (§4), and at most a fixed number
  of pages draw at once, each within a fixed drawing allowance.
- Pixels do not change. Every fixture page comes back as the same JPEG bytes
  as on main, `reader_signature` does not change, and so no cache is
  invalidated and no PDF is recounted.

## Non-goals

- The other two clauses of O862's row: a full-size page cache and a fast
  path that copies out a scanned page's one image. Decision D4 of the PDF
  spec stands. They move to a new status row, O879 (reserved by the
  coordinator), and O862 closes with this PR.
- Admission and the rest of PR 2.
- O860 (a file over the budget is parsed again for each request) and O861
  (`archive_page` on a PDF). The same rules apply to helpers as to today's
  cache entries, so both stay as they are.
- Settings for the new limits. They are constants; O858 covers a config
  file.
- Sandboxing beyond memory and time (seccomp, namespaces, privilege drops).
  hayro is Rust; the threat here is a page that never ends or eats the
  machine, not code execution.
- Limits on platforms without rlimits. CI and the deployment are Linux.
  Elsewhere the time limit still holds and the memory limit is skipped.

## Anti-goals

These would be failures even if the limits worked:

- One file's bad page stopping, slowing or re-parsing another file.
- A helper that outlives the server, or keeps drawing after the server has
  given up on its page.
- Tests that pass without ever starting a helper process. The tests must
  exercise the real out-of-process path, not an in-process stand-in.
- A page refused because the machine was busy. The time limit is far above
  the slowest real page, and a remembered refusal is forgotten when the
  file changes or the server restarts, or, where the machine may have
  caused it, after 10 minutes ("Remembered refusals" below).

## Constraints

- `unsafe_code = "forbid"` across the workspace (root `Cargo.toml`). An
  rlimit is set through a crate with a safe API or through a command, as
  `fingerprint_pass/priority.rs` runs `renice` and `ionice` rather than
  call `setpriority`.
- The image ships one binary, `taiyaku`, run as `99:100` under
  `debian:trixie-slim`. The container has no memory limit and no cgroup
  delegation, so a cgroup is not available.
- The PDF API in `taiyaku-read` is synchronous, and many callers in
  `taiyaku-read`, `taiyaku-library`, `taiyaku-serve` and `taiyaku-cli`
  reach it through `pages.rs` (`member_page`, `read_archive`,
  `member_page_entries`, `for_each_member_page`, `page_names`,
  `archive_of`) and `page_height.rs`. The change stays behind those
  functions, so no caller changes.
- hayro parses from a byte slice it owns for the document's life, and its
  parsed document cannot be sent between processes. So a document lives in
  the helper that opened it, and a helper is tied to one file.
- The global allocator is jemalloc (`taiyaku-cli`), with background
  threads. Its virtual reservations count against an address-space limit.

## Approaches

| | How | Trade-off |
|---|---|---|
| (a) | One helper holding every open PDF | Simplest; one budget. A page over a limit restarts the helper, so every page in flight fails and every open PDF is read again |
| **(b1)** | **One helper per open PDF; the server keeps the budget and stops idle helpers to make room** | **A bad page costs only its own file. Each helper's memory limit fits its own file. Costs a cap on helper count and a process per open file** |
| (b2) | A fixed set of helpers, each file always sent to the same one | Less to supervise. Each helper's limit must fit the largest file, so N helpers can hold N times that, and two busy files can share a helper while another idles |
| (c) | A process per page | No state, but a 633 MB file is read and parsed on every page turn, which the PDF spec's anti-goals rule out |

The owner picked (b1) on 2026-12-12, over (a), to keep a bad page's cost to
its own file.

## Design

### The helper

- The helper's code lives in `taiyaku-read` behind `pdf-hayro`, as a
  function any binary can call. The shipped `taiyaku` binary runs it under
  a hidden subcommand that `--help` does not list. A build without the
  feature has no helper and refuses a PDF as it does today.
- The server starts a helper for one file, giving it the path, the
  `FileStamp` it expects, and its memory limit. Before it reads anything,
  the helper sets its own memory limit (my call: the `rlimit` crate, which
  wraps `setrlimit` safely; the builder may use `prlimit` from
  util-linux, which the image has, if a new crate is unwelcome). It then
  reads the file, checks the stamp, opens it through the existing
  `Backend`, and replies with the page count or a refusal.
- After that it takes one job at a time: `measure` for `page_height`, or a
  whole page as `Held::page` does it now (page box, `measure`, the cap and
  depth refusals, the drawn size, `render`, the JPEG encode). It replies
  with the JPEG bytes, the height, or a refusal sentence. All of
  `Held::page`'s logic moves into the helper, so only a JPEG crosses back,
  not an RGB buffer of up to 48 MiB.
- A job runs on a worker thread while the main thread reads the next frame
  from stdin. When stdin closes, the helper exits at once, mid-draw if need
  be, so it cannot outlive the server.
- The frames are length-prefixed on stdin and stdout, with JPEG bytes sent
  raw. The helper's stderr goes to the server's log. The encoding is the
  builder's call.

### The server side

- `pdf::Documents` keeps its rules. A load reserves its helper's footprint
  against the budget and waits while that would overrun it. The footprint is
  the file's size, plus the parse's overhead over that size, plus the
  process base, both measured and kept as constants. So `--pdf-memory`
  bounds what the held PDFs take, not only their bytes on disk (my call; the
  PDF spec's §4 reserved the file's size alone, which was all of it in
  process). Room is made by evicting
  idle entries, least recently used first. Two callers wanting one file share
  one load. A file over the budget opens alone and is dropped when its last
  user lets go. What changes is that an entry owns a helper process rather
  than an `Arc<dyn Document>`. Evicting an entry closes its helper's stdin
  and reaps it.
- **At most 16 helpers live at once.** When a 17th file is wanted, idle
  helpers are stopped, least recently used first, as for the budget. This
  bounds the process count when many small PDFs are open.
- **At most 4 pages draw at once** across all helpers. The render limit
  becomes `min(available_parallelism, 4)` permits, and a helper running a
  job holds one. Since a helper runs one job at a time, a second request for
  the same file waits for the first.
- **Deadlines.** A page job has 30 s. An open has a deadline that grows with
  the file's size, so a 1.6 GB file read from a slow disk is not cut off;
  the builder sets the formula from measurement. When a deadline passes, the
  server kills the helper (`Child::kill`, SIGKILL), reaps it, and refuses
  that job.
- **Which page stopped a helper.** One job runs at a time, so the job
  running when a helper dies is the job that killed it. A kill by the
  server's deadline gets the time sentence. A death from the memory limit
  (an allocation failure aborts the process) gets the memory sentence. Any
  other death gets a sentence saying the helper stopped. The builder decides
  how to tell them apart, from the exit status and stderr.
- **Remembered refusals.** A page that stopped its helper is remembered by
  (path, stamp, page), in memory only and bounded, and refused at once on
  the next request without starting a helper. A new stamp or a restart
  forgets it. As built (decided in the build, 2026-12-13): a page stopped at
  its time limit, or at the memory limit of a helper that had taken no job
  before, is remembered so, the page's own doing; a page whose helper died
  any other way, and an open that failed for the machine's sake (below), are
  forgotten after 10 minutes too, since the machine may have caused them, and
  a failed open is forgotten at once when the file next opens. While
  remembered, a failed open answers each page of its file at once, whether
  the file's entry is still cached or not. 10 minutes still keeps a storm
  from starting a helper for every page; a page that truly crashes its helper
  starts one every 10 minutes.
- Jobs queued behind a page that killed its helper go to a fresh helper
  for the same file, which opens it again.
- **A helper that fails to open its file** (my call, from the anti-goal on
  busy machines). A memory death while opening is as certain as a parse
  error. The file is refused at the count with the PDF spec's "not a
  readable PDF: {cause}", and stored as any uncounted file is. A deadline
  kill or any other death while opening may come from the machine, not the
  file: a disk spinning up, an array busy writing, or the kernel's OOM
  killer on a host with no container limit. It is not stored, so the next
  scan tries the file again. The server remembers it in memory by (path,
  stamp), as it remembers a page, so the reader does not start a helper
  for every page of that file. The scan needs an error kind of its own for
  this.

### The limits

Constants, not settings. The builder measures the samples and adjusts
these starting values with headroom, recording what was measured in
`docs/notes.md`:

- **Drawing allowance: 1 GiB, sized on real material** (the owner's ruling,
  2026-12-12). A page under the 256-megapixel cap whose drawing needs more
  is refused by the memory limit, with the memory sentence. The pixel cap
  stays as the cheap refusal made before anything is drawn. The largest
  image on any sample is about 31 megapixels. A helper's memory limit is its
  file's size, plus the parse's overhead over that size (measured), plus the
  allowance, plus a fixed base for the process itself (measured, jemalloc
  included).
- **Page time: 30 s.** The spike's slowest page took 555 ms.
- **Concurrent pages: 4. Helpers: 16.**

The worst case for PDF work is then the budget, which counts each held
helper's whole footprint, plus 4 drawing allowances.

As built, from 27 of the owner's PDFs and `colours.pdf` (`docs/notes.md`,
"O862: PDF pages out of process", which gives each figure's log):

- **The process base is 64 MiB**: an idle release helper held 48.5 MiB.
- **The parse's overhead is 16 MiB plus 35 % of the file's size** (the
  controller's ruling, 2026-12-13). Measured as a share alone, the largest
  over files of 1 MiB or more was 110.6 %, on a 7.6 MiB file, which would have
  made the 633 MB file open alone under the default budget; every file of
  16 MiB or more measured at most 27.7 %. So the share is the largest over
  those files with a quarter more, rounded up to a whole percent, and the
  fixed part covers the rest over every file with a quarter more, rounded up
  to 16 MiB. The 633 MB file reserves 895.4 MiB.
- **An open has 30 s and 64 s more per GiB**, rounded up to a whole second.
  The slowest open through a helper, of the 633 MB file, took 422.2 ms.
- **A helper short of room makes way** (the owner's ruling, 2026-12-13).
  Memory a helper frees after a page stays counted against its limit, so its
  drawing room shrinks as it draws: one helper's data rose 655.0 MiB over a
  350-page book, past the 512 MiB at which the plan stopped to ask. After
  each job, a helper left with less than half the drawing allowance under
  its limit exits cleanly, its reply sent, and the next job starts a fresh
  helper. A job that meets a helper just exited so runs once more on a fresh
  one; a second such exit on the same job counts as a death. A page that runs
  past the memory limit of a helper that has taken a job before runs once
  more on a fresh one too, and only a fresh helper's memory stop refuses it.
  The allowance stays 1 GiB and keeps meaning one page's drawing.
- **Page time stays 30 s**: the slowest of 8,447 pages took 731.2 ms.

### Refusals (the PDF spec's §7 gains three rows)

| Case | What happens |
|---|---|
| A page still drawing at its deadline | `member_page` refuses that page alone, as it does one over the cap: "{path}: page {n} took longer than {s} s to draw, so taiyaku stopped it" |
| A page that ran past its helper's memory limit | The same, as "{path}: page {n} needed more memory than taiyaku allows a page, so taiyaku stopped it" |
| A helper that stops any other way during a page | The same, as "{path}: page {n} stopped its reader unexpectedly" |

The PDF spec's row "A page that is slow: served late" becomes "served late,
up to the page deadline". The final wording is the builder's, in the house
style of §7's sentences.

### Documents

- The PDF spec: §4's "No time or memory cap on a page" becomes the limits
  above. §7 gains the rows above. The Goals bullet on bounded memory loses
  its "only once both run out of process".
- `docs/status.md`: O862 closes, and O879 takes its full-size page cache
  and scanned-page fast path. `README.md`'s `--pdf-memory` paragraph
  says that each open PDF is a helper process, that the budget counts each
  helper whole, and gives the limits.
- `docs/notes.md`: the measurements behind the limits.

## Tests that fail first

Each is watched red against a hand-applied defect, then restored, as the
PDF spec's table was.

| Test | Defect |
|---|---|
| A page past the time limit is refused with its sentence, and the next page of the same file reads | no deadline |
| A page past the memory limit is refused with its sentence, and its neighbours read | no rlimit in the helper |
| A page that stops one file's helper leaves a second file's helper alive, with its document still open (no second open) | stop every helper on a death |
| A refused page is refused again without starting a helper | no memory of refusals |
| A new stamp forgets a remembered refusal | key without the stamp |
| Over the budget, the least recently used idle helper is stopped, and a busy one is not | evict a busy entry; evict most recent |
| The 17th file stops an idle helper | no helper cap |
| No more than 4 pages draw at once | permits from `available_parallelism` |
| A helper whose stdin closes mid-draw exits | exit only between jobs |
| Every fixture page's JPEG bytes equal main's | (guards the move itself) |
| The page count at scan comes from a helper | open in process |
| An open killed at its deadline is not stored as uncounted, and the next scan counts the file | store it as unreadable |
| An open that dies of memory is stored as unreadable | treat it as passing |

The time and memory tests need a page that is slow or large on demand. A
crafted fixture is preferred, with the test lowering the limit. If no
fixture can do it in a test's time, a hook that only test builds compile is
acceptable, as long as the hook does not replace the real helper process.

The cache's bookkeeping tests (budget, waiting, sharing, eviction order,
the helper cap) may use a stand-in in place of a helper process, as
`pdf/tests.rs`'s cache tests use a stand-in `Opener` today (my call).
Every test of a limit, a death, a refusal, isolation between files, the
scan's count or the pixels runs real helper processes.

## Checks on real material

Not committed: run every sample in `samples/` through the out-of-process
path (as PR 1's sample check did, 26 files), and record:

- that every page's JPEG bytes equal main's;
- the peak resident memory of the server and of each helper;
- the time of a cold first page and of a warm page, against main's, on the
  largest file to hand, to show what starting a process and crossing a pipe
  add.

## Left to the builder

- The frame encoding and the helper's hidden subcommand name.
- Which rlimit resource (`RLIMIT_AS` or `RLIMIT_DATA`) holds up under
  jemalloc, and the measured parse overhead and process base it needs.
- How the tests in each crate find a helper executable, given that a unit
  test's `current_exe()` is the test binary. They must run a real helper
  process.
- How to tell the three kinds of death apart, and the open deadline's
  formula.
- Whether the `rlimit` crate needs a licence page entry and a
  `deny.toml` check, as other dependencies have had.
