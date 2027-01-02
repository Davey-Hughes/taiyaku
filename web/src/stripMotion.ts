import { anchorsScroll } from './bookImageLoading'

/** Where the strip stood, to tell its reader's scrolling from the browser's. */
export interface StripMark {
  /** The first page in view, and how far below the strip's box it began. */
  page: Element | undefined
  below: number
  scrollTop: number
  room: number
  /** What a page changes as it comes. */
  size: readonly number[]
  /** Whether it has changed since. */
  resized: boolean
}

/** How long an input counts with nothing moving, before its scroll or in it. */
export const INPUT_COUNTS_MS = 300

/**
 * The most of it that one frame spends. The strip cannot be seen to move while
 * the page is busy, so a long frame says little of what the input scrolled.
 */
const FRAME_SPENDS_MS = 50

/** How long the reader's last input still counts, spent as frames are drawn. */
export function inputTime() {
  let left = 0
  let last = 0
  let frame = 0
  const spend = () => {
    const now = performance.now()
    left -= Math.min(now - last, FRAME_SPENDS_MS)
    last = now
    frame = left > 0 ? requestAnimationFrame(spend) : 0
  }
  return {
    counts: () => left > 0,
    start: () => {
      left = INPUT_COUNTS_MS
      last = performance.now()
      if (!frame) frame = requestAnimationFrame(spend)
    },
    stop: () => {
      left = 0
    },
  }
}

/** Frames in one place after which the strip has stopped, not only paused. */
export const STOPPED = 3

/** Every page of the strip, the last one too. */
export const STRIP_PAGES = '[data-comic-scroll-slot], [data-comic-scroll-final]'

export function intersects(box: DOMRect, area: DOMRect): boolean {
  return (
    area.width > 0 &&
    area.height > 0 &&
    box.width > 0 &&
    box.height > 0 &&
    box.left < area.right &&
    area.left < box.right &&
    box.top < area.bottom &&
    area.top < box.bottom
  )
}

/**
 * Whether a page of the strip in view has yet to come. It stands in a guessed
 * room till then, and a taller one would put the end of the volume out of
 * view, so a reader who scrolled there has not reached it for certain.
 */
export function pageOnItsWay(area: HTMLElement): boolean {
  const bounds = area.getBoundingClientRect()
  return [...area.querySelectorAll(STRIP_PAGES)].some((page) => {
    const image = page.querySelector<HTMLImageElement>('img[src]')
    return (
      image?.complete === false &&
      intersects(image.getBoundingClientRect(), bounds)
    )
  })
}

/** How far a page begins below the top of the strip's box. */
export const below = (area: HTMLElement, page: Element) =>
  page.getBoundingClientRect().top - area.getBoundingClientRect().top

const sizeOf = (area: HTMLElement, page: Element | undefined) => [
  area.clientWidth,
  area.clientHeight,
  area.scrollHeight,
  // Along the strip, so scrolling does not change it.
  page?.isConnected ? below(area, page) + area.scrollTop : 0,
]

export function markStrip(area: HTMLElement): StripMark {
  const { height } = area.getBoundingClientRect()
  const page = [...area.querySelectorAll(STRIP_PAGES)].find((group) => {
    const top = below(area, group)
    return top < height && top + group.getBoundingClientRect().height > 1
  })
  return {
    page,
    below: page ? below(area, page) : 0,
    scrollTop: area.scrollTop,
    room: area.scrollHeight,
    size: sizeOf(area, page),
    resized: false,
  }
}

/** Whether the box the strip scrolls in is another size than at `mark`. */
export function viewChanged(area: HTMLElement, mark: StripMark): boolean {
  return area.clientWidth !== mark.size[0] || area.clientHeight !== mark.size[1]
}

/**
 * How far the reader has scrolled the strip on since `mark`, less than zero
 * for back. The offset alone does not say: as a page above comes, the browser
 * moves it to keep what is on screen, so then what counts is how far the page
 * that was on screen has gone.
 *
 * `undefined` while the strip is changing size: where it comes to stand is
 * not settled yet. Ask again in the next frame.
 */
export function readerMoved(
  area: HTMLElement,
  mark: StripMark,
): number | undefined {
  const size = sizeOf(area, mark.page)
  if (size.some((value, i) => Math.abs(value - mark.size[i]) >= 0.5)) {
    mark.size = size
    mark.resized = true
    return undefined
  }
  const scrolled = area.scrollTop - mark.scrollTop
  if (!mark.resized) return scrolled
  if (!mark.page?.isConnected || scrolled === 0) return 0
  const past = mark.below - below(area, mark.page)
  if (Math.abs(past) < 1) return 0
  // A strip that got shorter is moved to its new end where it was past it.
  const shortened =
    area.scrollHeight < mark.room &&
    area.scrollTop >= area.scrollHeight - area.clientHeight - 1
  if (shortened && past < 0) return 0
  // Without a correction, a page that shrank above moves the rest by itself.
  if (!anchorsScroll() && past > 0 !== scrolled > 0) return 0
  return past
}
