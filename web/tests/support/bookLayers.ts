/**
 * What the two guards against a layer per book item share:
 * `../styles/bookLayers.css.test.ts` reads the stylesheets, which CI runs,
 * and `../bookLayers.browser.test.tsx` reads what Chromium computes for an
 * open book. An item (a block, a verse line and its number, a compared row
 * or cell, a sentence, a translation) comes thousands to a book, and one
 * positioned or made a layer each slows every hit test, an open and a
 * relayout (notes: "No per-block layers: O838").
 */

/**
 * Each property that makes a box a stacking context or a layer, and the
 * value that does not. `position` is the guards' own: a block that draws a
 * note's dot is positioned, as the dot's containing block.
 */
export const LAYERS: Readonly<Record<string, string>> = {
  opacity: '1',
  transform: 'none',
  translate: 'none',
  rotate: 'none',
  scale: 'none',
  filter: 'none',
  'backdrop-filter': 'none',
  'will-change': 'auto',
  isolation: 'auto',
  'z-index': 'auto',
  'mix-blend-mode': 'normal',
  contain: 'none',
}

/**
 * The only items allowed a layer: pictures, which colour cannot dim, so each
 * keeps the opacity it was dimmed by, a layer to a picture and not to every
 * row or sentence. Each is its rule's selector, and the `@media` it sits in.
 */
export const PICTURES: ReadonlyArray<{
  selector: string
  media?: string
  opacity: string
  reason: string
}> = [
  {
    selector: '.book-row > .book-cell:not(:first-child) img',
    media: '(max-width: 40rem)',
    opacity: '0.8',
    reason:
      'the owner ruled that a picture in a phone’s later compared cell is dimmed as before',
  },
  {
    selector: '.book-interlinear img',
    opacity: '0.65',
    reason:
      'a picture in an interlinear translation is dimmed as before, on the same principle as a picture in a later compared cell',
  },
]
