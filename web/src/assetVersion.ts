import type { Resolver } from './resolver'

interface SlotMember {
  prefix: string
  path: string | undefined
}

/**
 * Each slot's member page (`{sha256}-{offset}`) and archive path, or `null`
 * where the slot shows none: asked once per resolver, edition, and slot so
 * renders avoid repeated wasm crossings. Keyed by the resolver so replacing
 * it after a correction or stale `ETag` drops stale entries automatically.
 */
const memberPages = new WeakMap<
  Resolver,
  Map<string, Map<number, SlotMember | null>>
>()

// Mirrors cover::has_ascii_extension so .PDF and .pdf match identically
// without Unicode case-folding falsely matching non-ASCII characters.
function hasAsciiExtension(path: string, suffix: string): boolean {
  if (suffix.length === 0 || path.length < suffix.length) return false
  const offset = path.length - suffix.length
  for (let i = 0; i < suffix.length; i++) {
    let a = path.charCodeAt(offset + i)
    let b = suffix.charCodeAt(i)
    if (a >= 65 && a <= 90) a += 32
    if (b >= 65 && b <= 90) b += 32
    if (a !== b) return false
  }
  return true
}

function renderTagFor(
  path: string | undefined,
  renderTags: Record<string, string> | undefined,
): string | undefined {
  if (path === undefined || renderTags === undefined) return undefined
  for (const [ext, tag] of Object.entries(renderTags)) {
    if (tag && hasAsciiExtension(path, ext)) return tag
  }
  return undefined
}

function formatWithTag(
  prefix: string,
  suffix: string,
  path: string | undefined,
  renderTags: Record<string, string> | undefined,
): string {
  const tag = renderTagFor(path, renderTags)
  return tag ? `${prefix}-${suffix}-${tag}` : `${prefix}-${suffix}`
}

/**
 * The `?v=` of a copy file's page or thumbnail (`{sha256}-{offset}-{suffix}`,
 * plus `-{tag}` when `path` matches `renderTags`). Mirrors `cover::tile_version`
 * and `cover::cover_version` identically.
 */
export function copyAssetVersion(
  sha256: string,
  offset: number,
  suffix: string | undefined,
  path?: string,
  renderTags?: Record<string, string>,
): string | undefined {
  if (suffix === undefined) return undefined
  return formatWithTag(`${sha256}-${offset}`, suffix, path, renderTags)
}

/**
 * The `?v=` of the page or tile `slot` of `edition`: `{sha256}-{offset}-{suffix}`,
 * plus `-{tag}` when the member's path matches an entry in `renderTags`.
 * Uses `Resolver.memberPage` (O240) and `Resolver.memberPath` rather than JS
 * arithmetic so the version matches the server's cache key; `undefined`
 * without a `suffix` or a page.
 */
export function assetVersion(
  resolver: Resolver,
  edition: string,
  slot: number,
  suffix: string | undefined,
  renderTags?: Record<string, string>,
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
  let entry = slots.get(slot)
  if (entry === undefined) {
    const at = resolver.memberPage(edition, slot)
    entry = at
      ? {
          prefix: `${at.sha256}-${at.page}`,
          path: resolver.memberPath?.(edition, slot),
        }
      : null
    slots.set(slot, entry)
  }
  if (entry === null) return undefined
  return formatWithTag(entry.prefix, suffix, entry.path, renderTags)
}
