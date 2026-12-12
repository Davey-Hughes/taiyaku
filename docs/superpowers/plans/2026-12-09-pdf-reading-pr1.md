# PDF reading, PR 1: the backend in `taiyaku-read` — implementation plan

**Goal:** a build with the `pdf-hayro` feature opens a PDF as a paged member in
`taiyaku-read`: every page consumer in `pages.rs` and `page_height.rs` answers
a PDF, page *n* rendered as a JPEG of page *n*, under a shared memory budget, a
render limit and a pixel cap. Nothing admits a PDF yet: `PAGED`, the scan and
derive are PR 2's.

**Spec:** `docs/superpowers/specs/2026-12-09-pdf-reading-design.md`, approved
2026-12-09. Section references (§2, §4.1) point at it. "The two PRs" lists
what this PR holds; this plan adds the budget's setting (§4.1), which the
owner asked for on the day the spec was approved and which is only useful
once the feature exists.

**Base:** `2a8b23f9` with the spec's commit applied.

## Global constraints

- `unsafe_code = "forbid"` holds: hayro parses from bytes the process holds,
  no memory map.
- Off by default (D1). Every `cfg(pdf)` is set by `build.rs`; the crates above
  `taiyaku-read` pass the feature down and hold no `cfg` of their own.
- A build without the feature behaves as `main` does, but in three ways:
  the refusal of a PDF names the feature, as a RAR's does; `serve` takes
  `--pdf-memory`; and every command checks `TAIYAKU_PDF_MEMORY`, so a bad
  value stops every command there too (spec, Goals).
- Tests sit in `src/<module>/tests.rs`. Each new test is watched red against
  a hand-applied defect before it counts.
- Fixtures are generated: `fixtures/pdf/make.py`, Python standard library
  only, no sample PDF. The samples stay outside the repository.
- No attribution trailers.

## File structure

| File | What it holds |
| --- | --- |
| `crates/taiyaku-read/build.rs` | `PDF_BACKENDS`, `cfg(pdf)` |
| `crates/taiyaku-read/src/pdf.rs` | the page rules: names, the size rule, the pixel cap, the encoding, the signature, the document cache and its budget, the render limit, the `Backend` trait |
| `crates/taiyaku-read/src/pdf/hayro.rs` | the hayro backend: open, page boxes, `measure`'s device, render |
| `crates/taiyaku-read/src/pdf/tests.rs` | the rules and the cache, over the fixtures |
| `crates/taiyaku-read/src/pages.rs` | `Archive::Pdf` and an arm in every consumer; the refusal wording |
| `crates/taiyaku-read/src/page_height.rs` | a PDF's heights from the size rule, nothing rasterised |
| `crates/taiyaku-read/fixtures/pdf/` | `make.py`, the PDFs, one `.manifest` each |
| `crates/taiyaku-read/src/test_support.rs` | `pdf_fixtures()` |
| `crates/taiyaku-cli/src/main.rs` | `--pdf-memory` / `TAIYAKU_PDF_MEMORY` |
| `crates/taiyaku-serve/src/lib.rs` | `ServeOptions::pdf_memory`, handed to `taiyaku_read` at start |
| `Cargo.toml`, `Dockerfile`, `README.md`, `web/src/Licence.tsx`, `web/src/licenceTexts.ts` | rust-version 1.92, the image's features, the flag's documentation, the licence entries |

## Task 1: the feature and the cfg

- `taiyaku-read`: `hayro = { version = "=0.10.0", optional = true }`, with
  `hayro-jbig2 = "=0.5.0"` and `hayro-jpeg2000 = "=0.6.0"` optional beside it,
  `pdf-hayro = ["dep:hayro", "dep:hayro-jbig2", "dep:hayro-jpeg2000"]`; `taiyaku-library`, `-serve` and `-cli` pass
  `pdf-hayro` down as `rar-libarchive` is passed.
- `build.rs`: `PDF_BACKENDS`, `cargo::rustc-check-cfg=cfg(pdf)`, set when any
  is on.
