# Two pages: a book read as an open book

Status: approved by the owner, 2026-11-28 ~10:15Z. Branch `book-two-pages` from main
f558aa07 (#322). Rows O643–O652 are this lane's.

## 1. Why

Paged reading in the book reader shows one page at a time. The owner wants
a choice that shows two facing pages, "just to simulate a book"
(2026-11-28): reading should look and turn like an open printed book. It is
"a layout you pick" (2026-11-27), never switched on because a window is
wide. The owner reads on an iPad (Safari) as well as at a desktop.

The owner tried a throwaway build of the left-to-right half on the iPad
over the tailnet (branch `two-page-spike`, never to merge; kept until this
lands, then deleted) and said "looks great".

## 2. How it works today

- **Paged.** `.book-text[data-paged]` (`web/src/styles/book.css`) is CSS
  multi-column with `column-count: 1`. Its column gap is its two side
  paddings, so a page is exactly the box's width, and a turn scrolls by that
  width (`turn`, `pageSize` in `web/src/bookPages.ts`). `pagesOf` counts
  pages by dividing scroll extents by the page size; `BookReader.tsx` builds
  the readout "page N of M".
- **Vertical paged.** Columns progress along the inline axis, which runs down
  in `vertical-rl`, so a vertical page is a band as wide as the window and a
  turn scrolls down (`sideways` in `bookPages.ts`).
- **Compare** pages its editions' columns side by side in a wider box, and
  turns vertical off.
- **Page images** (#310): the server marks a figure that is an EPUB
  document's only content `page: true`; the reader gives it
  `data-page-image` and makes it a page high while paged and not compared.
  A fresh open lands on the cover (O573).
- **Taps** (#314, O598): the thirds are the reading area's (the window less a
  docked panel); an outer third turns at once (O579); on vertical text the
  left third goes forward.
- **The place** saved is the first block whose first line is on the page
  showing (ruled 2026-11-18). A window resize re-places the reader on it.
- **Prefs** live in the `book-layout` module (`web/src/modules/bookLayout.ts`),
  per browser. The top bar names the paged switch "Page turning" and names
  every layout in words with its key as hover text (#320).

## 3. What the owner decided

- 2026-11-27 ~07:44Z: the book reader gets a two-page layout; "two pages
  should be a layout you pick".
- 2026-11-28 ~03:50Z: "the 2 page reading is just to simulate a book".
- ~04:05Z, after trying the spike on the iPad: "looks great" (the cover alone
  on the right, a fold line at the spine, turns by two, one page's width
  each).
- ~04:06Z: vertical books are in the first version. Asked "left-to-right
  first, vertical later, or both now?", answered "b" (both).
- ~04:29Z: vertical is built with each browser engine's own setting (§5,
  approach 1).
- ~09:57Z: the probe page (`evidence/vertical/`) on the owner's iPad read
  "WebKit column-axis · edges clean".
- ~10:00Z: on the iPad, a pinch zoom "a bit too much" makes "the pages change
  as it re-flows things", "a bad experience". This layout takes it as a rule
  (§6.10). The same defect in today's reader, and a double tap that still
  zooms when turning fast (also reported ~09:57Z), are a separate fix.
- ~10:12Z: taps in a spread keep the screen's thirds (asked: the screen's
  thirds, or each page's outer third turning and the rest looking up;
  answered "a"). In the same message: "on a touch device a long press should
  work for looking up words", and next: "on desktop maybe a long click should
  also be the trigger". That is its own piece of work (§4).
  *Note, 2026-12-04: the thirds still decide a tap on no word, but with the
  look-up mode on a tap on a word looks it up in any third, on either page;
  the long press was built on a branch, dropped by the owner and replaced by
  that tap (O682, `2026-12-04-lookup-tap-anywhere-design.md`).*

Played back to the owner as my calls (~04:06Z) and not objected to: a wide
picture fits one page; compare is left out; #314's thirds are kept; an
upright or narrow window keeps two narrower pages. Also mine, said to the
owner (~04:29Z): Firefox keeps one vertical page per screen.

## 4. Goals, non-goals, anti-goals

Goals:

- A paged book can be read as two facing pages, horizontal and vertical,
  turned two at a time, in Safari (iPad and iPhone) and Chromium.
- A cover sits alone on its own side, as a closed book's front does.
- Every page holds whole lines.

Non-goals:

- A page-turn animation, a paper texture, drawn page edges.
- Two pages while Page turning is off, or in compare. Interlinear is a
  layout of its own and takes two pages as the plain one does (my call).
- Two vertical pages in Firefox: it has neither engine setting (§5), and
  keeps one vertical page per screen.
- Choosing one or two pages by window width or orientation.
- A long press that looks a word up on a touch device, and a long click on
  a desktop. The owner wants both (2026-11-28), for one page as well; they
  are designed and built on their own.
  *Note, 2026-12-04: both were built on a branch and dropped by the owner
  after trying them; with the look-up mode on, a tap or a click on a word
  looks it up in any third instead (O682,
  `2026-12-04-lookup-tap-anywhere-design.md`).*

Anti-goals, failures even if everything else works:

- A line cut by the spine or an edge; a line shown on two spreads, or on
  none.
- The place moving when nothing but a pinch zoom happened.
- A second copy of the book's text: look-up, notes, the reading light,
  search marks and name marks all live in the one copy.
- One-page reading behaving any differently.

## 5. Approaches

Left-to-right books, every engine: the spike's way. The paged box is two
pages wide with `column-count: 2`, so a turn by the box's width is two pages.

Vertical books cannot come from that: their columns progress down. Three
ways were probed (2026-11-28, Chromium, Firefox and Linux WebKit under
Playwright; the working probes are kept in
`.superpowers/sdd/2026-11-28-book-two-pages/evidence/`):

1. **Each engine's own setting (the owner's pick).** WebKit has
   `-webkit-column-axis: horizontal`: a multi-column box one page wide,
   inside a clip two pages wide, lays its pages out right to left. Chromium
   has multi-column level 2's `column-wrap: wrap` with `column-height` (one
   page) and `row-gap` (the gutter): its pages run leftward. Both keep one
   copy of the text, cut pages between lines with the engine's own
   fragmentation, honour forced breaks, and lay out about as fast as plain
   vertical text. Costs: two engine paths to build and test; WebKit's
   property is non-standard; Firefox has neither.
