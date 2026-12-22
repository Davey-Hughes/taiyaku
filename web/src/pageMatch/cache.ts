import { invert, MATCHER_VERSION, type Measurement } from './matcher'

/** A page by the member file holding it and its index within that file. */
export interface PageRef {
  sha256: string
  page: number
}

/** `a` is the read page, `b` the page drawn to line up with it. */
export interface MatchPair {
  a: PageRef
  b: PageRef
}

/** A correction to draw; `aspectA` only where it came from this pair's own measurement. */
export interface DrawFit {
  s: number
  dx: number
  dy: number
  aspectA?: number
}

export const CACHE_PREFIX = 'taiyaku.page-match.'
const INDEX_KEY = `${CACHE_PREFIX}index`

export interface CacheLimits {
  filePairs: number
  pagesPerFilePair: number
}

export const CACHE_LIMITS: CacheLimits = {
  filePairs: 32,
  pagesPerFilePair: 400,
}

export interface MatchCache {
  /** Oriented `a` to `b`, whichever way it was stored. */
  get(pair: MatchPair): Measurement | undefined
  /** `measurement` is oriented `a` to `b`. */
  put(pair: MatchPair, measurement: Measurement): void
  typical(pair: MatchPair): DrawFit | undefined
}

type Matched = Extract<Measurement, { kind: 'matched' }>
type Entry = number[]
type Pages = Record<string, Entry>

const KIND_MATCHED = 1
const KIND_WEAK = 2
const KIND_BLANK = 3
const KIND_LANDSCAPE = 4

/** Whether `a` is the low side of the pair; a pair of one file is ordered by page. */
function aIsLow({ a, b }: MatchPair): boolean {
  return a.sha256 === b.sha256 ? a.page <= b.page : a.sha256 < b.sha256
}

/** The file-pair id: the same for both directions. */
function filePairId(pair: MatchPair): string {
  return aIsLow(pair)
    ? `${pair.a.sha256}.${pair.b.sha256}`
    : `${pair.b.sha256}.${pair.a.sha256}`
}

function pageId(pair: MatchPair): string {
  return aIsLow(pair)
    ? `${pair.a.page}.${pair.b.page}`
    : `${pair.b.page}.${pair.a.page}`
}

/** Names one pair of pages for either direction; waiters and failures key on it. */
export function pairKey(pair: MatchPair): string {
  return `${filePairId(pair)}.${pageId(pair)}`
}

const round4 = (n: number): number => Math.round(n * 10000) / 10000

function encode(m: Measurement): Entry {
  const r = round4
  switch (m.kind) {
    case 'matched':
      return [
        KIND_MATCHED,
        r(m.score),
        r(m.s),
        r(m.dx),
        r(m.dy),
        r(m.aspectA),
        r(m.aspectB),
      ]
    case 'weak':
      return [KIND_WEAK, r(m.score), r(m.aspectA), r(m.aspectB)]
    case 'blank':
      return [KIND_BLANK, r(m.aspectA), r(m.aspectB)]
    case 'landscape':
      return [KIND_LANDSCAPE, r(m.aspectA), r(m.aspectB)]
  }
}

function decode(e: unknown): Measurement | undefined {
  if (!Array.isArray(e) || !e.every((n) => typeof n === 'number'))
    return undefined
  const n = e as number[]
  if (n[0] === KIND_MATCHED && n.length === 7)
    return {
      kind: 'matched',
      score: n[1],
      s: n[2],
      dx: n[3],
      dy: n[4],
      aspectA: n[5],
      aspectB: n[6],
    }
  if (n[0] === KIND_WEAK && n.length === 4)
    return { kind: 'weak', score: n[1], aspectA: n[2], aspectB: n[3] }
  if (n[0] === KIND_BLANK && n.length === 3)
    return { kind: 'blank', aspectA: n[1], aspectB: n[2] }
  if (n[0] === KIND_LANDSCAPE && n.length === 3)
    return { kind: 'landscape', aspectA: n[1], aspectB: n[2] }
  return undefined
}

/** The upper middle value of an even count, so a median is always one measured value. */
function median(values: number[]): number {
  const sorted = [...values].sort((x, y) => x - y)
  return sorted[Math.floor(sorted.length / 2)]
}

function parsePages(raw: string | null): Pages {
  if (raw === null) return {}
  try {
    const value = JSON.parse(raw) as { v?: unknown; pages?: unknown }
    if (value.v !== MATCHER_VERSION) return {}
    if (typeof value.pages !== 'object' || value.pages === null) return {}
    return value.pages as Pages
  } catch {
    return {}
  }
}

/** The ids in the index, or undefined when it is missing or unreadable. */
function parseIndex(raw: string | null): string[] | undefined {
  if (raw === null) return undefined
  try {
    const value: unknown = JSON.parse(raw)
    return Array.isArray(value)
      ? value.filter((v) => typeof v === 'string')
      : undefined
  } catch {
    return undefined
  }
}

/**
 * A bounded cache of measurements over `localStorage`, one key per pair of
 * member files so that a book's measurements are dropped together.
 *
 * Nothing here may fail the reader: a store that throws is answered as empty,
 * and a write that throws clears this cache's keys and carries on from memory.
 */