- Root `rust-version` 1.91 → 1.92 (hayro's floor); the Dockerfile's server
  stage builds `--features rar-libarchive,pdf-hayro`.

## Task 2: fixtures

`make.py <empty directory>` writes each PDF by hand (objects, xref, trailer)
with Flate images through `zlib`, and RC4 encryption (Standard handler, R2,
40-bit) written out in Python, and a `<file>.manifest` per PDF: its sha256,
its page count, and the facts a test reads (each page's colour, served
box ratio, long edge, a refusal's text). The fixtures:

1. `colours.pdf`: five pages, one flat colour each, the fourth grey.
2. `boxes.pdf`: a 200 × 100 pt page with `/Rotate 90`, and a page whose
   CropBox sits inside its MediaBox.
3. `sizes.pdf`: a page drawing one 1500 × 2000 px image over a 360 × 480 pt
   page (long edge 2000); the same image with a stroked line over it (2400);
   a vector-only page (2400); a page whose only image covers less than a
   quarter of it (1024).
4. `over-cap.pdf`: three pages, the second drawing an image that declares
   20000 × 20000 pixels.
5. `owner-password.pdf` and `user-password.pdf`: `colours.pdf`'s pages,
   encrypted with an empty user password, and with the user password
   `taiyaku`.
6. `cut-short.pdf` (the catalog and page tree written last, then cut off),
   `no-pages.pdf`, `not-a-pdf.pdf` (a PDF header over garbage).
7. `hidden-images.pdf`: five pages. Pages 1, 3 and 4 each hold a
   20000 × 20000 pixel image that the page's own drawing does not show (an
   image's soft mask, an image inside a tiling pattern, an image's stencil
   mask), each refused; page 2 draws one 2000 × 2000 image 70 times, which
   reads; page 5 is one flat colour.
8. `both-keys.pdf`: three pages. Page 1 draws an image declaring 1 × 1
   under `/Width` and `/Height` and 20000 × 20000 under `/W` and `/H`,
   which hayro reads first; page 2 draws a 1 × 1 image whose soft mask
   declares the same; both refused. Page 3 reads.
9. `untyped-masks.pdf`: three pages. Pages 1 and 2 draw a 1 × 1 image
   whose soft mask, and whose stencil mask, declares 20000 × 20000 pixels in
   a stream with no `/Subtype`; both refused. Page 3 reads.
10. `ccitt-columns.pdf`: four pages. CCITT images 1 pixel wide by
    `/Width`: 1 × 20000 with `/Columns 20000`, 1 × 200000 with no
    `/Columns`, and one drawn inline, 1 × 20000 with `/Columns 20000`; each
    refused. Page 4 reads.
11. `hidden-inline.pdf`: five pages. An image drawn inline, declaring
    20000 × 20000 pixels, inside a tiling pattern, a Type 3 glyph, a soft
    mask a fill is painted through, and the same soft mask a 1 × 1 image is
    drawn through; each refused. Page 5 reads.
12. `codestreams.pdf`: four pages. 1 × 1 images whose codestreams declare
    17000 × 17000 pixels: JBIG2, JPEG 2000, and JBIG2 behind
    `/ASCIIHexDecode`; each refused. Page 4 reads.
13. `chained-codestream.pdf`: three pages, and a 10 × 10 JPEG 2000 image
    behind `/FlateDecode`. Page 1 paints through a soft mask that draws no
    image, and reads; page 2 draws the image, and page 3 paints through a
    soft mask that draws it; both refused.
14. `coded-images.pdf`: three pages, each drawing one image whose dictionary
    and data agree on its size: JBIG2 (one MMR region) and CCITT Group 4, both 1728 × 2304
    and black, and JPEG 2000, 600 × 800 and grey. Each counts its own size
    and reads.
15. `inherited-resources.pdf`: three pages. A Type 3 glyph that names no
    resources, shown on the page and then in a form whose resources give its
    names something else: a 1 × 1 image, then a 10 × 10 JPEG 2000 image
    behind `/FlateDecode`; an empty form, then a form holding an image drawn
    inline declaring 20000 × 20000 pixels; both refused. Page 3 reads.
16. `deep-nesting.pdf`: four pages. Fifty-two nested forms each fill with
    one tiling pattern, first met past hayro's nesting limit, which draws a
    10 × 10 JPEG 2000 image behind `/FlateDecode`, an image drawn inline
    declaring 20000 × 20000 pixels, or a form drawing that JPEG 2000 image;
    each refused for coming within reach of the limit. Page 4 reads.
17. `fan-out-masks.pdf`: three pages. A chain of twenty-four soft masks,
    each but the last painting twice through the next, drawn from inside a
    form, which reaches hayro's nesting limit and is refused, and from the
    page, a level short of it, which is not; and, from inside a form, a chain
    like it painting under two transforms that do not commute, so that each
    meeting has a key of its own, which is refused.

`test_support::pdf_fixtures()` reads the manifests; a test holds each file to
its manifest's sha256.

## Task 3: `pdf.rs` and `pdf/hayro.rs`

- `Backend { signature, open(Vec<u8>) -> Result<Box<dyn Document>, Refusal> }`,
  `Document { page_count, page_box, measure, render(page, width, height) }`,
  as §1 lists them; `render` gives RGB at the size `pdf.rs` works out.
  `measure` interprets the page with a device that records each drawn
  image's declared size and transform and whether a visible glyph or path is
  painted (DrawMode not `Invisible`, alpha above 0), and rasterises nothing.
- The size rule (§2): `L = min(4096, max(image, vector, 1024))`, `image` from
  the densest image covering at least a quarter of the page box, `vector`
  2400 when anything visible is painted. The short edge is the page box's
  ratio, rounded.
- The pixel cap: more than 256 megapixels declared by a page's images
  refuses that page, before `render`.
- JPEG 90, greyscale when every pixel is grey (§3).
- The signature `pdf:hayro-0.10.0:r1:jpeg90:1024-2400-4096:q256mp` (§6);
  a test reads hayro's version from `Cargo.lock`.
- The document cache (§4): keyed by path and `FileStamp`, a byte budget
  (1 GiB by default, `set_pdf_memory`), shared loads, LRU eviction of idle
  documents, a file over the budget held alone and dropped on release.
- The render limit: `available_parallelism()` permits around `measure` and
  `render`.
- Panics inside the backend become the page's or the file's refusal.

## Task 4: `pages.rs` and `page_height.rs`

The §1 table, arm by arm. `archive_of` opens a PDF through the cache from
the handle it already holds, so the stamp and the bytes are one file's.
`refuse_unsupported_container` names the feature under `cfg(not(pdf))`.
`member_page_sizes` refuses a PDF by name; `member_entry` finds nothing in
one; `archive_page` refuses it. `median_page_height` answers from the size
rule.

`taiyaku-cli`'s `Signature::of` is reached only through PAGED formats, so a
PDF copy cannot reach `member_page_sizes` until PR 2 admits PDFs; PR 2 checks
this again (§Left to the builder).

## Task 5: the budget's setting (§4.1)

`--pdf-memory <size>`, else `TAIYAKU_PDF_MEMORY`, else
`taiyaku_read::DEFAULT_PDF_MEMORY` (1 GiB), parsed by `cache_size`, refusing
a bad size and `0`. `ServeOptions::pdf_memory`, set in `taiyaku_read` before
the listener binds; every other command reads the variable at start. Both
are accepted without the feature. `README.md` documents both beside
`--cache-max`. The owner's own deployment runs at 4 GiB (spec, Owner answers);
the code's default stays 1 GiB.

## Task 6: the licence page

Entries for hayro (MIT or Apache-2.0), the Foxit standard-font replacements
(BSD-3-Clause, The PDFium Authors) and Adobe's CMap resources (BSD-3-Clause),
worded "in a build with PDF support"; `web/tests/Licence.test.tsx` pins them.

## Tests that fail first (this PR's rows of the spec's table)

| Test | Defect |
| --- | --- |
| page *n* is an image of page *n*'s colour, for every *n* | swap two pages in `member_page` |
| a rotated page's served width and height | ignore `/Rotate` |
| the size rule's long edges on `sizes.pdf` | drop the image term; drop the vector floor |
| a page over the pixel cap is refused and its neighbours read | skip `measure` |
| a user-password PDF is refused with its sentence; an owner-password one reads | open with no decryption |
| a malformed PDF is refused without a panic | (red before the backend exists) |
| a build without the feature refuses a PDF by name | the old wording under `cfg(not(pdf))` |
| the signature's hayro version matches `Cargo.lock` | edit the constant |
| two loads of one file share one document, and the budget waits | load per call; skip the wait |
| `--pdf-memory`, `TAIYAKU_PDF_MEMORY`, precedence, default, bad sizes, `0` | the variable read beside the flag; `0` let through |

## Gate

`scripts/check-all.sh` into a log, quoting its result line; CI's
`default-features` job, which runs `cargo nextest run --workspace` with no
`--features` after a `cargo tree` step that fails if `hayro` is in that
graph, proves the refusal.
