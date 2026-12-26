# iOS reader controls and page edges

Design, 2026-12-23. Approved by the maintainer the same day.

## Intent

The ebook page uses the whole screen, nothing on it moves when the menu opens,
and the comic reader's controls are laid out like the ebook reader's, so both
readers share one set of habits.

## What it does

1. **Text starts at the top.** 16 points from the top edge on iPad, and 40 in an
   iPad window that does not fill the screen, whose top left corner holds the
   window's controls. On an iPhone in portrait it starts just below the camera
   cutout. Opening the menu still covers the first lines and never moves the
   text.
2. **"Show Chapter and Progress"** is a switch in `Aa`, on by default. When
   off, the line is hidden while reading and the text runs to 16 points from the
   bottom edge. That equals the top margin on a full-screen iPad and on an
   iPhone in landscape. It does not in an iPad window with 40 points at the top,
   nor on an iPhone with a camera cutout in portrait, where the bottom margin is
   the safe area's, about 34 points. The menu shows chapter and progress either
   way. A page holds whole lines, so a gap of less than a line can remain.
3. **The line does not move or flash.** Each reader draws one line of chapter
   and progress, above the menu's bars, and the bottom bar leaves room for it.
   With the switch on, the line keeps its place while the menu opens and
   closes, and its colour goes from the page's to the menu's. With Increase
   Contrast on, the page's colour is stronger, at least 4.5:1 in every theme.
   With the switch off, the line fades in and out with the menu. While the menu
   is closed, the search stepper and the end-of-volume banner take its place.
   On the glass of the menu's bars, the title, the edition pill, the search
   stepper or the offer to continue from another position, a tap that is on no
   control or on a disabled one does nothing: it neither turns the page nor
   presses a control nearby. In a gap of a single point, as between the swap
   button and each name, the control beside it still answers. Between two pieces
   of glass a tap goes to the page. Each chapter button takes taps in at least 44
   by 44 points: its 32 in the row, 6 above, 6 below and 12 towards the end of
   the bar, where the bar's rounded corner cuts a little off. A tap just outside
   the bar beside a chapter button goes to the page. The search stepper's
   buttons take taps in 44 by 44 points each, in glass 44 points high; only
   where a long count and a narrow window leave no room are they narrower, down
   to 32.
4. **A small edition pill** replaces the full-width bar in Compare: centred,
   each side a menu named after its edition, the swap button between them. Both
   sides are as wide as the wider name where there is room, so that the button
   stays in place on a swap. Where there is not, the pill is only as wide as its
   names need, because whole names matter more than the button's place. The
   names stand in the order of the sides they label. Both readers use it.
   The names and the swap button take taps in at least 44 points of height,
   which at the default text size is 2 above and 2 below the pill. The swap
   button is 44 points wide to the finger too, 7 of them in the gap on each side
   of it. The pill stands in the row of the top buttons where it fits: the title
   gives way to it, down to 200 points with the close button. Those are kept for
   a shorter title too, so that the pill does not move with the chapter's name.
   Names longer than 200 points are cut there, or at 120 when the row is too
   narrow. Where it does not fit, as on an iPhone in portrait, it has a row of
   its own below the buttons. There the names share the width of the bar, up to
   200 points each, and a short name leaves its spare room to a long one. With a
   text size above the default those 200 points grow with the text, up to the
   room there is; in the row of the buttons they do not. The pill also stands in
   its own row while the top bar holds the offer to continue from another
   position. The title's glass is as high as its text: two lines with a chapter
   to name and one without, in the middle of the row either way. The row keeps the
   height of two lines around it, so nothing else in the menu moves when the
   edition or the chapter changes. Only a `/book` document without chapters in any
   edition has a row without that room: an EPUB file always has chapters, since
   one without a table of contents gets one per file.
5. **Picking a companion opens a paired view.** The companion list is offered
   whenever two or more editions can be read. From a single edition, a pick
   opens the paired view used last (Compare or Interlinear), or Compare if
   there was none. The comic reader has no Interlinear and opens Compare.
6. **The comic reader's options move to the top right.** The bottom bar keeps
   the thumbnails and the page slider. Three buttons replace the row:
   - Editions: one edition or compare, active edition, companion, swap.
   - Layout: single, double, vertical, and regroup while in double.
   - Page turns: direction and instant turns.

Items 1 to 3 hold for both ebook readers, the server's `/book` reader and the
one for EPUB files. Items 4 and 5 need a `/book` document or a comic.

## Not in scope

The page-turn gesture (branch `ios-ebook-turns`), chapters on their own pages,
the web reader, and the comic reader's page area.

## Constraints

- Opening the menu, the status bar or a side panel never reflows the text.
- Turning the switch keeps the reading place.
- Turning the device, or changing the text size, the font, the theme or the
  layout, goes back to the place last scrolled, turned or jumped to, however
  often. In a `/book` document a scroll counts with or without a finger. In
  scroll layout the first such change can move the text by up to 24 points.
- Closing the menu closes the text settings with it, in the side panel and in
  the phone's sheet, and what was changed there stays. Closing the text settings
  alone leaves the menu open.
- Preferences saved by an older build still load. One saved in Compare or
  Interlinear counts as the paired view used last.
- "Reset Appearance to Defaults" leaves the paired view used last alone.
- Comic labels and swap follow the reading direction, as the pages do.

## Approaches

- **Edition bar.** Shrink it to a pill (chosen: it says which edition is on
  which side, and swaps in one tap), or remove it and leave the choice to the
  editions button (less on screen, but a swap takes two taps).
- **Comic options.** Three buttons grouped by purpose (chosen), or every old
  control as a button of its own (up to five, too many for a phone).

## Delivery

Two pull requests from main: the ebook reader (items 1 to 5), then the comic
reader (item 6 and its share of 4 and 5). The maintainer tries each on a
device before its pull request opens.

## Left to the builder

Exact icons, and how names shorten on a phone.
