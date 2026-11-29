# The page under the reader: going back from a reader shows the page it left

2026-11-28. Answers O440 (going back to a series page from the reader can
draw it with every cover missing) and the part of O230 that a reader's way
back reaches. It replaces branch `covers-on-back` (a cover keeper, a 150 ms
hold over late covers, and a warm-up), which is not opened as a PR: the
owner's iPhone still showed the covers flash on it. That branch's evidence is
in `.superpowers/sdd/2026-11-27-duet-five/covers-on-back/`, the root cause in
its `investigate-2.md`.

## 1. Why

The owner reads on an iPhone. Back from a reader to the series page it was
opened from draws the page at once from the read the tab kept (ruling 3 of
`2026-10-28-loading-library-design.md`), but every cover is a new `<img>`,
and on the phone each one arrived late:

- WebKit found no cover in its memory cache, so each `loading="lazy"` image
  waited for the lazy-load observer, and was then read from the HTTP (disk)
  cache. In the owner's Web Inspector HAR the thumbnails were asked 352 to
  389 ms after each return began (`investigate-2.md`, Q1).
- On `covers-on-back` the hold then showed the reader's black ground for its
  full 150 ms, then the empty boxes, then the covers. That branch's keeper
  held each cover in a detached `Image`, and the phone still read the covers
  from disk.

A page that is never taken down needs none of that: the same `<img>`
elements, already loaded, come back into view.

## 2. What changes for the reader

- **Back from a reader shows the page under it as it was left**: the same
  covers, already drawn, at the scroll it was left at. Then the page's quiet
  re-read updates it once, as every return does today (ruling 3).
- **The page under a reader** is the history entry directly under the
  reader's, while it is a library page:
  - a reader opened from its series page: that series page;
  - a reader opened from elsewhere (the Continue row, say) under "Back from
    reading: Series page": the series page that O431 puts under the reader.
    The tab may never have drawn it; it is drawn, hidden, once the reader has
    drawn its first page;
  - a reader opened from elsewhere under "Where you came from": the page it
    was opened from, such as the Library view.
  - Comics (`/read/`) and books (`/book/`) alike.
- **Every way back that lands on that entry** shows the kept page: the
  reader's way out, `L`, `Escape`, the browser's Back, and the
  phone's edge swipe. Where the way out goes to the series page, the series
  name under the reader's title does what the Series button does, in place
  of opening the page anew; a modified or middle click still opens it as a
  link (the owner, 2026-11-28). Where a way out lands anywhere else (O431's replace,
  where the series page is not the entry under the reader), the kept page is
  dropped and the destination is drawn as today.