2. **A gutter float.** A float whose `shape-outside` covers the spine and
   page edges, so lines flow around them in one vertical flow. One path for
   every engine, but it broke in Chromium (a line pushed past the float left
   hundreds of blank pages), page images need rework, and the float is
   rebuilt on every resize and size step.
3. **Two copies of the text**, one box per page. Works everywhere, but
   doubles layout and memory, every DOM feature works twice, and a selection
   cannot cross the spine.

## 6. The design

### 6.1 The choice

A `book-layout` pref, two pages, off by default, kept per browser as the
other prefs are. A top-bar button beside "Page turning", shown while paged,
named in words with its key as hover text in #320's manner, and listed in
words in the settings panel. A key (the spike used `f`; confirm it is free
among the book reader's keys and in its help). In compare, and in a browser
with neither engine setting while vertical is on, the choice does nothing
and its hover text says why.

### 6.2 Left-to-right spreads

Two pages side by side, each today's page width, the gutter today's column
gap. The box is capped at the reading area's width, where the two pages
narrow together. The spine is a quiet shading down the middle, in the ink's
own colour so it shows on any ground, that stays put while the pages turn.
The left page reads first.

### 6.3 Vertical spreads

Pages run right to left, the right page first. Each page's line length is
today's vertical page's (the measure, capped at the reading area's height);
the two pages share the box's width with the gutter between, and the spine
as in §6.2. The engine path is chosen by feature test (`CSS.supports`),
never by user agent: WebKit's `-webkit-column-axis`, else Chromium's
`column-wrap`, else today's one vertical page.

`bookPages.ts` reads the reading axis from one place (`sideways` today).
Vertical spreads are a new case there: sideways and leftward. Turns, page
counts, `resumeBlock` and the re-placing after a resize all take the axis
from it.

### 6.4 Covers

When a book opens on a cover (a page image before block 0, the page O573
lands on), the cover sits alone on its front side: the right page left to
right, the left page vertical. The other page of that first spread is
empty. The pages after it pair from there. A book with no cover page image
pairs from its first page. The spike's `?cover=paired` goes.

Chapters start where they start today; none is pushed to a particular side.

### 6.5 The end

A book with an odd number of pages ends on a spread whose second page is
empty, and the last turn never shows a page again. This holds as page images
load, after a resize, after a size step and after a switch between one and
two pages.

### 6.6 Page images

A page image takes one page of a pair wherever it falls, facing text or
another picture. A wide picture is fitted within its page, never across the
spine.

### 6.7 The readout

"pages 80–81 of 669". A spread with an empty page reads as its one page.
Empty pages are not numbered, so a page's number does not depend on whether
two pages is on. The chapter count reads in pages the same way.

### 6.8 The place

The saved block is the first block whose first line is on the spread's
first page (the left page left to right, the right page vertical): today's
rule, read on that page. Switching from one page to two lands on the spread
that holds the place; from two to one, on the spread's first page. A resize
and a size step keep the place as today.

*Note of 2026-11-28, the build controller's ruling, which the whole-branch
review agreed (O643): a switch from one page to two and straight back, with
no turn between, returns the reader to the place they were on, which can be
a page after the spread's first. A switch is not a move: the place is read
when the reader moves, and a switch undone leaves the reader where they
were. "On the spread's first page" applies once the reader has turned to a
spread, where the place is read anew.*

### 6.9 Taps and keys

Today's rules, over a spread (the owner's "a", 2026-11-28): #314's thirds of
the reading area, an outer third turns a spread at once, vertical text flips
them, and the turning keys turn a spread. The middle third covers the spine
and a band of each page beside it, and it alone shows or hides the bars,
looks a word up and takes the double-tap peek, as it does with one page.

*Note, 2026-12-04: with the look-up mode on, a tap on a word in either outer
third looks it up too, and a double tap on one there peeks (O682); the middle
third alone still shows or hides the bars, and an outer third still turns a
spread from a tap on no word (`2026-12-04-lookup-tap-anywhere-design.md`).*

### 6.10 A pinch never re-lays the pages

A touch pinch, which is the browser's zoom (the style pass's §9.2 keeps it
the browser's), magnifies and nothing else: it must not re-lay the pages or
move the place. Only a change of the layout itself (a window resize,
rotation, a docked panel, the text size) re-lays them.

A trackpad pinch arrives as ctrl + wheel, and paged reading turns it into a
text-size step by design (`wheelNotches` in `viewport.ts`). It stays one,
and keeps the place as any size step does (§6.8).

The owner saw a touch pinch reflow the pages on the iPad. That is not yet
diagnosed and belongs to a separate fix for both readers. Order (my call):
two pages is built without waiting for that fix, but its PR waits for it,
so two pages' iPad check (§8) must show a touch pinch leaving the pages and
the place as they were.
If the fix finds the reflow comes from a real change of the window's size
(Safari's bars collapsing as it zooms, say), its rule replaces this
section's.

*Note of 2026-11-30, the build controller's ruling: the PR did not wait for
that fix. The re-flow the owner saw on 2026-11-28 came from the probe page
(`evidence/vertical/`), which sized its pages from the window and laid them
out again on every resize. The owner's pinch check ran on this branch: a
touch pinch in iPad Safari zoomed the page only, and the pages were the same
after pinching back out; a trackpad pinch on the desktop stepped the text
size.*

### 6.11 Narrow and upright windows

Two pages stays two pages, narrower. Nothing switches it by width or
orientation.

## 7. What it touches

`styles/book.css` (the paged rules), `bookPages.ts` (the axis, turns, counts,
the place), `BookReader.tsx` (attributes, the readout, cover and end pages,
re-placing), `modules/bookLayout.ts` (the pref and key), `TopBar.tsx` (the
button), the help's key list and the settings panel's words, with tests
beside each. The spike's diff sketches the left-to-right half only; it has
no tests, and it measures the end page before each turn, which §6.5 needs
done properly.

## 8. How it is proven

- A browser test over every spread from first to last, horizontal and
  vertical, at iPad landscape, iPad portrait and a desktop size: no line box
  crosses the spine or a page edge, and every line is on exactly one spread.
- The two-page browser tests run in WebKit and Firefox as well as Chromium:
  instances of the browser project limited to them (my call), so the iPad's
  path and the owner's desktop browser (Firefox, O135) are in the local
  gate. Playwright's WebKit runs on this machine; the
  project's browser tests run Chromium only today, and CI runs neither.
- Tests for: the cover alone and its empty facing page; the empty last page
  of an odd count; the readout's numbers; the place across one-to-two and
  back, a resize and a size step; turns by two and back; taps and keys; two
  pages doing nothing in compare and where neither engine setting exists.
- One-page reading's existing tests pass unchanged.
- Test material: the test library has no Japanese or vertical book. Vertical
  checks use a short public-domain Japanese text with ruby (Aozora Bunko's
  *Botchan*, as the probes did), made into an EPUB in a scratch library copy
  for hand checks, and a small fixture where a test needs one.
- The owner tries it on the iPad, both directions, a pinch included, before
  the PR opens.

## 9. Left to the builder

The exact page sizes and the vertical page's proportions within these rules;
how the empty pages are made; how the spine is drawn; the feature test; the
pref's name and the words, in #320's manner; how the tests are laid out.

## 10. Rows

O643–O652. One row opened and closed for the layout; open rows for what is
left, Firefox's one vertical page among them, and for what the reviews find.
