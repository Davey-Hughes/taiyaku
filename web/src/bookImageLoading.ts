import { createContext } from 'react'

/**
 * How a book's images are fetched where the text draws them. Scrolled, each
 * as the reader nears it: the browser's scroll anchoring holds the line read
 * as one loads above it. Paged, every one as the book opens (O332): the pages
 * are counted from the images' sizes, so one loading later moves every page
 * after it and the reader is placed again as they page back.
 * `tests/bookFigureLoading.browser.test.tsx` holds both.
 */
export const BookImageLoading = createContext<'lazy' | 'eager'>('lazy')

/**
 * What `BookReader` hands `BookImageLoading`: lazy only where scrolled and
 * where the browser anchors its scroll. Without anchoring (Safari before
 * 27), each figure that loads above the line read would move the text, once
 * a figure, so every one is fetched as the book opens and the text moves
 * once.
 */
export function bookImageLoading(paged: boolean): 'lazy' | 'eager' {
  return paged || !anchorsScroll() ? 'eager' : 'lazy'
}

/** Whether the engine keeps the line read in place as content above it grows. */
function anchorsScroll(): boolean {
  return (
    typeof CSS !== 'undefined' &&
    typeof CSS.supports === 'function' &&
    CSS.supports('overflow-anchor', 'auto')
  )
}
