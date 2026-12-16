# Reading PDF editions as page images, through hayro

Date: 2026-12-09. Status: approved by the owner on 2026-12-09, with both
owner questions answered as proposed and the PDF memory budget made
settable (§Owner answers).
Base: `d644d371` (`main`, #390). Renderer: hayro 0.10.0, the owner's pick of
2026-12-09 after the spike (`taiyaku-2026-12-09-pdf/lanes/spike/report.md`,
outside the repository).

## Why

taiyaku counts every PDF as not yet readable. The owner ruled on 2026-09-30
that PDF editions are in scope and may enter as page images (`docs/status.md`
L10047, `docs/notes.md` L26374). The libraries hold 223 PDFs: 114 under
Books, 5 under Comics, 104 under Magazines/Nintendo Power, none under Manga.
None is encrypted; page counts run to 1,432, with a median of 164 and 50 over
500. Today `derive::admit` counts them under `Unreadable.by_format["pdf"]`
and the library page says "reading those arrives with the books work".

The spike measured hayro and pdfium on 18 of the 26 samples and two
stand-ins. Both drew every sample correctly and rendered byte-identically
twice in one process and across two. hayro is pure Rust, needs nothing new in
Docker or CI, and lets several pages render at once. It holds the whole file
in memory while a document is open, which is the one cost this design has to
manage.

## Goals

- A PDF edition reads in the comic reader as its pages, through the routes a
  CBZ uses: pages, resized pages, tiles, covers, OPDS page streaming.
- Page *n* of the member is page *n* of the PDF, none skipped and none added,
  for every renderer version, so a saved place (`MemberPage{sha256, nth,
  page, half}`, `taiyaku-core/src/sidecar.rs` L348–359) survives an upgrade.
- A scan counts a PDF's pages from its page tree, without rendering.
- A damaged page refuses itself and nothing else.
- Memory stays bounded however large the PDFs are: the largest under Comics is
  633 MB, and sample 21's whole file is 1.6 GB. The budget (§4) bounds the
  files held, each with the helper process that holds it, and the page
  limits (§4) bound what measuring and drawing one page take.
- A build without the feature behaves as `main` does now, but in three ways:
  a PDF is refused by a sentence naming the feature, `serve` takes
  `--pdf-memory`, and every command checks `TAIYAKU_PDF_MEMORY` (`serve`
  when its flag is absent), so a value that is not a size, or is 0, stops
  every command, though that build reads no PDF.

## Non-goals

These are the brief's, listed again for the return README's follow-ups:

- PDF text: selection, dictionary lookup, search.
- Reading a PDF in the book reader, and aligning a PDF against an EPUB.
- Fixed-layout EPUB, and image-only reflowable EPUB (O294).
- The JPEG fast path the spike measured (53 of 255 sample pages qualify). It
  stays a measured option; nothing here serves an embedded JPEG as it is.
- A per-work reading-direction control. Spec C4's rule field is where that
  belongs (`derive.rs` ~L2850).

## Anti-goals

These would be failures even if PDFs opened:

- A page number that means another page after a renderer change.
- A server that reads a 633 MB file into memory for each page turn, or holds
  several such files at once because several requests arrived together.
- A PDF in a C or C++ parser inside the server process.

## What exists on main (`d644d371`)

- `taiyaku-read/src/format.rs`: `sniff` answers `Format::Pdf` (token `pdf`).
  `PAGED` (L51) is Dir, Zip, and Rar under `cfg(rar)`; `is_readable` (L118)
  is `PAGED` plus `EpubReflow`.
- `taiyaku-read/src/pages.rs`: `reader_signature` (L38) gives zip's and,
  under `cfg(rar)`, rar's. `unsupported_container` (L324) names "a PDF".
  `enum Archive` (L440) has `Zip` and, under `cfg(rar)`, `Rar`.
  `open_archive_stamped` (L458) and `archive_of` (L472) are the one door in.
- **`member_page_sizes` (L1004) returns byte sizes, not dimensions.** The
  brief asked for page boxes there. Its callers want the uncompressed byte
  size of each page: `derive::bytes_to_hash` (~L2341) sizes a folder's hashing
  step with it and never calls it for a file, and
  `taiyaku-cli/src/signature.rs` (L49) signs a copy by its page-size list for
  the duplicate protocol. Page boxes belong in `median_page_height` instead.
- `page_height.rs` `median_page_height` (L32) errors on any format other than
  Dir, Zip, Rar and EpubReflow. `derive.rs` L1526 calls it for copy sets and
  stores the answer with `copies::put_height`.
- **The scan.** `scan.rs` L3604–3632 resolves changed entries. `pages_of`
  (L4018) counts a `PAGED` file with `member_pages` and prints
  `"taiyaku: the scan left a file uncounted: {why}"` on an error.
  `counted_by` is `reader_signature(format)` (L3628), and `held_for`
  (L4147–4151) recounts, without hashing, every row whose stored signature
  differs from the current one. Every PDF row today has `counted_by` NULL and
  `pages` NULL, so the first scan with a PDF signature recounts them all. If
  that recount fails, the guard at L3833–3846 does not fire, since the row
  held no pages: it stores the new signature with `pages` NULL, and the file
  is not tried again until it or the signature changes. Derive then lists it
  under "Pages could not be counted" (`derive.rs` L2394–2399,
  `web/src/ScanReport.tsx` L219–223, `taiyaku-cli/src/library.rs` L901–905).
- **Reading direction.** One value per work, `work.reading`. Derive sets
  every new work right to left (`derive.rs` L2850–2857: "Every edition in
  this corpus is manga"), and a rescan leaves an existing work's alone
  (`import.rs` L540–550). The web reader's `d` key overrides it per edition
  key in one browser's `localStorage` (`web/src/modules/direction.ts`), and
  every scanned edition has the key `raw` (`derive.rs` L83), so flipping one
  flips them all.
- **Spreads.** The reader joins two half-slots of one flagged page into one
  wide image in every mode (`web/src/pairing.ts` L59–151, `cellsFor`
  L252–267). Flags are `page_flag` rows of kind `spread`. A scan writes none
  (`derive.rs` L2806, `spreads: Vec::new()`), and under `Scope::Scan` an
  import carries the flags an edition already held and writes none from the
  document (`import.rs` ~L955–980). `taiyaku_core::spread_flags`
  (`slot.rs` L94–131) decides spreads from page dimensions and is used only by
  the aligner and the match pass. A landscape page with no flag is paired
  two-up like any other in `two` mode.
- **Serving.** Every page route reaches `taiyaku_read::member_page` through
  `LocalLibrary::page` (`taiyaku-serve/src/source.rs` L162–179), which types
  the bytes by sniffing them (`content_type`, L139). `cover.rs` makes resized
  pages, tiles and covers, always JPEG, and caches them under
  `{sha256}-p{offset}-…v{version}` keys (`page_key` L187, `tile_key` L146,
  `keyed_path` L160) in a disk cache that `cache_sweep.rs` evicts LRU to
  `--cache-max` (10 GiB by default); the sweep's `key()` (L140–168) evicts
  only names it can parse. A page at full size (no `w`, or a `w` it already
  fits) is the member's own bytes, read with no permit. Resizes share
  `GENERATION_LIMIT`, two permits. A page that will not read is a 404 with
  "… could not be read; the server's log says why" (`routes.rs` L131–137).
- **Downloads.** A one-member edition passes its file through, typed by
  `sent_as` (`download.rs` L207–232), which already types a PDF
  `application/pdf`; OPDS's acquisition link follows `advertised_type`
  (L284). A multi-member edition becomes a STORE zip whose every entry's size
  and CRC32 are planned before the first byte (`prepare` L656,
  `member_page_entries`), then streamed with `for_each_member_page` and
  aborted mid-stream if a page differs from its plan (L1046–1063).
- **Fingerprints.** `fingerprints.rs` `due()` (L156–248) takes every derived
  unit whose format is in `PAGED` (L196) in a library with `match_by_content`
  on. The pass (`taiyaku-serve/src/fingerprint_pass.rs`) runs four workers at
  `nice 19` and `ionice -c 3`, decodes every page in full through
  `for_each_member_page`, and reduces it to a 16×16 grid. A changed reader
  signature redoes a row only when the page count changed
  (`numbers_other_pages`, L103–109), so a renderer upgrade alone would not.
- **The RAR pattern.** `taiyaku-read/build.rs` sets `cfg(rar)` from the
  `rar-libarchive` feature; `taiyaku-library`, `taiyaku-serve` and
  `taiyaku-cli` pass the feature down and hold no `cfg` of their own; the
  Dockerfile (L90) builds with it; `lint` and `test` build `--all-features`;
  `default-features` builds without and proves the refusal. The licence page
  lists libarchive unconditionally, its wording saying "in a build with RAR
  support" (`web/src/Licence.tsx` L117–123).

## Design

### 1. The feature and where the code goes

A feature `pdf-hayro` in `taiyaku-read`, passed through `taiyaku-library`,
`taiyaku-serve` and `taiyaku-cli` exactly as `rar-libarchive` is.
`build.rs` gains a second list, `PDF_BACKENDS = ["CARGO_FEATURE_PDF_HAYRO"]`,
declares `cfg(pdf)`, and sets it when any is on. **Off by default**, as RAR
is (decision D1).

`taiyaku-read/src/pdf.rs` holds the page rules and two traits, `Backend`
and `Document`; `pdf/hayro.rs` is the only backend. As built:

- `Backend::signature()`, the backend's part of the reader signature.
- `Backend::open(bytes: Vec<u8>) -> Result<Box<dyn Document>, Refusal>`:
  parse the whole document, from bytes it keeps for the document's life.
- `Document::page_count() -> usize`.
- `Document::page_box(page) -> (width_pt, height_pt)`: CropBox ∩ MediaBox,
  turned by `/Rotate`.
- `Document::measure(page) -> Measure`: interpret the page with a device
  that records each image drawn (its declared width and height and the
  transform it is drawn under) and whether any visible glyph or path is
  painted, and rasterises nothing. hayro's `Device` trait has the hooks
  (`draw_image`, `draw_glyph_run`, `draw_path`).
- `Document::render(page, width, height) -> Result<Vec<u8>, String>`: the
  page drawn on white at exactly that size, as RGB. `pdf.rs` works out the
  size (§2).

`Archive` gains `#[cfg(pdf)] Pdf`, and `archive_of` returns it for
`Format::Pdf`. `unsupported_container` names "a PDF" only under
`cfg(not(pdf))`, and `refuse_unsupported_container` gives a PDF in a build
without the feature the RAR-style sentence: "this is a PDF, and this build of
taiyaku reads no PDF (it was built without the pdf-hayro feature)". `PAGED`
gains `#[cfg(pdf)] Format::Pdf`.

Every `Archive` consumer gets a `Pdf` arm:

| Function | A PDF's answer |
|---|---|
| `member_pages` | the page tree's count; an open that fails is the error |
| `member_page_names`, `archive_page_names` | `page-0001.jpg` … numbered from 1, zero-padded to four digits or to the count's width if wider. A name never reaches the user; `.jpg` lets `content_type`'s fallback and a download's entry name agree with the bytes |
| `member_unread_entries` | none: a PDF has no companion entries |
| `member_page(path, i)` | page *i* rendered at the size rule's long edge (§2), encoded as §3 says, under §4's caps |
| `member_page_entries`, `for_each_member_page` | every page rendered as `member_page` renders it, sized and CRC'd from the bytes made |
| `member_page_sizes` | refused, naming the PDF: its pages have no byte size until rendered, and a page-size list of renders would sign nothing a CBZ copy could match. `signature.rs`'s callers must skip such a copy rather than fail the run (left to the builder to confirm, §Left to the builder) |
| `median_page_height` | the median of the size rule's heights (§2), from `measure` and `page_box`, with nothing rasterised |
| `member_digest` | unchanged: the file's sha256 already works |
| `read_member` / `read_edition` | every page rendered, as for a zip |
| `archive_page`, `archive_page_at`, `archive_page_bounded` | refused, "not a ZIP archive", after a full load (O861) |

`reader_signature("pdf")` is §6's string under `cfg(pdf)` and `None`
otherwise.

### 2. Render size

`member_page` renders a page at long edge

    L = min(4096, max(image, vector, 1024))

- `image` is the long edge at which the page's densest drawn image keeps its
  own pixels: the page box's long edge in points times that image's pixels
  per point along its denser axis, the most of any image that counts. Only an image covering at least a quarter
  of the page box counts, so a thumbnail inset does not set the size. A page
  with no such image has `image = 0`.
- `vector` is 2400 when the page paints any visible glyph or path, and 0
  otherwise. Invisible OCR text (render mode 3, or a fill alpha of 0) is not
  visible.
- 4096 is `cover::MAX_FIT_LONG_EDGE`, the largest size the reader asks for,
  so nothing is rendered that no client can request. 1024 keeps a page drawn
  from a tiny image from coming out tiny.

Measured on the samples (`dpi.json` beside the spike report), counting only
images:

| Sample | Pages | Pages with no large image | Image resolution (dpi) | `image` long edge (px) | `L` from images alone |
|---|---|---|---|---|---|
| 02 xkcd | 12 | 3 | 300–600 | 2625–5628 | 2625–4096 |
| 03 Calvin and Hobbes | 20 | 0 | 99–142 | 1086–1562 | 1086–1562 |
| 04 comic | 12 | 0 | 300–600 | 1662–5632 | 1662–4096 |
| 05 magazine | 12 | 0 | 190–192 | 2093–2113 | 2093–2113 |
| 06 OCR magazine | 1 | 0 | 300 | 3084 | 3084 |
| 07 rotated card | 2 | 0 | 300 | 1049 | 1049 |
| 09 scan | 16 | 0 | 175–192 | 2472–2544 | 2472–2544 |
| 10 scan, OCR | 16 | 0 | 300 | 3238–3318 | 3238–3318 |
| 11 Google scan | 20 | 1 | 150–600 | 1600–6400 | 1600–4096 |
| 12 72 dpi scan | 16 | 0 | 72 | 799–1287 | 1024–1287 |
| 14 TeX | 26 | 26 | none | none | 2400 (vector) |
| 19 art book | 23 | 3 | 121–206 | 2382–5949 | 2382–4096 |
| 21 woodblock | 16 | 0 | 300 | 3064–3165 | 3064–3165 |
| 22 en/zh | 13 | 0 | 150–300 | 1256–2512 | 1256–2512 |
| 23 Latin | 19 | 1 | 300–600 | 2816–5728 | 2816–4096 |
| 24 fr/en | 12 | 0 | 360 | 4120–4144 | 4096 |
| 25 it/en | 10 | 0 | 400 | 3270 | 3270 |
| 26 en/ja | 9 | 6 | 200 | 2678 | 2678 |
| 13 stand-in | 507 | 499 | 190–445 | 1757–4114 | 1757–4096 |

Pages that also paint visible text or paths rise to at least 2400. Scans
render at their own resolution, so a 99 dpi Calvin and Hobbes page is not
blown up to a size its pixels cannot fill, and the reader's `w` resizes
downward from there (`cover::cached_or_generated_page` hands back a page
that already fits rather than enlarging it).

The aspect ratio is the page box's. `pdf.rs` works out the short edge
itself, the long edge times the box's ratio rounded to the nearest pixel, and
hayro draws to exactly that width and height, so tests pin both edges.

### 3. Output format

**JPEG at quality 90 for every page**, greyscale where every rendered pixel
is grey, colour otherwise (decision D2). Measured on the spike's 2400 px
renders of every sample (`formats.json`):

- JPEG at 92 was 4 to 8 times smaller than PNG on photographic and scanned
  pages (sample 05: 2,086 KiB against 7,820 KiB a page) and encoded in 5–19 ms
  against 33–876 ms.
- PNG won only on flat greyscale pages: 12 (114 KiB against 760), 13 (231
  against 544) and 11 (213 against 278).

One format keeps `cover.rs` as it is: its cache holds only whole JPEGs
(`whole_jpeg`, L598), the sweep's `key()` parses only `.jpg` and `.zst`, and
a download names its entries by extension. No `cover.rs` format version
changes, since no existing cached file changes meaning. The `image` crate's
encoder is pure Rust, so the same pixels give the same bytes.

### 4. Memory, concurrency and caps

hayro parses from a byte slice it holds for the document's life, and the
workspace forbids the `unsafe` a memory map would need. So the bytes are kept
by a helper process, one for each open file, which makes every call into
hayro: the open, `measure`, `render` and the JPEG encode (the O862 design,
`2026-12-12-pdf-out-of-process-design.md`). `pdf.rs` keeps the helpers, not
the server:

- **A document cache** keyed by path and `FileStamp`, each entry owning the
  helper that holds its file, under a byte budget, 1 GiB by default and
  settable (§4.1, decision D3). A load first reserves its file's footprint
  against the budget, the file's size and what its parse and its helper
  process take besides (see "Limits on a page" below), and waits while the
  reservation would overrun it, stopping idle helpers least recently used
  first. At most 16 helpers live at once, and a load past that stops an
  idle one the same way. A file whose footprint is larger than the whole
  budget waits until nothing else is held and is dropped as soon as its last
  user lets go. Two callers wanting the same file share one load. So the
  helpers' reservations come to at most the budget, or one helper larger than
  it; between pages a helper may hold up to half its drawing allowance past
  its footprint, since one that holds more makes way (below).
- **A render limit**: `min(available_parallelism, 4)` permits, one held by
  each helper running a job, a page or a measure, so at most 4 pages draw at
  once across every file. A helper runs one job at a time, so a second
  request for the same file waits for the first. Today a full-size page read
  takes no permit and runs on tokio's blocking pool, which would otherwise
  run as many renders as requests.
- **Pixel caps**, checked by `measure` before `render`: a page is refused
  when the images it draws declare more than 256 megapixels in all. The cap
  is a count of what a page's images declare, not a bound on the memory or
  time a page takes: a decoder can hold several bytes a pixel while it works,
  and drawing a page's patterns and paths takes memory and time no image
  declares (see "Limits on a page" below). Each image counts
  at no less than the size hayro decodes it at:
  - the larger of `/W` and `/Width` by the larger of `/H` and `/Height`,
    since hayro reads the short key where a stream holds both;
  - a CCITT image as wide as the widest `/Columns` its decode parameters
    give, and at least 1728, hayro's default, whatever `/Width` says, since
    hayro fills that width before it decodes a row;
  - a JBIG2 or JPEG 2000 image at its codestream's size where that is
    larger, read with hayro's own decoders, `hayro-jbig2` and
    `hayro-jpeg2000`. One behind another filter counts as over the cap
    where a page draws it, since only decoding that filter would find its
    size.

  An image counts once a page however often it is drawn, an image drawn
  inline counts as one drawn by name does, and an image's soft mask and
  stencil mask count with it, whatever `/Subtype` their streams give. A page
  that draws through a tiling pattern, a soft mask or a Type 3 glyph, whose
  contents hayro draws apart from the page, is refused when the file's
  largest image, masks included, is over the cap, even if that image is on
  another page (the owner's ruling of 2026-12-11), or when the largest image
  drawn there is. The file's largest leaves out an image whose size only
  decoding would find, which would refuse every such page whether it drew
  that image or not; a page that draws it, there or in sight, counts it.
  `measure` interprets what the three draw with a device of its own,
  through hayro's own `interpret`, which finds an image drawn inline there
  that no stream the file lists holds. It interprets a tiling pattern or a
  soft mask once for each of hayro's keys. A key holds no depth, and
  hayro's nesting limit of fifty levels may cut content short where it is
  met and not where it is met again nearer the page, so a page whose
  content drawn through the three comes within reach of that limit is
  refused with a sentence of its own (§7), and `measure` interprets nothing
  more out of sight once it finds one. It interprets a Type 3 glyph each
  time it is shown, since a glyph whose stream and font name no resources
  draws with those where it is shown, which the key leaves out. So the cap counts in all the
  images a page draws itself, and what it draws through those three one
  image at a time. One route stays open (O863): an image mask
  painted with a tiling pattern, whose paint hayro hands over only once the
  mask is decoded, so `measure` never sees the pattern. The output is at
  most 4096 × 4096, 64 MiB of RGBA. The largest drawn image on any sample is
  about 31 megapixels (sample 11's 600 dpi JBIG2 pages, 02's 600 dpi
  images).
- **Limits on a page** (the O862 design's "The limits"). hayro offers no way
  to stop a render and a thread cannot be killed, but a process can. A page
  job, a draw or a measure, has 30 s; at its deadline the server kills the
  file's helper and refuses that page (§7). A helper sets its own memory
  limit, `RLIMIT_DATA`, before it reads its file: the file's footprint plus
  a drawing allowance of 1 GiB, so a page whose drawing needs more aborts the
  helper and is refused the same way. The footprint is the file's size, plus
  16 MiB and 35 % of the size for its parse, plus 64 MiB for the process,
  set from 27 of the owner's PDFs (`docs/notes.md`, "O862: PDF pages out of
  process"). The helper also sets its core-dump limit, `RLIMIT_CORE`, to 0,
  so a helper stopped at its limit leaves no dump as large as that limit. An
  open has 30 s and 64 s more per GiB of the file, rounded up to a whole
  second. A page that stops its helper costs its own file alone: other
  files' helpers and their pages go on, and the file's next job starts a
  fresh helper, which opens the file again. Memory a helper frees after a
  page still counts against its limit, so after each job a helper left with
  less than half the drawing allowance under its limit exits cleanly, and
  the next job starts a fresh helper; a job that meets a helper just exited
  so runs once more on a fresh one (the owner's ruling, 2026-12-13). A page
  that runs past the memory limit of a helper that has taken a job before
  runs once more on a fresh one too, so a page is refused for memory only
  when a fresh helper cannot draw it. The spike's slowest page took 555 ms,
  and none of 100 corrupted files took over 0.5 s to open and draw five
  pages; the slowest of the 8,447 pages drawn to set the limits took
  731.2 ms.

#### 4.1 Setting the budget

The budget is set as the page cache's cap is, by the same rules
(`taiyaku-cli/src/main.rs`, `serve_options`, L1364):

- `taiyaku serve --pdf-memory <size>`, or else the environment variable
  `TAIYAKU_PDF_MEMORY`, or else 1 GiB (`DEFAULT_PDF_MEMORY`). The flag wins
  and the variable is not read beside it, as `--cache-max` wins over
  `TAIYAKU_CACHE_MAX`.
- A size as `cache_size` reads it: a byte count, optionally followed by K, M,
  G or T in either case, as powers of 1024. A value that is not a size
  refuses to start, naming the flag or variable, rather than falling back to
  the default. `0` is refused too, since a budget of nothing would hold one
  document at a time and say nothing about it: "… is not a budget: give a
  size above 0".
- `ServeOptions` gains `pdf_memory: u64`, and `serve` hands it to
  `taiyaku_read` at start (a `pdf::set_memory_budget`, before the listener
  binds). Every other command that reads PDFs, `library scan` among
  them, takes `TAIYAKU_PDF_MEMORY` or the default.
- Both are accepted in a build without `pdf-hayro` and change nothing there,
  so one deployment's settings work with either build.
- `README.md` documents both beside `--cache-max` (L710), with the
  guidance that the budget bounds the helpers held, each counted whole (its
  file, its parse and its process, §4), not the pages they draw: set it
  above the footprint of the largest PDF a reader opens often, its size and
  35 % more, plus 80 MiB. A file whose footprint is over the budget is
  dropped as soon as its last user lets go, so every page request that does
  not overlap another on that file starts a helper that reads and parses it
  whole again, and first empties the cache of idle helpers (O860).
- Tests as `--cache-max` has them in `taiyaku-cli/src/tests.rs`
  (~L3184–3245): the flag, the variable, the flag over the variable, the
  default, a bad size from each source, `0`, and a flag with nothing after
  it.

The owner's own deployment will run with `TAIYAKU_PDF_MEMORY=4G`
(§Owner answers, 3); the code's default stays 1 GiB.

`MAX_DECODE_ALLOC` (3 GiB) still bounds every `image`-crate decode of a
rendered page downstream, as it does for any page.

### 5. Caching

**Pages are rendered per request at full size; their resized forms are
cached as every page's are** (decision D4). The reader asks for fitted sizes
(`?w=`), and `cover::cached_or_generated_page` caches each fitted page, tile
and cover already, so a page turn renders once per page and size and then
reads the cache. A full-size page (OPDS page streaming, or the reader's
original) renders each time, which the spike measured at 25–475 ms median
per page on four cores.

**Keys carry the renderer.** A renderer upgrade must not serve last
version's pixels from the cache. A member whose path ends in `.pdf` (any
case) gets a render tag in its cache keys and ETags: `page_key`, `tile_key`,
`keyed_path` and the cover's `?v=` gain `-x{tag}`, the first eight hex digits
of the sha256 of `reader_signature("pdf")`. The tag is taken from the name so
that the 304 path stays free of reads; a PDF not named `.pdf` keeps untagged
keys, and after an upgrade its derivatives stay stale until the sweep evicts
them. The sweep's `key()` learns the tagged form, or tagged files would count
toward the cap and never leave.

**As built (PR 2).** The full-size page's `ETag` carries the tag too
(`{sha256}-p{offset}-x{tag}`): a full-size PDF page is a render (O106). A PDF
edition's cover address, which the server builds, carries it, so a cover is
sent immutable under its `?v=`. The reader builds a page's and a strip tile's
`?v=` itself, from `/api/me`'s `asset_versions`, with no tag, so a PDF page or
tile asked for there does not match the server's tagged version: it is sent
`private, no-cache` and revalidated against its tagged `ETag`, never stale, at
one 304 a request. The owner accepted that for PR 2 on 2026-12-13, and O886
has the web add the tag. O886 closed on 2026-12-14: `GET /api/me` sends
`asset_versions.render_tags`, `taiyaku-wasm` exposes `WasmSidecar::memberPath`,
and `web/src/assetVersion.ts` appends the matching tag so PDF pages and strip
tiles are sent `immutable`
(`docs/superpowers/specs/2026-12-14-o886-pdf-image-version-design.md`).

### 6. The signature

    pdf:hayro-0.10.0:r1:jpeg90:1024-2400-4096:q256mp

The engine and its version, then taiyaku's own render version (`r1`, raised
by any change to how a page is drawn that the rest does not name), the
encoding, the size rule's three numbers and the pixel cap. hayro is pinned
with `=` in `Cargo.toml`, and a test fails when the version in the signature
and the one in `Cargo.lock` disagree. Changing any part recounts every PDF
without hashing it (the page count will not change, but the row says which
renderer counted it) and changes the cache tag (§5).

### 7. Refusals

| Case | What happens |
|---|---|
| Encrypted with an owner password only (permissions) | Read normally. The spike made AES-256 and RC4 copies of sample 14 with an empty user password, and hayro rendered them byte-identically to the original |
| Needs a user password | Refused at the count: "{path}: this PDF needs a password to open, and taiyaku asks for none". The scan prints its uncounted line, and the next derive lists it under "Pages could not be counted" |
| Will not parse (cut short, no trailer, not a PDF) | Refused at the count: "{path}: not a readable PDF: {cause}". hayro recovers a broken `startxref` by rebuilding the cross-reference, as the spike's hostile copies showed |
| Opens with no pages | Refused at the count, "{path}: a PDF with no pages", by the path a zip with no pages takes |
| One page over the pixel cap, or whose render errors | `member_page` refuses that page alone. Its route answers the existing 404, the reader shows what it shows for a damaged zip page today, and every other page reads. The page count, and so every place in the volume, is unchanged |
| One page whose content drawn through a tiling pattern, a soft mask or a Type 3 glyph comes within reach of hayro's nesting limit (§4) | `member_page` refuses that page alone, as it does one over the cap: "{path}: page {n} nests what it draws too deeply to measure, so taiyaku does not render it" |
| A page still drawing or measuring at its deadline (§4) | `member_page` refuses that page alone, as it does one over the cap: "{path}: page {n} took longer than {s} s to draw, so taiyaku stopped it" |
| A page that runs past the memory limit of a helper that had taken no job before (§4) | The same, as "{path}: page {n} needed more memory than taiyaku allows a page, so taiyaku stopped it" |
| A helper that stops any other way during a page | The same, as "{path}: page {n} stopped its reader unexpectedly" |
| A page that is slow | Served late. See §4 |

A recount that fails stores the new signature with no pages (§What exists),
so a damaged PDF is listed on every derive's report until the file changes.
That is the existing behaviour for any uncounted file, kept as it is. Once
PR 2 wires the scan, an open that may have failed for the machine's sake,
stopped by its deadline or by a death other than memory, or whose helper
would not start, is not stored, so the next scan counts the file; an open
that dies of memory is stored as uncounted, as "{path}: not a readable PDF:
opening it needed more memory than taiyaku allows".

A page that stopped its helper at its time limit, or at the memory limit of
a helper that had taken no job before, is remembered in memory, by path,
stamp and page, and refused at once without starting a helper until the file
changes or the server restarts; a page past the memory limit of a helper
that has taken a job before runs once more on a fresh one first (§4). A page
whose helper stopped any other way, and an open that failed for the
machine's sake, are the machine's as likely as the file's, so each is
remembered for 10 minutes and then tried again; a failed open is forgotten
at once when the file next opens, and while it is remembered each page of
its file is refused at once with the open's sentence, without starting a
helper. At most 4,096 are remembered, every file's together, the oldest
forgotten first.

### 8. Reading direction and spreads

**Direction.** A work derive creates whose every edition's members are all
PDFs reads left to right, unless every such member declares
`/ViewerPreferences /Direction /R2L`, in which case it reads right to left.
Any other new work keeps the right-to-left default. Existing works are not
touched, and no PDF work exists before this change, since `admit` refuses
PDFs today.

On the samples, no PDF declares `/R2L`; 25 and 26 declare `/L2R`. So every
English book and magazine opens left to right, and **sample 21, vertical
classical Chinese, opens left to right too, which is wrong for it** (owner
answer 2: accepted until then). Its fix is the per-work direction spec C4
names.

**Spreads.** For a PDF edition, derive computes spread flags from the page
boxes with `taiyaku_core::spread_flags`, the aligner's rule, and the import
under `Scope::Scan` writes the document's flags for an edition that holds
none, still carrying any it holds. On the samples:

| Sample | Landscape pages | Flagged |
|---|---|---|
| 21 woodblock spreads | 16 of 16 | 16: each shown alone, whole |
| 26 en/ja | 9 of 9 | 9 |
| 02 xkcd, near-square pages | 12 of 12 | 12 as first written, each shown alone; none under the near-square rule below |
| 07 rotated card | 2 of 2 | 2 |
| 19 art book | 22 of 23 | 19; three pages at 2.36:1 fall outside the rule's 1.7–2.8 band and pair two-up |
| 12 scan | 3 of 16 | 1 |

A flag makes a page two half-slots that the reader always joins into one
wide image, so a flagged PDF page is never paired with its neighbour.
Positions and notes are stored as slots, so the flags must be written before
anyone reads the edition; they are, since the work is new on the scan that
admits it.

**As built (PR 2): the layout is read at the scan.** No derive opens a PDF to
read its layout. A full derive still reads a PDF's bytes to hash them, and
opens a PDF that is one of an edition's copies to measure its page height. The
helper that counts a PDF at the scan also reads its pages' boxes and whether
it declares `/R2L`, and the scan stores the direction and the spreads the
boxes give with the count in `scan_entry.layout` (migration 045, beside a
`held_layout` held where `held_title` is, O320); derive takes the direction
and the spreads from there. So an early pass still opens no file (O314), a
work left as it stands takes no write lock (O272), and a busy machine's
`TryLater` leaves the layout to be read with the next scan's count. Spread
flags are decided per file, `spread_flags` over that file's boxes alone, and
moved by the pages of the members before it; that differs from a per-edition
baseline only for an edition of several PDFs. The same migration frees the PDF
rows a build that read PDFs before admitting them stored under the PDF
signature with no count, so the first scan after the upgrade counts them.

**Near-square pages (the owner's ruling of 2026-12-14).** In an edition with
no portrait page, a page counts as a spread only when it is clearly wide, in
every format: such an edition's ordinary page is half its median page, which
every page of an edition of near-square single pages doubles. The owner
asked for an aspect of about 1.2, confirmed on real material, and the aspects
of the owner's PDFs set it at 1.2 times as wide as it is tall. On those PDFs
this changes xkcd (sample 02) and one square advertisement, which now flag
none (`docs/notes.md`, "PDF reading PR 2: the system (2026-12-14)"). What the
match scorers give changes with it, so by each scorer's version rule
`SCORER_VERSION` and `CHAPTER_SCORER_VERSION` rise to 2, and a deploy scores
every fingerprinted volume and loose chapter once more. A real
spread among near-square pages is still missed, as the baseline stays half
the median.

### 9. Downloads

- **One-member PDF edition**: the PDF, as now.
- **A multi-member edition holding a PDF**: refused before the body starts,
  with a sentence naming the PDF and saying that each member downloads on its
  own (`download::member`, which passes a PDF through). Decision D5.

### 10. Fingerprints

**PDFs are not fingerprinted in these PRs** (owner answer 1).
`fingerprints::due()` passes over a unit whose format is `Format::Pdf`, with
a test. Content matching was built for manga editions across releases, and
there is no PDF under Manga. Including them would mean, on the first pass:

- rendering every page of every PDF in a library with `match_by_content` on
  (on by default), then decoding each render again in full: about 36,600
  pages at the libraries' median of 164 pages, more given the 50 files over
  500 pages;
- at the spike's per-page cost on four cores (about 25–475 ms to render plus
  5–20 ms to encode and as much again to decode), roughly an hour of CPU at
  `nice 19` on that machine for the median case and more on the NAS, which
  was not measured;
- up to four large documents held at once, one per worker, which §4's budget
  would serialise rather than allow.

Fingerprinting PDFs later is a one-line change to `due()` and a first pass,
but the owner's point is that a PDF usually has its match in an EPUB, which
page fingerprints cannot find. §Future work: matching PDFs gathers ideas for
that.

### 11. Admission and the rest of the system

- `PAGED` gains `Pdf` under `cfg(pdf)`, so `is_readable`, `admit`,
  `rules/shape.rs` (L66, L87; its module doc at L14–19 changes),
  `finished.rs` (L435) and `fingerprints.rs`'s `paged_signatures` follow.
- `libraries::books` (L353–380) counts `pdf` only while
  `Format::Pdf.is_readable()` is false, and `LibraryPage.tsx`'s sentence
  (L1314–1325) names only what is still unread: "fixed-layout EPUB" alone in a
  build with the feature. *As built:* the libraries list sends each library's
  `reads_pdf`, `Format::Pdf.is_readable()`, which the page reads to choose
  its words. A PDF whose count failed in a build that reads PDFs is counted
  neither as a work nor among the books: it is a broken file of a readable
  format, named under the scan report's "Pages could not be counted" as a
  broken CBZ is.
- OPDS `pse:count` follows the sidecar's member page counts
  (`Edition::total_pages`) with no change.
- The licence page gains entries for hayro (MIT or Apache-2.0), the Foxit
  standard-font replacements (BSD-3-Clause, The PDFium Authors) and Adobe's
  CMap resources (BSD-3-Clause), each worded "in a build with PDF support",
  as libarchive's is. `web/tests/Licence.test.tsx` pins the order and the
  wording.
- The root `Cargo.toml`'s `rust-version` rises from 1.91 to 1.92, hayro
  0.10.0's own floor, and with it `lint`'s check at the declared version.
- The Dockerfile's server stage builds with
  `--features rar-libarchive,pdf-hayro`. `lint` and `test` already build
  `--all-features`. `default-features` keeps proving the build without it.
- `docs/notes.md` and `docs/status.md`: the L10047/L10074 paragraph, and any
  row a review opens, numbered by the importer.

## Decisions (my calls; the owner can overturn any)

- **D1. Off by default.** A pure-Rust engine could be on, but on by default
  would mean every internal dependency declaring `default-features = false`
  to let a build leave it out, and the `default-features` job would no
  longer prove the refusal. Off keeps RAR's pattern line for line. A plain
  `cargo run` then reads no PDF; `scripts/check-all.sh`, CI's `lint` and
  `test`, and the container image all build with it.
- **D2. JPEG 90 for every page** (§3), not PNG for text pages: one format
  through every cache, at a fraction of the bytes, with the cost a little
  ringing around text at full size, which the reader's fitted sizes resize
  away.
- **D3. A 1 GiB document budget by default**, set by `--pdf-memory` or
  `TAIYAKU_PDF_MEMORY` (§4.1). The
  largest Comics PDF is 633 MB, so it fits beside small ones; sample 21's
  1.6 GB opens alone. Counted as its helper's footprint (§4), the 633 MB
  file reserves 895.4 MiB, which leaves room for one small file beside it.
- **D4. No new full-size page cache** (§5). The fitted sizes the reader asks
  for are cached already; a full-size cache would duplicate every PDF's
  pages on disk for OPDS alone.
- **D5. Refuse a multi-member zip holding a PDF** (§9), rather than rendering
  every page twice to plan and stream it (for a 1,350-page file, minutes
  before the first byte) or zipping the PDF itself, which makes a CBZ no
  comic reader opens.
- **D6. Spread flags from page boxes, for PDF editions only** (§8). The same
  rule for CBZ editions would need every page's image header read at scan
  time, a change of its own.
- **D7. Direction from the PDF's own `/Direction`, else left to right** (§8).

## The two PRs

**PR 1, the backend (`taiyaku-read`).** The feature, `build.rs`,
`pdf.rs` and `pdf/hayro.rs`, the `Archive::Pdf` arm in every function in
§1's table, `reader_signature`, the refusal wording, `median_page_height`,
the document cache, the render limit and the caps. Generated fixtures under
`crates/taiyaku-read/fixtures/pdf/` with a `make.py` (Python standard library
only, writing PDF syntax and Flate images by hand) and a manifest of names
and sha256, as `fixtures/rar/` has, read through `test_support`:

- one colour per page, in order;
- a page with `/Rotate 90` and a page with a CropBox inside its MediaBox;
- a page drawing one image of known resolution, and a vector-only page, for
  the size rule;
- a page whose image declares more pixels than the cap;
- an owner-password copy and a user-password copy (made by `make.py` with
  RC4, which the standard library can do), a file cut short and one with no
  pages.

The rust-version bump, the Dockerfile feature and the licence page entries go
in this PR, since the feature exists from it.

**PR 2, the system.** `PAGED` and admission, `libraries::books` and the
library page's sentence, direction and spread flags in derive and import,
the cache tag and the sweep, the download refusal, the fingerprint
exclusion, and the docs. `scan::pages_of` counts a PDF with
`count_member`, which reads its layout with its count (§8), not
`member_pages`: `member_pages` answers a failed open remembered for page
reads at once, as a bare `String` the scan would store as uncounted, where
`count_member` tries the file again. A
`CountFailure::TryLater` is stored as nothing the next scan trusts: the row
keeps no `counted_by`, and `counted_by` NULL makes the next scan count the
file again. The O862 design's three scan rows join the table below, proven
at the scan; the O862 PR proves them at `count_member_pages`. From PR 2,
`taiyaku-library`'s and `taiyaku-serve`'s tests reach a PDF page, and run
helpers as `taiyaku-read`'s do, by re-executing their own test binary,
through a `test_support` installer and an entry macro added then.

**PR 2 as built** departs from the list above where the owner approved it on
2026-12-13: the layout read at the scan and stored, with migration 045
freeing the PDF rows earlier builds stamped uncounted (§8); the full-size
page's tag, and the reader's own `?v=` left untagged for O886 (§5); no change
to `signature.rs`'s callers (below); tests that used a stub PDF to mean "a
format nothing reads" use a 7-Zip file, which no build reads, or, where they
count the books a build cannot read, a fixed-layout EPUB; and
two test hooks in `taiyaku-read`'s `test_support`,
`use_this_test_binary_as_pdf_helper` with the `pdf_helper_entry!` macro, and
`pdf_opens_under`, which has a helper opening a file under one test's own
directory run out of time or of memory, so tests at once in one process stay
apart. The near-square rule (§8) came from the checks on real material.
O861 closes: no caller asks a PDF for an entry by name through
`archive_page` or `archive_page_at`. PR 2 opens O886; O892 and O893 for the
two-page reader; and O897 for a PDF named with a leading number.

**Tests that fail first.** Each watched red against a hand-applied defect,
then restored:

| Test | Defect |
|---|---|
| A scan of a directory holding a generated PDF derives a work with the right page count | drop the `PAGED` entry |
| Page *n* is served as an image of page *n*'s colour, for every *n* | swap two pages in `member_page` |
| A rotated page's served width and height | ignore `/Rotate` |
| The size rule's long edge for the image page and the vector page | drop the image term; drop the vector floor |
| A page over the pixel cap is refused, and its neighbours read | skip `measure` |
| A user-password PDF is refused with its sentence; an owner-password one reads | open with no decryption |
| A malformed PDF is refused without a panic | (already red before the backend exists) |
| A build without the feature refuses a PDF by name | under `cfg(not(pdf))`, in `default-features` |
| A PDF work reads left to right; one whose members declare `/R2L` reads right to left | keep the constant |
| A PDF edition's landscape pages are flagged spreads on the scan that admits it | leave `spreads` empty |
| A tagged cache key differs between two reader signatures, and the sweep parses it | drop the tag; drop the `key()` arm |
| A multi-member download holding a PDF is refused before the body | let it plan |
| A PDF unit is not due for fingerprinting | drop the filter |
| The signature's hayro version matches `Cargo.lock` | edit the constant |
| Two loads of one file share one document, and the budget waits | load per call |
| The page count at scan comes from a helper | open in process |
| An open killed at its deadline is not stored as uncounted, and the next scan counts the file | store it as unreadable |
| An open that dies of memory is stored as unreadable | treat it as passing |

## Checks on real material (PR 2)

Not committed and never attached: a scratch server over a library of the
`samples/` directory. Open every sample in the reader at 1440×900 and
390×844: the pixels against the spike's poppler renders, the thumbnails, a
cover, a one-member download, and sample 21's spreads shown whole. Time a
cold page turn on the largest file to hand and read peak RSS with the budget
at its default and at 256 MiB.

## Left to the builder

- Whether `signature.rs`'s callers survive one copy refusing
  `member_page_sizes`. Neither does: the duplicates run
  (`duplicates::resolve_with`) and `inventory`'s rows (`inventory::rows`)
  both pass the refusal up with `?`, so PR 2 must skip PDF copies in both.
  *As built (PR 2): no change. Admission reaches neither: `duplicates` takes
  its copies from the command line and `inventory::walk` keeps only
  directories of page images, so neither reads `PAGED`, and a PDF named to
  `duplicates` is refused with `member_page_sizes`' sentence, as before.*
- How `measure` decides a glyph or path is visible (alpha 0, render mode 3,
  clipped away), within §2's meaning.
- The exact wording of the download refusal and its status code, as
  `download.rs` already refuses a directory member. *As built: a 404, as
  that refusal is, saying "member {ordinal} of `{edition}` is a PDF, and a
  PDF is not packed into a whole edition's download; download each member on
  its own instead". OPDS still offers such an edition's acquisition link,
  which answers that 404.*

## Owner answers (2026-12-09)

1. **Fingerprints**: leave PDFs out for now (§10). The owner would like some
   way to match PDFs eventually, and notes that a PDF generally matches an
   ebook rather than another comic; ideas are below, for a later spec.
2. **Sample 21's direction**: left to right is fine until spec C4's per-work
   direction (§8).

3. **The PDF memory budget is configurable** (§4.1), by `--pdf-memory` or
   `TAIYAKU_PDF_MEMORY`. The code's default is 1 GiB; the owner's deployment
   will set 4 GiB. Asked after the owner learned that hayro holds a whole
   file in memory (a 570 MB file held 611 MB after three pages, where pdfium
   held 49 MB), so a memory map, which would need `unsafe`, stays out of
   scope.

Everything else in the spec stands as written.

## Future work: matching PDFs

Not built by these PRs. A brainstorm for a later spec, cheapest first, none
of it measured. The aim is to tell that a PDF and an EPUB (or two PDFs) are
the same book, so a PDF can join that book's work as an edition.

- **Metadata at scan time.** A PDF's Info dictionary and XMP can carry a
  title, author, language (`/Lang`) and sometimes an ISBN; an EPUB's OPF
  carries `dc:title`, `dc:creator`, `dc:language` and `dc:identifier`. An
  ISBN match is near-certain; a normalised title plus author is a strong
  candidate to propose, not to apply. It costs a parse, no render, so it can
  run in the scan.
- **Text, where the PDF has a text layer.** Born-digital PDFs (sample 14)
  and OCR'd scans (06, 10) carry text. Normalised word shingles, reduced to
  a MinHash sketch per file, compare against the same sketch of an EPUB's
  blocks (`read_book`); a high Jaccard estimate proposes a match. Whether
  hayro's interpreter exposes enough of each glyph's Unicode mapping to do
  this, or a separate extractor is needed, is to be found out.
- **Length profile.** The book alignment work found length alone aligns
  translations well (`docs/notes.md`, "Books: Harry Potter 1, English
  against Korean, aligned by length"). A PDF's characters per page, from its
  text layer, against an EPUB's block lengths gives a profile that could
  confirm a candidate from metadata, and might work across languages where
  shingles cannot.
- **Cover.** Page 1 rendered small (256 px is milliseconds) against the
  EPUB's cover image, with the existing 16×16 dhash. Cheap, but weak alone:
  editions share covers across printings and change them across releases.
- **Scans with no text layer** (Cambridge's Emma). OCR is the honest route
  and the costly one. A cheaper first step is to propose a match from
  metadata or the cover and let the owner confirm it in the proposals inbox.
- **PDF against PDF.** The page fingerprint as it is, but on a sample of
  pages (say 32, evenly spaced) rendered at a small size, rather than every
  page at full size, would bound the first pass to minutes. Useful for two
  scans of one book, which the libraries may not hold.

Any of these should go through spec C3's proposals inbox rather than move
a PDF on its own, at least until measured on the libraries.
