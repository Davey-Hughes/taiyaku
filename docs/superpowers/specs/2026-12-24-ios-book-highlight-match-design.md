# Highlight match in the iOS `/book` reader

Status: approved by the maintainer on 2026-12-24.

## Intent

In Compare editions a tap at the page's edge waits 200 ms before it turns the page, because a second tap would light the sentence and its match. The wait is felt on every turn. Taps should turn the page at once, and the highlight should have a gesture that does not compete with them.

## Goals

- A tap turns the page in Compare editions as soon as it does in a single edition.
- The pair highlight stays within reach, from the menu that a long press on the text opens.

Not goals: another look for the highlight, a highlight in the single-edition or interlinear views, the `.epub` reader, the web reader.

What would make it a failure: the system menu losing Copy or Look Up, or a tap that seems to do nothing.

## Behaviour

- **Taps.** `TaiyakuBookTapRouter` knows no double tap and no delayed turn. The edge zones turn the page in every view.
- **Highlight match.** In Compare editions the menu over selected text has "Highlight match" beside Copy. It lights the sentence that holds the selection's first readable text, and its match in the other edition, then drops the selection. The first readable text and not the start: WebKit can start the selection of a sentence's first word at the end of the sentence before. A sentence without a match is lit alone, as before. A selection whose first readable text is outside any sentence lights nothing.
- **A tap while a pair is lit.** At the edge it turns the page and puts the highlight out. In the middle it only puts the highlight out. The same holds for the highlight on the sentence a followed link lands on. A swipe leaves a pair lit: in stacked Compare editions its match can be on the next page, and the swipe is the way to it.
- **A tap on text or margin while text is selected** drops the selection and does nothing else, in every view. A selection on a page that was left since is dropped and takes no tap, because nobody sees it.
- **A touch held for half a second or longer on text, a link or margin** is a hold and not a tap: it turns no page, follows no link to another place in the book, shows no bars and leaves the selection it made, in every view, so that holding a word near the edge or inside a link opens the menu.
- Links, figures and hidden interlinear lines keep their own taps, with text selected or not. On a figure or a hidden line a slow press acts as a tap does. A picture inside a link counts as the link, for a tap and for a hold. A link to a website is WebKit's to open, and what a hold on one does is WebKit's too.

## Approaches

1. **An item in the system's menu, added by a `WKWebView` subclass in `buildMenu(with:)`. Chosen.** The menu keeps its own items and its place. Developers report that iOS versions differ in which responder is asked to build the menu, so the item is proved on the simulator before anything is built on it.
2. **A long press of the reader's own.** It would compete with WebKit's text selection for the same touch.
3. **The double tap kept, with the first tap turning at once.** The second tap would land on another page's text.

## Constraints

- The reader menus branch (`ios-reader-chrome`) changes the same view controller. This work keeps to `handleTap` and its routing, the router, the menu and the pair highlight's script. Whoever lands second rebases.
- WebKit may drop a selection on touch before the reader asks the page about the tap, so whether text was selected has to be known from before the touch.

## Left to the builder

- How the selection is known at touch time, and how the page names the sentence to light.
- Which existing guide text, if any, describes these taps; the user-facing description goes in the same pull request.
