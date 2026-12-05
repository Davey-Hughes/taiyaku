# Look up words: a tap on a word looks it up anywhere (O682)

Approved by the owner 2026-12-04 ("ok", ~13:34Z). A small change: this is its short design.

## Why

The owner tried a build of a long press that looked a word up (branch `long-press-lookup`, never merged) on 2026-12-04:

- In Firefox on a computer, "a long click doesn't do anything different from a short click, and also it's easy to still turn the page which is annoying". In the middle third a click already looks a word up, so a long click only differed in the outer thirds, where a click on a word turns the page instead.
- On the iPad, "long pressing is ok but sometimes the iPad's normal long press menu draws over it, which is frustrating. maybe we should just make the look up words thing a mode on all devices and no long press functionality". The touch log suggests the mode had been switched off when the menu drew over it. Asked to choose between the approaches below, the owner answered "I think it's still kinda confusing. let's do c".

The owner's ruling (~13:32Z, option C): one rule on every device, decided by the mode. With **Look up words** on, a tap or a click on a word looks it up wherever it is; there is no long press; swipe to turn pages in the book reader comes as its own piece of work after this one.

## The rule

- With the look-up mode on, a tap (a finger or a pen) or a click (a mouse) that lands on a word looks it up, wherever on the text it lands: either outer third, the middle, either page of a spread, one page or two, horizontal or vertical. It does what a tap in the middle third does on `main` today (the light, the panel, the double-tap handling), only without the middle-third limit.
- A tap or a click that lands on no word acts as on `main`: in a paged book an outer third turns the page at once, and the middle shows or hides the bars.
- With the mode off, nothing changes.
- Unchanged everywhere: links, pictures, figures, page images (a linked page image keeps its own middle-third rule, `onPageLink`), note marks, hidden interlinear lines, compared columns, scrolled books (they have no thirds), the selection bar, a selection looked up with the mode on, and Help's `l` line ("look up a word with a tap on it, until l again").

## Decided by the owner (2026-12-04)

- On a computer (~13:27Z, option a): a click on a word looks it up wherever it is.
- On every device (~13:32Z, option C): no long press; a tap on no word in an outer third still turns; swipe to turn pages is its own PR after this one.
- Standing (2026-12-02): the mode stays off until turned on, as on `main`.

## Calls made in the approved design

- **No long press**: a long press is `main`'s. On the iPad that is Safari's own selection and menu (and, with the mode on, `main`'s look-up of a selected word).
- **A slow click** (held still past `TAP_HOLD`) is `main`'s: it is not a tap, so it looks nothing up. Counting it as a click would change how slow clicks turn pages too.
- **A fresh branch from `main`** (`lookup-tap-anywhere`): almost all of `long-press-lookup` goes. That branch is kept until this PR merges; the owner is asked before it is deleted.
- **Rows**: O682 is worded for this rule (opened and closed by this PR); O361 (only the middle third looks up) closes; O683 opens for swipe to turn pages in the book reader.

## Approaches

- **A. Keep the long press on touch, click anywhere on a computer.** Rejected by the owner, who chose C (see "Why").
- **B. A tap or click on a word looks up anywhere; no long press.** Chosen, with C.
- **C. B, then swipe to turn pages** in the book reader, since with the mode on a full page leaves only the margins and line ends to tap for a turn on a touch device. Chosen; swipe is a later PR.

How it is built: a fresh branch from `main` rather than reverting the long-press branch, since the review is of the diff against `main` either way and a fresh branch carries none of the long-press code into it.

## For the builder

- The rule lives in `web/src/BookReader.tsx`'s tap handler: the look-up's condition `pageTurnedBy(text.current, event.clientX) === 0` and its comment ("In pages the outer thirds turn them, so only the middle looks up."). Read what the outer-third branch below it does on a tap that looks nothing up, and keep it for those.
- A double tap on a word in an outer third should behave as a double tap on a word in the middle third does on `main` with the mode on.
- Docs: the O682, O361 and O683 rows; a notes section saying what was built and why the long press was dropped (the device logs are in `.superpowers/sdd/longpress-lookup-evidence/device.jsonl`, git-ignored); a dated note in the 2026-11-17 tap look-up spec, which limits the look-up to the middle third.
- Test helpers from `long-press-lookup` (real fingers and a real mouse in Chromium) may help the browser tests; take only what a test needs.

## Checks before the PR

- The owner's iPad, the mode on: a tap on a word in each third, on one page and two, and in vertical text, looks it up; a tap on a margin in an outer third turns; whether a tap's look-up leaves Safari's selection handles. The mode off: as today.
- Firefox on a computer: a click on a word in each third looks it up; a drag still selects; the mode off is unchanged.

## Not in this change

- Swipe to turn pages (O683).
- A slow click counting as a click.
- An iPhone, an Android phone, an Apple Pencil (none here).
