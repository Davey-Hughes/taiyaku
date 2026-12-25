// biome-ignore-all lint/suspicious/noTsIgnore: `@ts-expect-error` would fail
// wherever the package is built. `src/resolver.ts` says more, at its own import.
// @ts-ignore
import { WasmSidecar } from 'taiyaku-wasm'
import { describe, expect, it } from 'vitest'
import { ensureWasmInit, wasmResolver } from '../src/resolver'

/**
 * `wasmResolver`'s slot tables against the compiled binding they are read
 * from. `resolver.test.ts` counts the calls, over a fake one: CI's web job
 * has no wasm package, so only this file asks the real one.
 */

/** Three shapes: no spreads, spreads at both ends, and nothing but spreads. */
const editions = {
  plain: { label: 'P', members: [{ path: 'p.cbz', sha256: '00', pages: 12 }] },
  joined: {
    label: 'J',
    members: [
      { path: 'j1.cbz', sha256: '01', pages: 5 },
      { path: 'j2.cbz', sha256: '02', pages: 6 },
    ],
    spreads: [0, 4, 5, 10],
  },
  spreads: {
    label: 'S',
    members: [{ path: 's.cbz', sha256: '03', pages: 3 }],
    spreads: [0, 1, 2],
  },
}

const sidecar = (reading: 'rtl' | 'ltr') =>
  JSON.stringify({
    taiyaku: 1,
    work: { title: 'T', reading },
    editions,
    hub: 'plain',
    alignments: [],
  })

describe.each(['rtl', 'ltr'] as const)('a sidecar read %s', (reading) => {
  it('answers slotCount, slotAt and indexOf as the binding does', async () => {
    await ensureWasmInit()
    const binding = WasmSidecar.fromJson(sidecar(reading))
    const resolver = await wasmResolver(sidecar(reading))
    // Numbers no slot has, and ones a `u32` parameter converts.
    const numbers = [-1, 0.5, 2.7, Number.NaN, Infinity, 2 ** 32 + 1, 99]
    for (let n = 0; n < 20; n += 1) numbers.push(n)
    for (const edition of [...Object.keys(editions), 'absent']) {
      expect(resolver.slotCount(edition)).toBe(binding.slotCount(edition))
      for (const n of numbers) {
        const at = binding.slotAt(edition, n)
        expect(resolver.slotAt(edition, n), `${edition} slot ${n}`).toEqual(
          at && { page: at.page, half: at.half },
        )
        for (const half of [undefined, 'L', 'R'] as const) {
          expect(
            resolver.indexOf(edition, { page: n, half }),
            `${edition} page ${n} ${half}`,
          ).toBe(binding.indexOf(edition, n, half))
        }
      }
    }
    binding.free()
    resolver.dispose?.()
  })
})

it('throws as the binding does for a half that is none, and once freed', async () => {
  const resolver = await wasmResolver(sidecar('rtl'))
  expect(() =>
    resolver.indexOf('joined', { page: 0, half: 'left' as 'L' }),
  ).toThrow('`left` is not a half')
  expect(resolver.slotCount('joined')).toBe(15)
  resolver.dispose?.()
  expect(() => resolver.slotCount('joined')).toThrow()
  expect(() => resolver.slotAt('joined', 0)).toThrow()
  expect(() => resolver.indexOf('joined', { page: 0 })).toThrow()
})
