import {
  type MatchCache,
  type MatchPair,
  pageMatchCache,
  pairKey,
} from './cache'
import { measureInWorker } from './load'
import type { Measurement } from './matcher'

/** One pair, and the addresses of its two pages at the smallest rendition. */
export interface MatchJob {
  pair: MatchPair
  a: string
  b: string
}

export type Measure = (a: string, b: string) => Promise<Measurement>

export interface Measurer {
  /** Replaces the window's jobs not yet started; `stale` is asked before each starts, and a stale window is dropped whole. */
  ahead(jobs: MatchJob[], stale: () => boolean): void
  /** Measures this pair before any window job. Settles when it is cached or has failed, at once if cached already; never rejects. */
  ensure(job: MatchJob): Promise<void>
}

/**
 * Measures one pair at a time, so the reader's own decodes and the worker
 * never compete with a queue of them. A pair that failed is not tried again
 * this session: a page that will not decode would fail the same way each time.
 */
export function createMeasurer(cache: MatchCache, measure: Measure): Measurer {
  const asked: MatchJob[] = []
  let planned: MatchJob[] = []
  let stale: () => boolean = () => true
  let running: string | undefined
  const waiters = new Map<string, Array<() => void>>()
  const failed = new Set<string>()

  const release = (key: string): void => {
    const done = waiters.get(key)
    waiters.delete(key)
    for (const resolve of done ?? []) resolve()
  }

  const unneeded = (job: MatchJob): boolean =>
    failed.has(pairKey(job.pair)) || cache.get(job.pair) !== undefined

  function next(): MatchJob | undefined {
    for (let job = asked.shift(); job; job = asked.shift()) {
      if (!unneeded(job)) return job
      release(pairKey(job.pair))
    }
    while (planned.length > 0) {
      if (stale()) {
        planned = []
        return undefined
      }
      const job = planned.shift()
      if (job && !unneeded(job)) return job
    }
    return undefined
  }

  function pump(): void {
    if (running !== undefined) return
    const job = next()
    if (!job) return
    const key = pairKey(job.pair)
    running = key
    // Started inside the executor so `measure` is called before `pump` returns.
    void new Promise<Measurement>((resolve) => resolve(measure(job.a, job.b)))
      .then((measurement) => cache.put(job.pair, measurement))
      // A failed measurement and a cache that throws end the same way: the
      // pair is not tried again, and its waiters are released below.
      .catch(() => {
        failed.add(key)
      })
      .finally(() => {
        running = undefined
        release(key)
        pump()
      })
  }

  return {
    ahead(jobs, isStale) {
      planned = [...jobs]
      stale = isStale
      pump()
    },

    ensure(job) {
      const key = pairKey(job.pair)
      if (unneeded(job)) return Promise.resolve()
      return new Promise<void>((resolve) => {
        waiters.set(key, [...(waiters.get(key) ?? []), resolve])
        if (running !== key && !asked.some((j) => pairKey(j.pair) === key))
          asked.push(job)
        pump()
      })
    },
  }
}

export const pageMeasurer: Measurer = createMeasurer(
  pageMatchCache,
  measureInWorker,
)
