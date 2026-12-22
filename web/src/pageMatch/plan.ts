import type { ReadingState } from '../reading'
import type { At } from '../resolver'
import type { SlotGroup } from '../modules/prefetch'
import { SIZE_LADDER } from '../pageSize'
import {
  correctionFor,
  type MatchCache,
  pageMatchCache,
  pairKey,
} from './cache'
import type { PageMatch } from './draw'
import { type MatchJob, type Measurer, pageMeasurer } from './measurer'

/** How long the reader stays at a place before its pairs are measured. */
export const REST_MS = 150
/** `SIZE_LADDER[0]`: the server's smallest rendition, 512. */
export const MEASURE_LONG_EDGE: number = SIZE_LADDER[0]

/**
 * The edition Space goes to: the one before this flip's start when viewing the
 * authority, else the authority. When that is the edition already viewed, the
 * next edition in the list.
 */
export function flipTarget(
  state: ReadingState,
  previous: string,
  editions: string[],
): string | undefined {
  if (editions.length < 2) return undefined
  const target = state.viewing === state.authority ? previous : state.authority
  if (target !== state.viewing) return target
  return editions[(editions.indexOf(state.viewing) + 1) % editions.length]
}

interface Side {
  at: At | undefined
  small: string | undefined
}

/** A half of a joined spread is a crop of a page, so it has no whole page to measure. */
export function matchJob(read: Side, other: Side): MatchJob | undefined {
  if (!read.at || !other.at || !read.small || !other.small) return undefined
  if (read.at.half || other.at.half) return undefined
  return {
    pair: {
      a: { sha256: read.at.sha256, page: read.at.page },
      b: { sha256: other.at.sha256, page: other.at.page },
    },
    a: read.small,
    b: other.small,
  }
}

/** The place, the two after it, then the one before: the order a reader is likely to need them. */
export function pairsAround(
  groups: SlotGroup[],
  slot: number,
  job: (slot: number) => MatchJob | undefined,
): MatchJob[] {
  const here = groups.findIndex((group) => group.slots.includes(slot))
  if (here < 0) return []
  const jobs: MatchJob[] = []
  for (const offset of [0, 1, 2, -1]) {
    const group = groups[here + offset]
    if (!group || group.spread) continue
    const found = job(group.slots[0])
    if (found) jobs.push(found)
  }
  return jobs
}

/** The key names the orientation and the anchor too, since either change is a change of role for the picture on screen. */
export function pageMatchFor(
  job: MatchJob,
  anchor: string,
  cache: MatchCache = pageMatchCache,
  measurer: Measurer = pageMeasurer,
): PageMatch {
  const { a } = job.pair
  return {
    key: `${pairKey(job.pair)}|${a.sha256}.${a.page}|${anchor}`,
    anchor,
    fit: () => correctionFor(cache, job.pair),
    measured: () => measurer.ensure(job),
  }
}