export function createMatchCache(
  storage: () => Storage | undefined,
  limits: CacheLimits = CACHE_LIMITS,
): MatchCache {
  // What this session knows, which answers once the store has refused a write.
  const memory = new Map<string, Pages>()
  const parsed = new Map<string, { raw: string; pages: Pages }>()
  const touched = new Set<string>()
  // Ids whose latest pages only this session holds, because the store refused them.
  const unsaved = new Set<string>()

  const keyOf = (id: string): string => CACHE_PREFIX + id

  function readIndex(store: Storage): string[] | undefined {
    try {
      return parseIndex(store.getItem(INDEX_KEY))
    } catch {
      return undefined
    }
  }

  /** Every key this cache owns, the index apart. */
  function dataKeys(store: Storage): string[] {
    const keys: string[] = []
    for (let i = 0; i < store.length; i++) {
      const key = store.key(i)
      if (key?.startsWith(CACHE_PREFIX) && key !== INDEX_KEY) keys.push(key)
    }
    return keys
  }

  // Memory answers for what the store no longer holds; the next put tries the store again.
  function refuse(store: Storage): void {
    for (const id of memory.keys()) unsaved.add(id)
    try {
      for (const key of [...dataKeys(store), INDEX_KEY]) store.removeItem(key)
    } catch {
      // The store is unusable; memory carries on.
    }
  }

  function readPages(id: string): Pages {
    const store = storage()
    if (!store || unsaved.has(id)) return memory.get(id) ?? {}
    let raw: string | null
    try {
      raw = store.getItem(keyOf(id))
    } catch {
      return memory.get(id) ?? {}
    }
    if (raw === null) return {}
    const seen = parsed.get(id)
    if (seen?.raw === raw) return seen.pages
    const pages = parsePages(raw)
    parsed.set(id, { raw, pages })
    return pages
  }

  // Least recently used as of each pair's first use this session: the index is
  // reordered at most once per pair of files, so reading pages writes nothing.
  function touch(id: string): void {
    if (touched.has(id)) return
    touched.add(id)
    const store = storage()
    if (!store) return
    const index = readIndex(store)
    if (!index || index[0] === id || !index.includes(id)) return
    try {
      store.setItem(
        INDEX_KEY,
        JSON.stringify([id, ...index.filter((i) => i !== id)]),
      )
    } catch {
      refuse(store)
    }
  }

  /** The matched pages of the pair of files, oriented to `pair`, with the page on `pair.a`'s side. */
  function matchedPages(pair: MatchPair): Array<{ aPage: number; m: Matched }> {
    const id = filePairId(pair)
    const low = aIsLow(pair)
    const out: Array<{ aPage: number; m: Matched }> = []
    for (const [name, entry] of Object.entries(readPages(id))) {
      const stored = decode(entry)
      const [lp, hp] = name.split('.').map(Number)
      if (!stored || Number.isNaN(lp) || Number.isNaN(hp)) continue
      const m = low ? stored : invert(stored)
      if (m.kind === 'matched') out.push({ aPage: low ? lp : hp, m })
    }
    return out
  }

  return {
    get(pair) {
      const id = filePairId(pair)
      const pages = readPages(id)
      const entry = decode(pages[pageId(pair)])
      if (!entry) return undefined
      touch(id)
      return aIsLow(pair) ? entry : invert(entry)
    },

    put(pair, measurement) {
      const id = filePairId(pair)
      const name = pageId(pair)
      const stored = aIsLow(pair) ? measurement : invert(measurement)
      const pages: Pages = { ...readPages(id) }
      // Re-inserting moves the page to the newest end of the object's order.
      delete pages[name]
      pages[name] = encode(stored)
      const names = Object.keys(pages)
      for (const old of names.slice(
        0,
        Math.max(0, names.length - limits.pagesPerFilePair),
      ))
        delete pages[old]
      memory.set(id, pages)

      const store = storage()
      if (!store) return
      try {
        // The index is read and written whole, so two tabs writing at once can
        // each leave the other's new pair out of it. A pair stored but missing
        // from it counts as the oldest, so every pair can still be evicted.
        const indexed = readIndex(store) ?? []
        const known = [
          ...indexed,
          ...dataKeys(store)
            .map((key) => key.slice(CACHE_PREFIX.length))
            .filter((stored) => !indexed.includes(stored)),
        ]
        const index = [id, ...known.filter((i) => i !== id)]
        for (const gone of index.splice(limits.filePairs)) {
          store.removeItem(keyOf(gone))
          memory.delete(gone)
          parsed.delete(gone)
        }
        store.setItem(keyOf(id), JSON.stringify({ v: MATCHER_VERSION, pages }))
        store.setItem(INDEX_KEY, JSON.stringify(index))
        unsaved.delete(id)
      } catch {
        refuse(store)
      }
    },

    typical(pair) {
      const matched = matchedPages(pair)
      if (matched.length === 0) return undefined
      touch(filePairId(pair))
      const sameSide = matched.filter(
        ({ aPage }) => (aPage & 1) === (pair.a.page & 1),
      )
      return {
        s: median(matched.map(({ m }) => m.s)),
        dx: sameSide.length ? median(sameSide.map(({ m }) => m.dx)) : 0,
        dy: sameSide.length ? median(sameSide.map(({ m }) => m.dy)) : 0,
      }
    },
  }
}

/** What to draw for the pair: its own measurement, else the files' typical correction, none for a landscape page. */
export function correctionFor(
  cache: MatchCache,
  pair: MatchPair,
): DrawFit | undefined {
  const m = cache.get(pair)
  if (m?.kind === 'landscape') return undefined
  if (m?.kind === 'matched')
    return { s: m.s, dx: m.dx, dy: m.dy, aspectA: m.aspectA }
  return cache.typical(pair)
}

function localStore(): Storage | undefined {
  try {
    return globalThis.localStorage
  } catch {
    return undefined
  }
}

export const pageMatchCache: MatchCache = createMatchCache(localStore)