- **After the tab reloads mid-book** (iOS reloaded it twice in one of the
  owner's sessions), a reader whose entry carries O431's `BENEATH` mark draws
  that series page hidden again, as in the Continue-row case. `BENEATH` holds
  the page's path only, while the entry under the reader also carries its
  query (`?library=`, `?edition=`), which the page reads; so the mark also
  carries the full address of the entry under the reader (my call: a new
  field beside `BENEATH`; where every way out goes is unchanged). A reloaded
  reader whose mark has no full address keeps nothing. Under "Where you came
  from" a reader opened from its own series page carries the mark too
  (`back.ts` stamps it under both settings), so its page is kept after a
  reload as under "Series page"; one opened from elsewhere has no record of
  the entry under it, so nothing is kept (my call, from the code).
- **From the Continue row, the way back is to the series page, never the
  library** (the owner, 2026-11-28, restating O431's default). Under "Series
  page" a Continue-row reader keeps nothing until O431's rewrite makes its
  series page the entry under it; where the rewrite waits for a first input
  (the opening click's activation has expired, or Firefox), a Back before it
  lands as on `main` (my call: never keep the Library view under that
  setting). A Forward into a reader keeps the page it left, which is the
  entry under it (my call).
- **Open panels and the phone menu come back closed** on the reveal, as a
  return draws them today; only the covers and the scroll are as left (the
  owner, 2026-11-28).
- **One page is kept**, a named constant. Keeping two (the Library view under
  that series page as well, so the second Back after a Continue-row book lands
  drawn too) is a follow-up, decided once the phone's memory figure for one
  is known.
- **Covers on a page's first screen load straight away**, not lazily. A
  hidden page never comes into view, so its lazy covers would never load;
  this also takes the lazy wait out of every page drawn from scratch.

## 3. Goals, non-goals, anti-goals

**Goals**

- On the owner's iPhone, a return from a reader to the page under it paints
  covers in its first frame, by the Series button and by the edge swipe, and
  asks the server for no thumbnail.
- The same for a Continue-row book's way back to its series page.

**Non-goals**

- Keeping a page mounted when no reader is open (series page → Back → Library
  view). That is the follow-up above; the rest of O230 stays open.
- Any change to where a way out goes or to the history entries O431 makes.
- Any change to ruling 3, the store's rules (holding a kept page's entries
  is an addition), the scroll keeper's rules, or the server's cover caching.

**Anti-goals** (a failure even if covers come back drawn)

- The hidden page doing anything while the reader is open: answering keys,
  saving a scroll, following the scan feed, setting the document title,
  taking focus or being read by a screen reader.
- A book opening slower than today on slow wifi because the hidden page is
  loading.
- A kept page pushing iOS into reloading the tab mid-book. This is measured
  on the phone (§8), not assumed.
- A black or blank frame on the way back. The hold is not rebuilt.
- A kept page showing old progress after the return: the re-read must still
  run.

## 4. Constraints

- **Ruling 3** (2026-10-28): after reading, draw, then update; the re-read
  waits for the last progress save, two seconds at most (O435).
- **O431**: every way out, the browser's Back and the phone's gesture land on
  the work's series page under "Series page"; `back.ts` (`useBack`,
  `BENEATH`, `CAME_FROM`, `useBackTracker`) is unchanged in what it does.
- **Ruling 5** (2026-10-28) chose "the store and a scroll keeper ... over
  keeping the Library view mounted but hidden". This design keeps the store
  and the scroll keeper and adds keeping a page mounted only under a reader.
  Under "Series page", the owner's setting, the kept page is always a series
  page; only under "Where you came from" is it the Library view, which partly
  reverses ruling 5 for that case. My call, put to the owner: keep it there
  too, with a dated note on ruling 5.
- **React 19.2.8 and react-router 8.3** are what the app runs.
- **A hidden React tree runs no effects.** `usePage`'s reads and its store
  subscription are effects (`usePage.ts`), so:
  - a page never drawn cannot fetch its own data while hidden;
  - a revealed page's `usePage` keeps its refs (`listed`, `settled`), so as
    written it would not read again on the reveal. A reveal must re-read
    every address the way an arrival does (ruling 3);
  - with no listener, the store treats a hidden page's entries as drawn by
    nothing: the 50-entry idle bound (`IDLE_KEPT`, `reads.ts`) can evict them
    and `settledBeforeMark` can mark them stale while the reader is open. A
    hidden tree keeps `usePage`'s held `ready`, so a stale entry is drawn as
    it was and then re-read; an evicted one leaves a ready page with no answer
    to draw. So the kept page's entries are held while it is kept.
- **The scroll** on a phone is the document's, which the reader shares. The
  kept page's scroll comes back through the scroll keeper's Back rule (its
  entry's kept scroll), not from the browser keeping an offset across
  `display: none`. The keeper lands once per entry key (`scrollKeeper.ts`),
  and a revealed tree keeps its key, so as written nothing lands on the
  reveal: the keeper's rules are unchanged, and its mechanism learns that a
  reveal is a Back arrival (my call).
- **Memory**: the phone already holds the reader's full-size pages. One
  kept page's DOM and covers sit beside them.

## 5. Approaches

**How to keep the page.** Three were weighed:

1. **React's `<Activity mode="hidden">` (chosen).** The reader and the page
   under it are drawn side by side; React hides the page with
   `display: none`, keeps its state and DOM, and takes down its effects until
   it is shown. Back shows the same tree. It is built into React 19.2, so the
   change is in the route layer.
2. **Hiding with CSS only.** Rejected: the page would go on running under the
   reader (its keys, the scan feed, the scroll keeper saving the reader's
   scroll as its own), and every screen would need to learn it was hidden.
3. **The reader drawn over a visible page** (react-router's modal-route
   pattern). Rejected for the same reasons, and the page would keep laying
   out and painting under the reader, sharing the phone's one scroller.

**Which ways back** (the owner chose B):

- A. Only the series page the reader was opened from. Smallest; Continue-row
  returns stay as on `main`.
- **B. The entry directly under the reader** (§2). Covers the Continue-row
  way back, and the Library view under "Where you came from".
- C. B plus the Library view under that series page. Every Back lands drawn;
  two kept pages on the phone, and the change reaches navigation with no
  reader open. Deferred: B is built with the count as one constant, and C is
  a follow-up once B's memory is measured on the phone.

**Fixes from `investigate-2.md` not taken**: `loading="lazy"` dropped alone
(shrinks the wait to a disk read, does not remove it; kept as part of this
design for first-screen covers); covers drawn from held `ImageBitmap`s on a
canvas (about 3.3 MB of decoded pixels per 768-px cover, and a second
drawing path); the hold (on the phone it cannot outlast the wait, and only
adds a black frame).

## 6. Decided by the owner (2026-11-28)

- ~10:40Z: rework `covers-on-back`: keep the series page mounted and hidden
  under a reader opened from it, and drop the black hold.
- ~10:58Z: scope B, one page kept as a constant, the phone's memory measured
  before C.
- ~11:01Z, approving the playback: the cover keeper and the warm-up go too;
  first-screen covers load at once; a hidden page the tab never drew loads
  after the reader's first page; after a tab reload the `BENEATH` mark
  redraws it.
- ~11:03Z: React's Activity, written up as a full design.
- ~11:15Z: the way back from a Continue-row book is to its series page, not
  the library (O431's default, restated); open panels come back closed.
- ~11:52Z: the series name in the reader's top bar behaves like the Series
  button where that button goes to the series page; built subagent-driven.

## 7. How it behaves

- **The route layer** (`Routes.tsx`'s `AppRoutes`) draws, while a reader
  route is current and a page is kept, the kept page's route beside the
  reader inside `<Activity mode="hidden">`, rendered with the kept page's
  location so its screens read their own address, key and state. When the
  current location becomes that entry, the same tree is shown, not
  remounted.
- **Which location is kept**: the library location the reader was pushed
  over, as react-router delivered it to a render (key and state included).
  O431's replace-then-push makes the series entry and pushes the reader in
  one step (`back.ts`), and only the push is drawn, so that entry, like a
  reloaded one, is known by its address only: a location is built from the
  full address, and the return is matched by path and query (my call).
- **A page the tab never drew** (Continue row, or after a reload): once the
  reader has drawn its first page, the route reads every address the hidden
  page's first render needs into the store (the series answer, and the shell's
  library status, `LIBRARY_STATUS`), and when they land, mounts the page
  hidden; the page draws from the
  stored answer in its first render, as a return does. Its first-screen
  covers are eager `<img>`s, so they load while hidden.
- **The reveal counts as an arrival**: the page re-reads (with the progress
  wait), the scroll keeper lands the entry's kept scroll, the title is set,
  subscriptions return, and open panels (a volume's, a Library row's) and
  the phone menu are closed.
- **The kept page's store entries are held** while it is kept, so the idle
  bound and the stale mark cannot leave the reveal drawing a loading state.
- **Dropped**: on any arrival other than the kept entry, at sign-out (the
  store is emptied there), and when a reader with no entry under it opens.
- **Not built**: the hold, the keeper and the warm-up. `main` has none of
  them; they exist only on `covers-on-back`.

## 8. How it is checked

- **Tests** (`web/`'s jsdom and browser projects): the same `<img>` elements
  before the reader opens and after Back, for each kind of page under a
  reader; a key pressed in the reader reaches nothing in the hidden page; the
  reveal re-reads and the re-read moves the page once; the kept scroll comes
  back; the Continue-row page is mounted only after the reader's first page;
  the reload case; panels and the phone menu closed after the reveal;
  nothing kept where nothing is under the reader; a way out
  that lands elsewhere drops the page. Each test is watched failing against
  the defect it names, applied by hand (a remount on the reveal, no re-read
  on the reveal, a kept page whose entry was evicted).
- **The headless harness** from `covers-on-back` (main against the branch).
- **The owner's iPhone, before and after**, in Safari's Web Inspector: a
  baseline on `main`, then the branch. A return from a reader opened from its
  series page by the Series button and by the edge swipe, and a Continue-row
  book's return: the Network tab shows no thumbnail request on the return;
  Timelines' first frame after it paints covers; the Memory timeline gives
  the kept page's cost. That figure decides whether C follows.

## 9. Docs

- O440 closes on the phone's evidence; O230 stays open with what this covers
  and what it leaves (Back with no reader open). A row for C is opened if the
  owner wants it after the memory figure.
- The loading design's ruling 5 gets a dated note for the page under a
  reader.
- `docs/notes.md` records `investigate-2.md`'s findings and the phone
  measurements.

## 10. Left to the builder

- How the route layer keeps the hidden tree in the same place across the
  reveal, and matches a reloaded entry by address.
- How a reveal triggers `usePage`'s re-read, and how the kept page's store
  entries are held.
- What counts as a page's first screen for eager covers.
- Whether revealed covers need a `decode()` before the reveal to keep the
  first frame from a decode wait; the phone measurement decides.
- Whether a reader can open another reader (a push from `/read/` to
  `/read/`); if so, whether the kept page outlives it.
- Focus on the reveal, as Back gives it today.
