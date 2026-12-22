import type { Measurement } from './matcher'
import type { WorkerJob, WorkerReply } from './worker'

interface Pending {
  resolve(m: Measurement): void
  reject(e: Error): void
}

/**
 * How long one pair may take in the worker. Far longer than a pair takes: it
 * exists only to free the measurer's one in-flight job from a worker that
 * hangs.
 */
export const JOB_TIMEOUT_MS = 30_000

/** What measuring in a worker is made of; the tests hand in their own. */
export interface WorkerParts {
  makeWorker: () => Worker
  bitmapOf: (src: string) => Promise<ImageBitmap>
  timeoutMs: number
}

/**
 * Measures each pair in one worker, started when first needed; a worker that
 * fails, hangs or sends what cannot be read is ended, and the next pair starts
 * another.
 */
export function createWorkerMeasure({
  makeWorker,
  bitmapOf,
  timeoutMs,
}: WorkerParts): (a: string, b: string) => Promise<Measurement> {
  let worker: Worker | undefined
  let nextId = 0
  const pending = new Map<number, Pending>()

  /** Ends `made` and fails every job waiting on it. */
  function drop(made: Worker, reason: string): void {
    if (worker === made) worker = undefined
    made.terminate()
    for (const waiting of pending.values()) waiting.reject(new Error(reason))
    pending.clear()
  }

  function start(): Worker {
    const made = makeWorker()
    made.onmessage = (event: MessageEvent<WorkerReply>) => {
      const waiting = pending.get(event.data.id)
      if (!waiting) return
      pending.delete(event.data.id)
      if ('error' in event.data) waiting.reject(new Error(event.data.error))
      else waiting.resolve(event.data.measurement)
    }
    // A crashed worker answers nothing more, and a reply that cannot be read leaves its job unanswered.
    made.onerror = () => drop(made, 'The page-matching worker failed')
    made.onmessageerror = () =>
      drop(made, 'The page-matching worker sent an unreadable reply')
    return made
  }

  return async (a, b) => {
    const made = await Promise.allSettled([bitmapOf(a), bitmapOf(b)])
    if (made[0].status === 'rejected' || made[1].status === 'rejected') {
      // A bitmap that was made is not handed on, so it is closed here.
      for (const result of made)
        if (result.status === 'fulfilled') result.value.close()
      const failure = made.find((r) => r.status === 'rejected')
      throw failure?.status === 'rejected'
        ? failure.reason
        : new Error('No page')
    }
    const [first, second] = [made[0].value, made[1].value]
    worker ??= start()
    const used = worker
    const id = nextId++
    const job: WorkerJob = { id, a: first, b: second }
    return new Promise<Measurement>((resolve, reject) => {
      const timer = setTimeout(
        () => drop(used, 'The page-matching worker took too long'),
        timeoutMs,
      )
      pending.set(id, {
        resolve: (m) => {
          clearTimeout(timer)
          resolve(m)
        },
        reject: (e) => {
          clearTimeout(timer)
          reject(e)
        },
      })
      try {
        used.postMessage(job, [first, second])
      } catch (error) {
        clearTimeout(timer)
        pending.delete(id)
        // Not handed on, so still this side's to close.
        first.close()
        second.close()
        reject(error)
      }
    })
  }
}

function startWorker(): Worker {
  // Written in this form because Vite bundles a worker only when it sees it.
  return new Worker(new URL('./worker.ts', import.meta.url), {
    type: 'module',
  })
}

async function loadBitmap(src: string): Promise<ImageBitmap> {
  // An image, not `fetch`, so the browser's cache and cookies see the request.
  const image = new Image()
  image.fetchPriority = 'low'
  image.src = src
  await image.decode()
  return createImageBitmap(image)
}

const inBrowser = createWorkerMeasure({
  makeWorker: startWorker,
  bitmapOf: loadBitmap,
  timeoutMs: JOB_TIMEOUT_MS,
})

/** Measures the pair in a worker; rejects where the browser cannot, so the reader there is untouched. */
export async function measureInWorker(
  a: string,
  b: string,
): Promise<Measurement> {
  if (
    typeof Worker === 'undefined' ||
    typeof createImageBitmap === 'undefined' ||
    typeof OffscreenCanvas === 'undefined'
  )
    throw new Error('Page matching needs a worker and OffscreenCanvas')
  return inBrowser(a, b)
}
