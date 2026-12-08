import { renderToString } from 'react-dom/server'
import { StaticRouter } from 'react-router'
import { AppTree, type DocumentStart, initialDocument } from './documentStart'
import {
  sortedTiles,
  tileKey,
  tileMatchesChip,
  tilesOf,
  viewIn,
} from './library'
import { preloadDocumentRoute } from './routeChunks'

/** The same locale can have different collations in Node and a browser. */
export function documentTitleOrder(
  start: Extract<DocumentStart, { page: 'library' }>,
): string[] | undefined {
  const { chip, sort } = viewIn(
    new URL(start.url, 'http://localhost').searchParams,
  )
  if (sort !== 'title') return undefined
  const tiles = tilesOf(start.grid).filter((tile) =>
    tileMatchesChip(tile, chip),
  )
  return sortedTiles(tiles, sort, start.presentation.locale).map(tileKey)
}

/** Renders the root for one authorized document from its own snapshot. */
export async function renderDocument(
  start: DocumentStart,
  titleOrder?: string[],
): Promise<string> {
  await preloadDocumentRoute(start.page)
  const seed =
    start.page === 'library' && start.titleOrder === undefined
      ? { ...start, titleOrder: titleOrder ?? documentTitleOrder(start) }
      : start
  return renderToString(
    <StaticRouter location={start.url}>
      <AppTree initial={initialDocument(seed)} />
    </StaticRouter>,
  )
}
