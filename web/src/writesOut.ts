/**
 * Writes still out, by work: what a reader opening waits for before it reads
 * what a reader closed a moment ago may still be writing, so the read cannot
 * overtake that write and answer the document from before it (O657, as O427
 * has the readers wait for progress saves).
 */
export interface WritesOut {
  /** `write`, counted as out for `work` until it settles, and handed back. */
  track<T>(work: string, write: Promise<T>): Promise<T>
  /**
   * Settles once every write out for `work` at the call has settled, or `ms`
   * after the call, whichever comes first; never rejects. The bound is what
   * keeps a write the network holds open from holding the read with it.
   */
  settledWithin(work: string, ms: number): Promise<void>
}

export function writesOut(): WritesOut {
  const out = new Map<string, Set<Promise<unknown>>>()
  return {
    track(work, write) {
      const writes = out.get(work) ?? new Set<Promise<unknown>>()
      out.set(work, writes)
      writes.add(write)
      const settle = () => {
        writes.delete(write)
        if (writes.size === 0 && out.get(work) === writes) out.delete(work)
      }
      write.then(settle, settle)
      return write
    },
    async settledWithin(work, ms) {
      const writes = out.get(work)
      if (!writes) return
      let timer: ReturnType<typeof setTimeout> | undefined
      const late = new Promise<void>((resolve) => {
        timer = setTimeout(resolve, ms)
      })
      try {
        await Promise.race([Promise.allSettled([...writes]), late])
      } finally {
        clearTimeout(timer)
      }
    },
  }
}
