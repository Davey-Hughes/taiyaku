/**
 * `remember`: the rule for when `App.tsx` reuses an answer from the render
 * before rather than crossing into the resolver again.
 */
import { describe, expect, it, vi } from 'vitest'
import { lastCall, remember } from '../src/lastCall'

describe('remember', () => {
  it('computes once for the same arguments, and hands back the same answer', () => {
    const memo = lastCall<object>()
    const compute = vi.fn((_: string, __: number) => ({}))
    const first = remember(memo, compute, 'raw', 3)
    expect(remember(memo, compute, 'raw', 3)).toBe(first)
    expect(compute).toHaveBeenCalledTimes(1)
  })

  /** A replaced resolver keeps its editions' names, so every argument counts, not only the last. */
  it('computes again where any one argument changes', () => {
    const memo = lastCall<number>()
    const compute = vi.fn((_: object, n: number) => n)
    const before = {}
    const after = {}
    remember(memo, compute, before, 1)
    expect(remember(memo, compute, after, 1)).toBe(1)
    expect(remember(memo, compute, after, 2)).toBe(2)
    expect(compute.mock.calls).toEqual([
      [before, 1],
      [after, 1],
      [after, 2],
    ])
  })

  /**
   * `regroup.ts`'s `breaksFor` answers a fresh `[]` for every volume nobody
   * has broken, so a list compared by identity would never be the same twice.
   */
  it('takes two lists holding the same items as the same argument', () => {
    const memo = lastCall<number>()
    const compute = vi.fn((list: number[]) => list.length)
    remember(memo, compute, [1, 2])
    remember(memo, compute, [1, 2])
    expect(compute).toHaveBeenCalledTimes(1)
    remember(memo, compute, [1, 3])
    remember(memo, compute, [1, 3, 4])
    remember(memo, compute, [1, 3])
    expect(compute).toHaveBeenCalledTimes(4)
  })

  /** One level only: two lists of equal positions are two different answers' inputs. */
  it("compares a list's items by identity", () => {
    const memo = lastCall<number>()
    const compute = vi.fn((list: object[]) => list.length)
    remember(memo, compute, [{ page: 0 }])
    remember(memo, compute, [{ page: 0 }])
    expect(compute).toHaveBeenCalledTimes(2)
  })

  it('tells a list from something only shaped like one', () => {
    const memo = lastCall<string>()
    const compute = vi.fn((value: unknown) => typeof value)
    remember(memo, compute, [])
    remember(memo, compute, { length: 0 })
    remember(memo, compute, [])
    expect(compute).toHaveBeenCalledTimes(3)
  })

  it('computes again for a different number of arguments', () => {
    const memo = lastCall<number>()
    const compute = vi.fn((...args: unknown[]) => args.length)
    remember(memo, compute, 'raw')
    expect(remember(memo, compute, 'raw', undefined)).toBe(2)
    expect(compute).toHaveBeenCalledTimes(2)
  })

  /** Kept by whether anything was remembered, not by the answer, which may itself be `undefined`. */
  it('remembers an answer of undefined', () => {
    const memo = lastCall<undefined>()
    const compute = vi.fn((_: string) => undefined)
    remember(memo, compute, 'raw')
    remember(memo, compute, 'raw')
    expect(compute).toHaveBeenCalledTimes(1)
  })
})
