/**
 * `writesOut`: what a reader opening waits for before it reads what a closed
 * reader may still be writing.
 */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { deferred } from './support/async'
import { writesOut } from '../src/writesOut'

beforeEach(() => {
  vi.useFakeTimers()
})

afterEach(() => {
  vi.useRealTimers()
})

/** Whether `wait` has settled, after every microtask queued so far has run. */
async function settled(wait: Promise<void>): Promise<boolean> {
  let done = false
  void wait.then(() => {
    done = true
  })
  await vi.advanceTimersByTimeAsync(0)
  return done
}

describe('writesOut', () => {
  it('waits for nothing where no write is out for the work', async () => {
    const writes = writesOut()
    expect(await settled(writes.settledWithin('kaguya', 2000))).toBe(true)
  })

  it('waits for a write out for the work until it answers', async () => {
    const writes = writesOut()
    const write = deferred<string>()
    writes.track('kaguya', write.promise)
    const wait = writes.settledWithin('kaguya', 2000)
    expect(await settled(wait)).toBe(false)
    write.resolve('n2')
    expect(await settled(wait)).toBe(true)
    expect(vi.getTimerCount()).toBe(0)
  })

  /** A failed write has nothing more to wait for, and is still its caller's to handle. */
  it('stops waiting for a write that fails, and hands the failure back', async () => {
    const writes = writesOut()
    const write = deferred<string>()
    const tracked = writes.track('kaguya', write.promise)
    expect(tracked).toBe(write.promise)
    const wait = writes.settledWithin('kaguya', 2000)
    write.reject(new Error('writing notes: 500'))
    await expect(tracked).rejects.toThrow('500')
    expect(await settled(wait)).toBe(true)
  })

  it("does not wait for another work's writes", async () => {
    const writes = writesOut()
    writes.track('gotoubun', deferred<string>().promise)
    expect(await settled(writes.settledWithin('kaguya', 2000))).toBe(true)
  })

  /** A write the network holds open must not keep a reader from its notes. */
  it('gives up waiting once the bound has passed', async () => {
    const writes = writesOut()
    writes.track('kaguya', deferred<string>().promise)
    const wait = writes.settledWithin('kaguya', 2000)
    await vi.advanceTimersByTimeAsync(1999)
    expect(await settled(wait)).toBe(false)
    await vi.advanceTimersByTimeAsync(1)
    expect(await settled(wait)).toBe(true)
  })

  it('does not wait for a write sent after the call', async () => {
    const writes = writesOut()
    const first = deferred<string>()
    writes.track('kaguya', first.promise)
    const wait = writes.settledWithin('kaguya', 2000)
    writes.track('kaguya', deferred<string>().promise)
    first.resolve('n2')
    expect(await settled(wait)).toBe(true)
  })

  /** Every write out is waited for, not only the newest. */
  it('waits for every write out for the work', async () => {
    const writes = writesOut()
    const first = deferred<string>()
    const second = deferred<string>()
    writes.track('kaguya', first.promise)
    writes.track('kaguya', second.promise)
    const wait = writes.settledWithin('kaguya', 2000)
    second.resolve('n3')
    expect(await settled(wait)).toBe(false)
    first.resolve('n2')
    expect(await settled(wait)).toBe(true)
  })

  /** A write that has answered is forgotten: a later read sets no bound at all. */
  it('forgets a write once it has answered', async () => {
    const writes = writesOut()
    const write = deferred<string>()
    writes.track('kaguya', write.promise)
    write.resolve('n2')
    await vi.advanceTimersByTimeAsync(0)
    const wait = writes.settledWithin('kaguya', 2000)
    expect(vi.getTimerCount()).toBe(0)
    expect(await settled(wait)).toBe(true)
  })
})
