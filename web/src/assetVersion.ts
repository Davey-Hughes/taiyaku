import type { Resolver } from './resolver'

/**
 * Each slot's member page, as `{sha256}-{offset}`, or `null` where the slot
 * shows none: asked of the resolver once per resolver, edition and slot. A
 * render builds the address of every page and tile it draws, and every
 * `memberPage` crosses the wasm boundary. Keyed by the resolver object, which
 * a correction landing or a stale-`ETag` re-read replaces, so no answer
 * outlives the document it was read from.
 */
const memberPages = new WeakMap<
  Resolver,
  Map<string, Map<number, string | null>>
>()

/**
 * The `?v=` of the page or tile `slot` of `edition` shows: the server's
 * `cover::cover_version` (a page) or `tile_version` (a tile), spelt
 * `{sha256}-{offset}-{suffix}` with `suffix` the matching half of
 * `GET /api/me`'s `asset_versions`. The member and offset are the core's
 * `memberPage` (O240), as the server locates the page, never worked out here
 * from page counts: a version spelt differently names no bytes, and every
 * address goes on being revalidated. `undefined` without a `suffix` or a page.
 */
export function assetVersion(
  resolver: Resolver,
  edition: string,
  slot: number,
  suffix: string | undefined,
): string | undefined {
  if (suffix === undefined) return undefined
  let editions = memberPages.get(resolver)
  if (!editions) {
    editions = new Map()
    memberPages.set(resolver, editions)
  }
  let slots = editions.get(edition)
  if (!slots) {
    slots = new Map()
    editions.set(edition, slots)
  }
  let page = slots.get(slot)
  if (page === undefined) {
    const at = resolver.memberPage(edition, slot)
    page = at ? `${at.sha256}-${at.page}` : null
    slots.set(slot, page)
  }
  return page === null ? undefined : `${page}-${suffix}`
}
