/** What a wait with a limit settles with, and that neither end leaves a timer. */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { within } from '../src/within'
import { deferred } from './support/async'

beforeEach(() => {
  vi.useFakeTimers()
})

afterEach(() => {
  vi.useRealTimers()
})

describe('within', () => {
  it('answers with the value when it comes first, and leaves no timer', async () => {
    const wait = deferred<string>()
    const answer = within(wait.promise, 2000)
    await vi.advanceTimersByTimeAsync(1999)
    wait.resolve('here')
    expect(await answer).toBe('here')
    expect(vi.getTimerCount()).toBe(0)
  })

  it('answers `undefined` at the limit and not 1 ms before, and leaves no timer', async () => {
    const settled = vi.fn()
    void within(deferred<string>().promise, 2000).then(settled)
    await vi.advanceTimersByTimeAsync(1999)
    expect(settled).not.toHaveBeenCalled()
    await vi.advanceTimersByTimeAsync(1)
    expect(settled.mock.calls).toEqual([[undefined]])
    expect(vi.getTimerCount()).toBe(0)
  })

  it('passes a rejection through, and leaves no timer', async () => {
    const wait = deferred<string>()
    const answer = within(wait.promise, 2000)
    wait.reject(new Error('no server'))
    await expect(answer).rejects.toThrow('no server')
    expect(vi.getTimerCount()).toBe(0)
  })
})
