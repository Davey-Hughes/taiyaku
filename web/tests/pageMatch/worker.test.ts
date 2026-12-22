import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import type { WorkerJob, WorkerReply } from '../../src/pageMatch/worker'

/**
 * The worker's side of a job, in node: `self` and `OffscreenCanvas` are
 * stood in for, so what it answers and what it closes can be seen.
 */

const scope: {
  onmessage: ((event: { data: WorkerJob }) => void) | null
  postMessage: ReturnType<typeof vi.fn<(reply: WorkerReply) => void>>
} = { onmessage: null, postMessage: vi.fn() }

/** Whether the canvas gives a 2d context, read as each one is made. */
let drawable = true

class FakeCanvas {
  readonly width: number
  readonly height: number
  constructor(width: number, height: number) {
    this.width = width
    this.height = height
  }
  getContext() {
    if (!drawable) return null
    const { width, height } = this
    return {
      imageSmoothingQuality: 'low',
      drawImage: () => {},
      // A white page: blank, which ends the measurement quickly.
      getImageData: () => ({
        data: new Uint8ClampedArray(width * height * 4).fill(255),
      }),
    }
  }
}

beforeAll(async () => {
  vi.stubGlobal('self', scope)
  vi.stubGlobal('OffscreenCanvas', FakeCanvas)
  await import('../../src/pageMatch/worker')
})

afterAll(() => {
  vi.unstubAllGlobals()
})

function job(id: number) {
  const a = { width: 340, height: 480, close: vi.fn() }
  const b = { width: 320, height: 480, close: vi.fn() }
  return {
    a,
    b,
    data: { id, a, b } as unknown as WorkerJob,
  }
}

describe('the page-matching worker', () => {
  it('answers a measurement and closes both pages', () => {
    drawable = true
    const { a, b, data } = job(1)
    scope.onmessage?.({ data })
    expect(scope.postMessage).toHaveBeenLastCalledWith({
      id: 1,
      measurement: expect.objectContaining({ kind: 'blank' }),
    })
    expect(a.close).toHaveBeenCalled()
    expect(b.close).toHaveBeenCalled()
  })

  it('answers an error and closes both pages when the first cannot be drawn', () => {
    drawable = false
    const { a, b, data } = job(2)
    scope.onmessage?.({ data })
    expect(scope.postMessage).toHaveBeenLastCalledWith({
      id: 2,
      error: 'No 2d context',
    })
    expect(a.close).toHaveBeenCalled()
    expect(b.close).toHaveBeenCalled()
  })
})
