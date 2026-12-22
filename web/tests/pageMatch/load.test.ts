import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { createWorkerMeasure } from '../../src/pageMatch/load'
import type { Measurement } from '../../src/pageMatch/matcher'
import type { WorkerJob, WorkerReply } from '../../src/pageMatch/worker'

/**
 * Measuring in a worker, with the worker and the page bitmaps faked: what
 * happens to a job, and to the worker, when the worker answers, hangs, sends
 * what cannot be read, or cannot be sent the pages.
 */

const TIMEOUT = 1000

const measurement: Measurement = {
  kind: 'blank',
  aspectA: 0.7,
  aspectB: 0.7,
}

class FakeWorker {
  onmessage: ((event: MessageEvent<WorkerReply>) => void) | null = null
  onerror: (() => void) | null = null
  onmessageerror: (() => void) | null = null
  readonly posted: WorkerJob[] = []
  terminated = false
  refuses = false
  postMessage(job: WorkerJob): void {
    if (this.refuses) throw new Error('cannot be cloned')
    this.posted.push(job)
  }
  terminate(): void {
    this.terminated = true
  }
  answer(reply: WorkerReply): void {
    this.onmessage?.({ data: reply } as MessageEvent<WorkerReply>)
  }
}

interface FakeBitmap {
  src: string
  close: ReturnType<typeof vi.fn>
}

let workers: FakeWorker[]
let bitmaps: FakeBitmap[]

function measureWith(bitmapOf?: (src: string) => Promise<ImageBitmap>) {
  return createWorkerMeasure({
    makeWorker: () => {
      const made = new FakeWorker()
      workers.push(made)
      return made as unknown as Worker
    },
    bitmapOf:
      bitmapOf ??
      (async (src) => {
        const made = { src, close: vi.fn() }
        bitmaps.push(made)
        return made as unknown as ImageBitmap
      }),
    timeoutMs: TIMEOUT,
  })
}

/** Lets the job's bitmaps be made and the job be sent. */
const sent = () => vi.advanceTimersByTimeAsync(0)

/** Whether `p` has settled, and how, without waiting for it. */
function watch(p: Promise<unknown>): { state: string } {
  const seen = { state: 'pending' }
  p.then(
    () => {
      seen.state = 'resolved'
    },
    () => {
      seen.state = 'rejected'
    },
  )
  return seen
}

beforeEach(() => {
  vi.useFakeTimers()
  workers = []
  bitmaps = []
})

afterEach(() => {
  vi.useRealTimers()
})

describe('measuring in a worker', () => {
  it("answers with the worker's measurement, in one worker", async () => {
    const measure = measureWith()
    const first = measure('a1', 'b1')
    await sent()
    const [worker] = workers
    worker.answer({ id: worker.posted[0].id, measurement })
    await expect(first).resolves.toEqual(measurement)
    const second = measure('a2', 'b2')
    await sent()
    worker.answer({ id: worker.posted[1].id, measurement })
    await expect(second).resolves.toEqual(measurement)
    expect(workers).toHaveLength(1)
  })

  it('fails a job the worker never answers, ends that worker, and starts another', async () => {
    const measure = measureWith()
    const hung = watch(measure('a1', 'b1'))
    await sent()
    await vi.advanceTimersByTimeAsync(TIMEOUT - 1)
    expect(hung.state).toBe('pending')
    await vi.advanceTimersByTimeAsync(1)
    expect(hung.state).toBe('rejected')
    expect(workers[0].terminated).toBe(true)

    const next = measure('a2', 'b2')
    await sent()
    expect(workers).toHaveLength(2)
    expect(workers[1].posted).toHaveLength(1)
    workers[1].answer({ id: workers[1].posted[0].id, measurement })
    await expect(next).resolves.toEqual(measurement)
  })

  it('fails the job when a reply cannot be read, and starts another worker', async () => {
    const measure = measureWith()
    const unread = watch(measure('a1', 'b1'))
    await sent()
    workers[0].onmessageerror?.()
    await vi.advanceTimersByTimeAsync(0)
    expect(unread.state).toBe('rejected')
    expect(workers[0].terminated).toBe(true)
    void measure('a2', 'b2').catch(() => {})
    await sent()
    expect(workers).toHaveLength(2)
  })

  it('closes both pages when they cannot be sent', async () => {
    const measure = measureWith()
    // A worker is made with the first job, so one that refuses is set up then.
    const first = measure('a1', 'b1')
    await sent()
    workers[0].answer({ id: workers[0].posted[0].id, measurement })
    await first
    workers[0].refuses = true
    bitmaps.length = 0
    await expect(measure('a2', 'b2')).rejects.toThrow('cannot be cloned')
    expect(bitmaps.map((b) => b.src)).toEqual(['a2', 'b2'])
    for (const bitmap of bitmaps) expect(bitmap.close).toHaveBeenCalled()
  })

  it('closes the page that was made when the other cannot be', async () => {
    const made = { src: 'a', close: vi.fn() }
    const measure = measureWith(async (src) => {
      if (src === 'b') throw new Error('no page b')
      return made as unknown as ImageBitmap
    })
    await expect(measure('a', 'b')).rejects.toThrow('no page b')
    expect(made.close).toHaveBeenCalled()
    expect(workers).toHaveLength(0)
  })
})
