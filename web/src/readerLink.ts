import { readerPath, type WorkCard } from './library'
import { preloadReaderForPath } from './routeChunks'

/** Warm the same reader the link opens as soon as the pointer or focus arrives. */
export function readerLinkProps(work: WorkCard) {
  const to = readerPath(work)
  const preload = () => preloadReaderForPath(to)
  return { to, onPointerEnter: preload, onFocus: preload }
}
