# Paged books in chapter flows (O831)

## Why

On an iPhone, a long book in Page turning mode goes blank part of the way in.
In *Bleak House* everything past about 56% shows an empty page: the layout,
the page count and the saved place are right, but nothing is painted. The
owner hit it dragging the progress line on 2026-12-09, and it is on main.

The cause is in WebKit. It does not paint a positioned or translucent box
(a "layer") whose top lies more than 2^20 = 1,048,576 CSS px down a
multicolumn flow, and in a flow longer than that it also loses the last
column's content, layers or not. The paged reader lays a whole book out as one
multicolumn flow (`.book-text`), and `book.css` makes every block a layer
(`.book-text [data-block] { position: relative }`, for the note dots).
Chromium and Firefox draw every page.

The investigation and its evidence:
`~/.local/state/agents/taiyaku/webkit-paged-paint-limit/report.md`
(§1–§4 the limit, the minimal repro and the matrix; §5 a code map of the paged
reader; §6 what the per-block layers cost).

## What the owner decided (2026-12-09)

- Split the book into several paged flows, each under the limit, with the
  whole book still loaded (approach 1 below), rather than dropping the layers
  only or loading only nearby chapters.
- **Each chapter starts on a new page by default**, and a setting turns that
  off; with it off the book breaks only where the limit forces it.
- A "chapter" is **one of the EPUB's own files** (a spine document), which the
  server marks, not a Contents entry (a run of headings). Pictures stay with
  the file they came from, at the cost of a one-time re-fetch of book images.
- **A second PR** removes the per-block layers for speed (§PR 2).
- **The Chromium page turn** is measured before and after PR 1 (see Checks).
- Nothing planned relies on blocks being positioned (searched 2026-12-09: open
  rows, the book specs, plans and notes); only the note dots and verse numbers
  use it today.

## Goals

1. Every page of every book paints in WebKit in every paged layout: one page,
   two pages, vertical (one page and two, in both of the engines' vertical
   paths), compared and interlinear, at every text size.
2. In Page turning mode, each EPUB file starts on a new page, by default.
3. A setting, **Start chapters on a new page**, on by default, turns that off.
4. The reader's place, page numbers, turning, the progress line, Contents and
   Search jumps, look-up, notes, mentions, figures and the book end behave as
   they do today, across flow boundaries.
5. One code path in every browser: no user-agent or engine check decides
   whether a book is split.

## Non-goals

- O830 (WebKit opens a vertical page at block 0). The investigation found it
  unrelated (report §4).
