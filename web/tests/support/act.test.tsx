import { act, useState } from 'react'
import { afterEach, describe, expect, it } from 'vitest'
import { withoutAct } from './act'
import { mount } from './mount'

describe('withoutAct', () => {
  const initial = globalThis.IS_REACT_ACT_ENVIRONMENT

  afterEach(() => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = initial
  })

  it('sets IS_REACT_ACT_ENVIRONMENT to false during run and restores the previous value (true or false) after returning', async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true
    let insideTrue: boolean | undefined
    await withoutAct(() => {
      insideTrue = globalThis.IS_REACT_ACT_ENVIRONMENT
    })
    expect(insideTrue).toBe(false)
    expect(globalThis.IS_REACT_ACT_ENVIRONMENT).toBe(true)

    globalThis.IS_REACT_ACT_ENVIRONMENT = false
    let insideFalse: boolean | undefined
    await withoutAct(() => {
      insideFalse = globalThis.IS_REACT_ACT_ENVIRONMENT
    })
    expect(insideFalse).toBe(false)
    expect(globalThis.IS_REACT_ACT_ENVIRONMENT).toBe(false)
  })

  it('restores IS_REACT_ACT_ENVIRONMENT when run throws synchronously or rejects asynchronously', async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true
    await expect(
      withoutAct(() => {
        expect(globalThis.IS_REACT_ACT_ENVIRONMENT).toBe(false)
        throw new Error('sync failure')
      }),
    ).rejects.toThrow('sync failure')
    expect(globalThis.IS_REACT_ACT_ENVIRONMENT).toBe(true)

    globalThis.IS_REACT_ACT_ENVIRONMENT = false
    await expect(
      withoutAct(async () => {
        expect(globalThis.IS_REACT_ACT_ENVIRONMENT).toBe(false)
        await Promise.resolve()
        throw new Error('async failure')
      }),
    ).rejects.toThrow('async failure')
    expect(globalThis.IS_REACT_ACT_ENVIRONMENT).toBe(false)
  })

  it('preserves false across nested withoutAct calls until the outermost call finishes', async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true
    let insideInner: boolean | undefined
    let afterInner: boolean | undefined

    await withoutAct(async () => {
      expect(globalThis.IS_REACT_ACT_ENVIRONMENT).toBe(false)
      await withoutAct(async () => {
        insideInner = globalThis.IS_REACT_ACT_ENVIRONMENT
      })
      afterInner = globalThis.IS_REACT_ACT_ENVIRONMENT
    })

    expect(insideInner).toBe(false)
    expect(afterInner).toBe(false)
    expect(globalThis.IS_REACT_ACT_ENVIRONMENT).toBe(true)
  })

  it('returns the resolved value from run', async () => {
    await expect(withoutAct(() => 42)).resolves.toBe(42)
    await expect(withoutAct(async () => ({ ok: true }))).resolves.toEqual({
      ok: true,
    })
  })
})

// `browser-setup.ts` waits until such a test seems over (O1019).
describe.each([
  ['once', [1400]],
  ['that goes on to another', [1200, 150, 700]],
] as const)(
  'the tests after one stopped at its time limit inside act, %s',
  (_, waits) => {
    let press = () => {}
    function Count() {
      const [n, setN] = useState(0)
      press = () => setN((was) => was + 1)
      return <p>{n}</p>
    }
    const wait = (ms: number) =>
      new Promise<void>((resolve) => setTimeout(resolve, ms))

    // It waits in an `act`, then out of one, then in another. The first lasts
    // longer than the quiet that `browser-setup.ts` waits for.
    it.fails('is stopped there, as it is meant to be', async () => {
      for (const [i, ms] of waits.entries()) {
        await (i % 2 === 0 ? act(() => wait(ms)) : wait(ms))
      }
    }, 50)

    // A test draws only where those before it left React's count of open
    // `act` calls as they found it. The first two end before the stopped
    // test's second `act` would, and the third starts after it.
    it.each([
      ['first', 0, 500],
      ['second', 0, 100],
      ['third', 500, 10],
    ])('draw what they set: the %s', async (_, before, inside) => {
      const host = mount(<Count />)
      await wait(before)
      await act(async () => {
        press()
        await wait(inside)
      })
      expect(host.textContent).toBe('1')
    })
  },
)
