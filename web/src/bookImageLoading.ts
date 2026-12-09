import { createContext } from 'react'

/**
 * How a book's images are fetched where the text draws them. Scrolled, each
 * as the reader nears it: the browser's scroll anchoring holds the line read
 * as one loads above it. Paged, as the book opens (O332): the pages are
 * counted from the images' sizes, so one whose size is known only once it
 * loads moves every page after it and places the reader again. A figure whose
 * box `/book` sizes moves nothing as it loads, so `figureLoading` leaves it
 * until the reader nears it. `tests/bookFigureLoading.browser.test.tsx` and
 * `tests/bookLazyFigures.browser.test.tsx` hold both.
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

/**
 * The addresses of the figures on the page or spread a paged book opened at
 * (`figuresShown`), which `figureLoading` leaves to be fetched at once.
 */
export const OpeningFigures = createContext<ReadonlySet<string>>(new Set())

/**
 * How `Figures` fetches a figure the text draws where its images are fetched
 * as `loading` says. A paged figure whose box `/book` sizes (`sized`) keeps
 * that box before its bytes come, so it can wait until the reader nears it
 * without moving a page, and is fetched lazily unless the book opened on its
 * page or spread (`opening`), where the reader wants it at once. Every other
 * figure goes as `loading` says: one without a size moves every page after
 * it as it loads, and a full-page image, a cover among them, is boxed by its
 * page and not by a size `/book` sends.
 */
export function figureLoading(
  loading: 'lazy' | 'eager',
  sized: boolean,
  opening: boolean,
): 'lazy' | 'eager' {
  return sized && !opening ? 'lazy' : loading
}

/**
 * The addresses of the figures `text` draws on the page or spread it shows,
 * in part or whole.
 */
export function figuresShown(text: HTMLElement): Set<string> {
  const screen = text.getBoundingClientRect()
  const shown = new Set<string>()
  for (const figure of text.querySelectorAll('[data-figure]')) {
    const box = figure.getBoundingClientRect()
    const address = figure.querySelector('img')?.getAttribute('src')
    if (
      address &&
      box.right > screen.left &&
      box.left < screen.right &&
      box.bottom > screen.top &&
      box.top < screen.bottom
    ) {
      shown.add(address)
    }
  }
  return shown
}

/** Whether the engine keeps the line read in place as content above it grows. */
function anchorsScroll(): boolean {
  return (
    typeof CSS !== 'undefined' &&
    typeof CSS.supports === 'function' &&
    CSS.supports('overflow-anchor', 'auto')
  )
}