- Loading only the chapters near the place (approach 3; O814's territory).
- Chapters always starting on a right-hand page, as print does.
- Scrolled mode. It has no multicolumn flow and does not blank; it is
  unchanged.
- Breaks at Contents entries or headings.

## Anti-goals

- The reader's place moving when a book opens, when the setting is toggled, or
  when the text size or window changes.
- Page breaks that move when the text size or window changes.
- A blank page in WebKit at any tested size or layout.
- A book opening slower than on main beyond run-to-run spread, unreported.

## Constraints

- No dependency changes and no `cargo update` until the haiyaku 0.2.3 lock
  move lands (after about 2026-12-10 13:00Z).
- The O332 lane (paged figure lazy loading) changes `bookImageLoading.ts` and
  `Figures` in `BookReader.tsx` and is ahead in the queue: rebase onto it.
  The O332 PR files the O831 row; PR 1 closes it.
- CI never runs the browser project, and the WebKit and Firefox instances in
  `web/vite.config.ts` run only the files they list: new WebKit tests go on
  that list, and only a local gate covers them.
- Changing what `/book` sends means a `BOOK_CACHE_VERSION` bump, which makes
  every browser fetch every book's text and images once more (O781).
- Logical properties throughout, so vertical text keeps working
  (`2026-11-16-book-search-and-vertical-design.md`).

## Approaches considered

1. **Several flows, each under the limit, the whole book loaded (chosen).**
   Fixes both WebKit defects, and anything that is a layer stays safe. Every
   paged helper that assumes one flow has to work across flows: the biggest
   change of the three that fix the bug.
2. **Drop the per-block layers and add an empty last page.** Smallest, but
   anything positioned or translucent added later past the limit vanishes
   again, the second defect needs a trailing-page workaround, and taps and
   selection past 2^20 stay untested. Kept as PR 2, for speed only.
3. **Load only the chapters around the place.** Would also speed opening, but
   page numbers and the readout lean on whole-book layout today. Its own later
   project if ever.

Within 1, breaks at **EPUB files** were chosen over **Contents entries**: it is
how other EPUB readers paginate and how the publisher laid the book out, it
does not depend on heading detection (titles set as styled paragraphs, section
headings inside chapters), and the server already knows each block's file
(`book.rs`'s `document_at`). Its cost: EPUBs that a converter split by size
get a break mid-chapter; the setting removes those.

## PR 1: chapter flows (closes O831)

### What the reader is sent

`/api/works/{work}/book` marks where each spine document starts, so the reader
can tell which file every block **and every figure** belongs to.

- Blocks: `taiyaku-read`'s `Block.id.document` already holds the file.
- Figures: a figure is placed only as `before` a block, so one that ends file
  A and one that opens file B arrive alike. `taiyaku-read`'s `Figure` gains
  its document, and a figure stays with its own file: a chapter's closing
  picture ends that chapter's flow, and one that opens a file starts the new
  one. (Owner, 2026-12-09: keep pictures with their chapter and pay the
  re-fetch below.) In compared, where a row is never split across flows, a
  closing picture of the edition read stays in its row and so opens the next
  flow (accepted by the owner with the plan, 2026-12-09). A figure that is
  its document's whole content is already marked `page` and given a page of
  its own; it is a file of its own here too.
- This changes the book kept on disk, so `BOOK_CACHE_VERSION` goes up by one
  (with `book/tests.rs`'s `KEPT_OUTPUT`), and with it `BOOK_RESPONSE_VERSION`
  for the new field. After the deploy every browser fetches every book's
  images once more, the server reads each book again on its first open
  (O781), and every edition pair is aligned again on its first request, since
  the alignment cache is named by the same version; the PR body says so.

### What a flow is

- **Setting on (the default):** one flow per file, and a file whose content
  is too long for one flow is cut into several at block boundaries.
- **Setting off:** a flow is a run of whole files, closed at the start of the
  file that would take it past the budget; a single file too long for the
  budget is cut at a block boundary as above.
- **Where cuts fall is worked out from the book's data, not from layout**, so
  they do not move when the text size or the window changes. The budget is
  set from a measured worst case (the largest text size, the narrowest page
  the reader supports, vertical text, page images counted at a page each at
  the tallest page) with at least a 2x margin under 2^20 px, and a test holds
  it.
- In compared and interlinear layouts, flows break at the file starts of the
  edition the rows are numbered by.

### How flows sit

The flows sit one after another along the paging axis in the one scroll
container. Each is sized in whole pages, so a chapter starts on the next page,
left or right on a spread; no blank page appears between flows. The cover's
page before the first spread and the end room after the last (`::before`,
`::after` on `.book-text[data-spread]` today) keep what they do.

### What must keep working

Every helper in report §5's code map that treats `.book-text`'s children,
`scrollWidth` or `scrollLeft`/`scrollTop` as one flow works across flows:
page count, page size and pitch, the page shown, `turn` and the clamp at the
last spread, `show` and `resumeBlock` (the place stays a block, as now),
`topBlock` and `holding`, `pagesOf`, `placeBookEnd`, `bringIntoSight`,
the progress line (`BookProgress`, block-based), Contents and Search jumps
(`go`), mentions (`blocksNear`), figures and note hit tests. The readout
counts pages across flows, and O643's rules for a spread hold (a spread reads
as its two pages; blank pages get no number).

### The setting

`bookLayout`'s prefs gain a boolean, kept per browser as `twoPages` is, named
in the settings panel **Start chapters on a new page**, on by default. It is
always shown, as Two pages is, and acts only while Page turning is on.
Toggling it re-lays the book and lands on the same block, as switching one
page to two does.

### Checks

- **Tests, each watched failing against main or against the defect put back
  by hand:**
  - every flow's extent (its page count times the column's block size) stays
    under the budget at the largest text size on a long synthetic book, in
    one page, two pages and vertical;
  - in WebKit, the last block of a book longer than 2^20 px of flow has
    non-empty client rects (the second defect, visible in the DOM);
  - a turn forwards and back across a flow boundary; a saved place in a later
    flow; the progress line, a Contents jump and a Search hit landing in a
    later flow; the setting on and off; a spread whose chapter ends on its
    left page.
- **Paint, in the rig, as evidence (not in the gate):** the investigation's
  ink check (Playwright WebKit screenshots) over report §3's matrix, every
  probed page drawn.
- **Speed, in the rig, as evidence:** open and relayout in WebKit and
  Chromium, and Chromium's PrePaint per page turn, main against the branch on
  *Bleak House*. Report §6 measured that turn at about 205 ms of PrePaint on
  main. If the branch does not remove it, the PR files O839 for it.
- **The owner's device check:** iPhone and iPad on a scratch server over the
  tailnet's TLS, *Bleak House* past 60%, the setting on and off.

## PR 2: no per-block layers (opens and closes O838)

Report §6: the per-block layers make Firefox open and relayout 1.5–3x slower
and double hit-test time in WebKit and Chromium; page turns showed no cost.

- A block is positioned only where it carries a note dot, by an attribute set
  where the dot is drawn. Not a `:has()` rule: a `:has()` restyle was taken
  out of the reader for its cost (O812, O813).
- Verse numbers move into the margin by a negative inline margin, not
  absolute positioning.
- Compared mode's dimmed second edition on a phone dims by colour, not
  `opacity`.
- The dots and numbers look and sit as they do today in one page, two pages,
  vertical and compared, at the default and the largest text size.
- O645 (verse numbers crossing the spine) closes only if the number fits the
  half gutter at every size; otherwise it stays open and the gutter is not
  changed here.
- Check: Firefox open and relayout, and hit-test time, main against the
  branch, in the rig.

## Left to the builder

- The budget's figure and how it is measured; how a too-long file is cut
  (preferring a heading inside it is fine).
- How flows are built and sized (elements, CSS or a measured width), within
  the goals and the anti-goals.
- The field's name in `/book` and the pref's key.
- How the paged helpers are reorganised, and the task split (each task under
  about 150 calls).
