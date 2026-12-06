# Reader streaming, part 1: faster first opens with nothing visible changed

Date: 2026-12-06. Owner's choice: option 3 of the Track #2 brainstorm, these fixes first, then measure again and decide on drawing a book's place first. Recon: `.superpowers/sdd/2026-12-06-reader-streaming/` (recon-measure.md, recon-book-map.md), main eab6fdee.

## Why

The owner wants a reader's first open to feel instant, on comics and books (the 2026-12-04 reader-speed ask; Track #1 shipped as #366). Track #2 was "stream the pages so the first ones show sooner". The recon showed what that means here:

- A book's open is the browser's work, not the download: War and Peace's `/book` is read and parsed in about 19 ms, and its text is drawn about 1080 ms after it arrives (profiled, median of 5). The parts are the first style and layout of the whole text (165 + 379 ms), React's render (186 ms) and a second whole-document style recalc (172 ms).
- That second recalc is a defect. Seven CSS rules that use `:has()` make Chromium restyle the whole document on any DOM insertion or `document.title` write while a book is open: 163–352 ms each in War and Peace, about 13 ms with those rules gone. They are `settings.css:452`, `admin.css:1564` and `reader.css` 470, 874, 880, 886, 896.
- A comic's first page, over a phone-like link (40 ms latency, 20 Mbit/s down), draws at 762 ms. It shares the link with three fetched-ahead pages requested at the same moment (577 ms with fetch-ahead off), and its request also waits for the wasm module.

## Goals

1. **No whole-document restyle from `:has()`.** Rewrite the seven rules (for example, a class or data attribute the component already knows, in place of `:has()`), so that every screen looks exactly as before. Find what triggers the further whole-document recalc about 90 ms after the draw; fix it if it has the same cause.
2. **A comic's first view goes out first.** The page opened on, and its facing page in a two-page view, are requested before any fetch-ahead; fetch-ahead starts once that first view has drawn.
3. **The first page need not wait for the wasm module**, if its address can be known from the sidecar and the saved place without it. If it cannot, cheaply, leave it as it is and say why.
4. **Measure again**, with the recon's recipe on the same book and comic, main against the branch, locally and over the phone-like link, and give the owner the figures that decide part 2.

## Non-goals

- Drawing part of a book, or anything that changes page numbers or two-page sides: that is part 2, decided on the new figures.
- A Service Worker; Track #3's pre-loading; the deferred Track #1 tidy-ups (their own PR).

## Anti-goals (a failure even if faster)

- Any visible change: a style, a layout, a page number, a place kept.
- Slower page turns. Fetch-ahead stays plain `new Image()` and no wider than now (Chromium's decoded-bitmap cache, docs/notes.md ~8010–8090).
- A hold of any kind before a reader draws (Track #1 removed a 300 ms one).

## Trade-off accepted

A page turn made in the moment after a comic opens, before its first view has drawn, may wait for its page where today it might already be on the way.

## Left to the builder

How each `:has()` rule is replaced; how a test pins the restyle (a static guard on the CSS, a browser-project check, or both); the event that releases fetch-ahead; whether goal 3 is possible. The checks: the affected screens unchanged before and after (screenshots), a test that fails with each defect put back, the local browser project green (CI does not run it), and goal 4's figures. Not measured and not in scope: WebKit, Firefox, a phone's CPU.
