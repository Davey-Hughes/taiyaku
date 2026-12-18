import { afterEach, describe, expect, it } from 'vitest'
import { withoutAct } from './act'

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
