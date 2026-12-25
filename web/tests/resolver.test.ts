import { beforeEach, describe, expect, it, vi } from 'vitest'
import { fakeResolver, whole } from './support/fixtures'

// `credits` is a table lookup keyed on the edition alone, unlike `chapterAt`'s
// `edition|index` key — a credits list belongs to the edition as a whole, not
// to one slot of it. Mirrors `fixtures.test.ts`'s `chapterAt` coverage: a
// present entry, and a key absent from the table (which covers both "this
// edition has no list" and "there is no such edition" — the fake does not
// distinguish them any more than the wasm binding does).
describe('Resolver.credits', () => {
  const fake = fakeResolver({ fan: whole(6) }, {}, {}, { fan: [3, 4] })

  it('answers the pages a table names for a present edition', () => {
    expect(fake.credits('fan')).toEqual([3, 4])
  })

  it('answers empty for an edition with no list, or none at all', () => {
    expect(fake.credits('no-such-edition')).toEqual([])
  })
})

// `resolver.ts` imports `taiyaku-wasm` **as a value** (`init`, `WasmSidecar`).
// This file mocks the module so `wasmResolver` runs for real against a fake
// `WasmSidecar`, and pins the conversion at the boundary —
// page/half/via/member/of/path crossing from a wasm-bindgen class into the
// plain `Position`/`Landed`/`Chapter` objects the rest of the reader
// consumes, plus the `free()` calls that keep the wasm side from leaking.
//
// `node`, not `jsdom`: nothing here touches the DOM, and `resolver.ts` is
// already written to be importable without one (its own doc: "no WASM, no
// async init, no CI toolchain" is what the `Resolver` interface exists to
// let `reading.ts`/`pairing.ts` avoid — this file exercises the WASM-backed
// implementation of that interface itself).
//
// `vi.mock`'s factory is hoisted above every import in this file, including
// the plain `const` declarations that would otherwise back it — referencing
// those directly throws "Cannot access before initialization". `vi.hoisted`
// runs its own callback during that same hoisting pass, before the mock
// factory needs the result, which is what makes `hoisted.init`/`hoisted.fromJson`
// safe to close over below.
const hoisted = vi.hoisted(() => ({
  init: vi.fn(async () => {}),
  fromJson: vi.fn(),
}))

vi.mock('taiyaku-wasm', () => ({
  default: hoisted.init,
  WasmSidecar: { fromJson: hoisted.fromJson },
}))

const { wasmResolver } = await import('../src/resolver')

interface FakeSidecar {
  editions: ReturnType<typeof vi.fn>
  slotCount: ReturnType<typeof vi.fn>
  slotAt: ReturnType<typeof vi.fn>
  indexOf: ReturnType<typeof vi.fn>
  resolveSlot: ReturnType<typeof vi.fn>
  chapterAt: ReturnType<typeof vi.fn>
  memberPage: ReturnType<typeof vi.fn>
  memberPath: ReturnType<typeof vi.fn>
  credits: ReturnType<typeof vi.fn>
  free: ReturnType<typeof vi.fn>
}

/**
 * A fake `WasmSidecar`. Every method starts stubbed to a harmless default so
 * a test that only cares about one corner of the interface does not have to
 * name the rest — only the overrides it actually exercises.
 */
function fakeSidecar(overrides: Partial<FakeSidecar> = {}): FakeSidecar {
  return {
    editions: vi.fn(() => []),
    slotCount: vi.fn(() => undefined),
    slotAt: vi.fn(() => undefined),
    indexOf: vi.fn(() => undefined),
    resolveSlot: vi.fn(() => undefined),
    chapterAt: vi.fn(() => undefined),
    memberPage: vi.fn(() => undefined),
    memberPath: vi.fn(() => undefined),
    credits: vi.fn(() => new Uint32Array()),
    free: vi.fn(),
    ...overrides,
  }
}

// Each mirrors one of `taiyaku_wasm.d.ts`'s `WasmPosition`/`WasmSlot`/
// `WasmChapter` handles closely enough to exercise the real read-then-free
// shape in `resolver.ts`: a `free()` spy, so a test can assert the wasm-side
// handle was actually released rather than merely that a value came back.
const fakePosition = (page: number, half?: string) => ({
  page,
  half,
  free: vi.fn(),
})
const fakeSlot = (page: number, half: string | undefined, via: string) => ({
  page,
  half,
  via,
  free: vi.fn(),
})
const fakeChapter = (member: number, of: number, path: string) => ({
  member,
  of,
  path,
  free: vi.fn(),
})
// Unlike the three above, built the way `taiyaku_wasm.js` builds a `WasmAt`:
// `__wbg_ptr` is its one own property, and the fields and `free` are on the
// prototype. So a copy of the handle's own properties carries the pointer,
// not the page, as it would in the browser, and a read after `free` throws.
const fakeAt = (sha256: string, nth: number, page: number, half?: string) => {
  class Handle {
    __wbg_ptr = 1
    get sha256() {
      return this.live(sha256)
    }
    get nth() {
      return this.live(nth)
    }
    get page() {
      return this.live(page)
    }
    get half() {
      return this.live(half)
    }
    free() {
      this.__wbg_ptr = 0
    }
    live<T>(value: T): T {
      if (this.__wbg_ptr === 0) throw new Error('read after free')
      return value
    }
  }
  vi.spyOn(Handle.prototype, 'free')
  return new Handle()
}

/**
 * A fake `WasmSidecar` whose `slotCount`, `slotAt` and `indexOf` answer from
 * one slot list per edition, as the binding's three do: `slotAt` hands out a
 * handle to free, and `indexOf` is the binding's own scan, refusing a half
 * that is neither `L` nor `R`.
 */
function tabledSidecar(
  editions: Record<string, [page: number, half?: 'L' | 'R'][]>,
) {
  const handles: ReturnType<typeof fakePosition>[] = []
  const sc = fakeSidecar({
    slotCount: vi.fn((edition: string) => editions[edition]?.length),
    slotAt: vi.fn((edition: string, index: number) => {
      const slot = editions[edition]?.[index]
      if (slot === undefined) return undefined
      const handle = fakePosition(slot[0], slot[1])
      handles.push(handle)
      return handle
    }),
    indexOf: vi.fn(scan),
  })
  /** The binding's `index_of`: the first slot equal in page and half. */
  function scan(edition: string, page: number, half?: string) {
    if (half != null && half !== 'L' && half !== 'R') {
      throw new Error(`\`${half}\` is not a half; use \`L\`, \`R\`, or nothing`)
    }
    const found = editions[edition]?.findIndex(
      (slot) => slot[0] === page && slot[1] === (half ?? undefined),
    )
    return found === undefined || found < 0 ? undefined : found
  }
  return { sc, handles, scan }
}

/** Two whole pages, a spread read right to left, and a last whole page. */
const WITH_A_SPREAD: [page: number, half?: 'L' | 'R'][] = [
  [0],
  [1],
  [2, 'R'],
  [2, 'L'],
  [3],
]

beforeEach(() => {
  hoisted.init.mockClear()
  hoisted.fromJson.mockReset()
})

describe('wasmResolver', () => {
  it('parses the given json through WasmSidecar.fromJson', async () => {
    hoisted.fromJson.mockReturnValue(fakeSidecar())
    await wasmResolver('{"editions":{}}')
    expect(hoisted.fromJson).toHaveBeenCalledExactlyOnceWith('{"editions":{}}')
  })

  // The property `ensureWasmInit`/`once` exist for: two calls both go
  // through the shared memo, so wasm-bindgen's module `init()` runs exactly
  // once. A regression that called the raw `init` directly instead of the
  // memoised `ensureWasmInit` would still pass every other test in this file
  // — each of them only ever calls `wasmResolver` once — so this is the one
  // test that would catch it.
  //
  // `ensureWasmInit`'s memo is a module-level singleton, set the first time
  // any test in this file calls `wasmResolver` — by this point in the suite
  // that has already happened, so a fresh module instance is what lets this
  // test observe `init` from zero calls rather than inheriting another
  // test's already-settled promise. `vi.mock`'s registration survives
  // `resetModules` (it is not part of the module cache), so the re-import
  // still resolves `taiyaku-wasm` to the same `hoisted` fakes.
  it('runs the wasm module init exactly once across two calls', async () => {
    hoisted.fromJson.mockReturnValue(fakeSidecar())
    vi.resetModules()
    const fresh = await import('../src/resolver')
    await fresh.wasmResolver('{}')
    await fresh.wasmResolver('{}')
    expect(hoisted.init).toHaveBeenCalledTimes(1)
  })

  // The warm-up the reader starts beside the sidecar read (`startup.ts`'s
  // `warmWasm`) is the memo `wasmResolver` awaits, not one of its own: a
  // second `once(init)` would run `init` a second time here, and race the
  // first the way two bare calls do where the two overlap.
  it('warms the module through the memo wasmResolver awaits', async () => {
    hoisted.fromJson.mockReturnValue(fakeSidecar())
    vi.resetModules()
    const fresh = await import('../src/resolver')
    await fresh.ensureWasmInit()
    await fresh.wasmResolver('{}')
    expect(hoisted.init).toHaveBeenCalledTimes(1)
  })

  // "only the module initialisation is shared, not the parse" — each call
  // gets its own `WasmSidecar`, read from whichever fake `fromJson` was
  // told to return for that call.
  it('parses a fresh WasmSidecar per call, keyed by its own json', async () => {
    const first = fakeSidecar({ editions: vi.fn(() => ['en-mono']) })
    const second = fakeSidecar({ editions: vi.fn(() => ['ja-raw']) })
    hoisted.fromJson.mockReturnValueOnce(first).mockReturnValueOnce(second)

    const a = await wasmResolver('{"a":1}')
    const b = await wasmResolver('{"b":2}')

    expect(hoisted.fromJson).toHaveBeenNthCalledWith(1, '{"a":1}')
    expect(hoisted.fromJson).toHaveBeenNthCalledWith(2, '{"b":2}')
    expect(a.editions()).toEqual(['en-mono'])
    expect(b.editions()).toEqual(['ja-raw'])
  })

  describe('editions', () => {
    it('copies the wasm array rather than handing back its own reference', async () => {
      const wasmEditions = ['en-mono', 'ja-raw']
      hoisted.fromJson.mockReturnValue(
        fakeSidecar({ editions: vi.fn(() => wasmEditions) }),
      )
      const resolver = await wasmResolver('{}')
      const result = resolver.editions()
      expect(result).toEqual(wasmEditions)
      expect(result).not.toBe(wasmEditions)
    })
  })

  describe('slotCount', () => {
    it('passes the count straight through for a known edition', async () => {
      hoisted.fromJson.mockReturnValue(
        fakeSidecar({
          slotCount: vi.fn((edition: string) =>
            edition === 'en-mono' ? 187 : undefined,
          ),
        }),
      )
      const resolver = await wasmResolver('{}')
      expect(resolver.slotCount('en-mono')).toBe(187)
    })

    it('is undefined for an edition the sidecar does not know', async () => {
      hoisted.fromJson.mockReturnValue(fakeSidecar())
      const resolver = await wasmResolver('{}')
      expect(resolver.slotCount('missing')).toBeUndefined()
    })
  })

  describe('slotAt', () => {
    it('is undefined, with nothing to free, when the sidecar has no such slot', async () => {
      const sc = fakeSidecar()
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')
      expect(resolver.slotAt('en-mono', 999)).toBeUndefined()
    })

    // The conversion itself: a `WasmPosition` handle's `page`/`half` read
    // into a plain object, and the handle freed before the plain object is
    // handed back — a caller holding the `Position` must never be able to
    // reach into wasm memory through it.
    it('reads page and half into a plain Position and frees the handle', async () => {
      const { sc, handles } = tabledSidecar({ 'en-mono': WITH_A_SPREAD })
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')
      const position = resolver.slotAt('en-mono', 2)
      expect(position).toEqual({ page: 2, half: 'R' })
      expect(handles.length).toBeGreaterThan(0)
      for (const handle of handles) {
        expect(handle.free).toHaveBeenCalledTimes(1)
      }
    })

    it('carries an undefined half through for a whole page, not a spread half', async () => {
      const { sc } = tabledSidecar({ 'en-mono': WITH_A_SPREAD })
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')
      expect(resolver.slotAt('en-mono', 4)).toEqual({
        page: 3,
        half: undefined,
      })
    })

    it('is undefined past the last slot and before the first', async () => {
      const { sc } = tabledSidecar({ 'en-mono': WITH_A_SPREAD })
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')
      expect(resolver.slotAt('en-mono', 5)).toBeUndefined()
      expect(resolver.slotAt('en-mono', -1)).toBeUndefined()
    })

    it('answers a Position of the caller’s own on every call', async () => {
      const { sc } = tabledSidecar({ 'en-mono': WITH_A_SPREAD })
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')
      const first = resolver.slotAt('en-mono', 2)
      // Changed by its holder, as nothing forbids: the next answer must not
      // carry the change.
      if (first) first.page = 99
      expect(resolver.slotAt('en-mono', 2)).toEqual({ page: 2, half: 'R' })
    })
  })

  // Every `slotCount`, `slotAt` and `indexOf` of the real binding derives the
  // edition's whole slot table again, so what is pinned here is how many times
  // the binding is asked at all.
  describe('the slot table', () => {
    const everySlot = (
      resolver: Awaited<ReturnType<typeof wasmResolver>>,
      edition: string,
    ) =>
      Array.from({ length: resolver.slotCount(edition) ?? 0 }, (_, index) =>
        resolver.slotAt(edition, index),
      )

    it('reads each edition through the binding once, across a flip away and back', async () => {
      const { sc } = tabledSidecar({
        'ja-raw': WITH_A_SPREAD,
        'en-mono': [[0], [1], [2]],
      })
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')

      const first = everySlot(resolver, 'ja-raw')
      everySlot(resolver, 'en-mono')
      const back = everySlot(resolver, 'ja-raw')

      expect(back).toEqual(first)
      expect(back).toEqual([
        { page: 0, half: undefined },
        { page: 1, half: undefined },
        { page: 2, half: 'R' },
        { page: 2, half: 'L' },
        { page: 3, half: undefined },
      ])
      // One `slotAt` per slot of each edition and one `slotCount` per
      // edition, however often the reader goes back to either.
      expect(sc.slotAt).toHaveBeenCalledTimes(5 + 3)
      expect(sc.slotCount).toHaveBeenCalledTimes(2)
    })

    it('answers indexOf from the table too, without asking the binding', async () => {
      const { sc } = tabledSidecar({ 'ja-raw': WITH_A_SPREAD })
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')
      everySlot(resolver, 'ja-raw')
      expect(resolver.indexOf('ja-raw', { page: 2, half: 'L' })).toBe(3)
      expect(resolver.indexOf('ja-raw', { page: 3 })).toBe(4)
      expect(sc.indexOf).not.toHaveBeenCalled()
      expect(sc.slotAt).toHaveBeenCalledTimes(5)
    })

    // The binding takes an index and a page as `u32`, and a number crossing
    // into wasm as one is truncated toward zero, `NaN` to 0. The table is
    // asked through the same conversion, so no number gets a different answer.
    it('converts an index and a page as the binding’s u32 parameters do', async () => {
      const { sc } = tabledSidecar({ 'ja-raw': WITH_A_SPREAD })
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')
      expect(resolver.slotAt('ja-raw', 2.7)).toEqual({ page: 2, half: 'R' })
      expect(resolver.slotAt('ja-raw', Number.NaN)).toEqual({
        page: 0,
        half: undefined,
      })
      expect(resolver.indexOf('ja-raw', { page: 2.7, half: 'L' })).toBe(3)
    })

    it('keeps a table per resolver, so a replaced resolver reads its own', async () => {
      const before = tabledSidecar({ 'ja-raw': [[0], [1]] })
      const after = tabledSidecar({ 'ja-raw': [[0], [1], [2]] })
      hoisted.fromJson
        .mockReturnValueOnce(before.sc)
        .mockReturnValueOnce(after.sc)
      const old = await wasmResolver('{"before":1}')
      expect(old.slotCount('ja-raw')).toBe(2)
      const corrected = await wasmResolver('{"after":1}')
      expect(corrected.slotCount('ja-raw')).toBe(3)
      expect(corrected.slotAt('ja-raw', 2)).toEqual({
        page: 2,
        half: undefined,
      })
    })
  })

  describe('indexOf', () => {
    // Against the fake binding's own scan, for every slot and for positions
    // no slot holds: the table must answer exactly as the scan does.
    it('answers as the binding’s scan does, for every slot and for none', async () => {
      const { sc, scan } = tabledSidecar({ 'ja-raw': WITH_A_SPREAD })
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')
      const asked: { page: number; half?: 'L' | 'R' }[] = []
      for (let page = 0; page <= 4; page += 1) {
        asked.push({ page }, { page, half: 'L' }, { page, half: 'R' })
      }
      for (const at of asked) {
        expect(resolver.indexOf('ja-raw', at), JSON.stringify(at)).toBe(
          scan('ja-raw', at.page, at.half),
        )
      }
      expect(resolver.indexOf('ja-raw', { page: 2, half: 'R' })).toBe(2)
      expect(resolver.indexOf('ja-raw', { page: 2, half: 'L' })).toBe(3)
    })

    // A spread page is two slots, each with a half. The page alone names
    // neither, and a half on a whole page names nothing.
    it('is undefined for a spread page asked for without a half, and a whole page with one', async () => {
      const { sc } = tabledSidecar({ 'ja-raw': WITH_A_SPREAD })
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')
      expect(resolver.indexOf('ja-raw', { page: 2 })).toBeUndefined()
      expect(resolver.indexOf('ja-raw', { page: 1, half: 'L' })).toBeUndefined()
    })

    it('is undefined when the sidecar finds no such position', async () => {
      hoisted.fromJson.mockReturnValue(fakeSidecar())
      const resolver = await wasmResolver('{}')
      expect(resolver.indexOf('en-mono', { page: 0 })).toBeUndefined()
    })

    // `Resolver`'s own doc: a malformed half is a defect, not a gap, and the
    // binding says so by throwing. The table has no entry for it either, and
    // answering `undefined` from that would swallow the difference.
    it('leaves a half that is neither L nor R to the binding, which throws', async () => {
      const { sc } = tabledSidecar({ 'ja-raw': WITH_A_SPREAD })
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')
      expect(() =>
        resolver.indexOf('ja-raw', { page: 2, half: 'left' as 'L' }),
      ).toThrow('`left` is not a half')
      expect(sc.indexOf).toHaveBeenCalledExactlyOnceWith('ja-raw', 2, 'left')
    })
  })

  describe('resolve', () => {
    it('is undefined, with nothing to free, when there is no counterpart', async () => {
      hoisted.fromJson.mockReturnValue(fakeSidecar())
      const resolver = await wasmResolver('{}')
      expect(resolver.resolve('en-mono', 'ja-raw', { page: 0 })).toBeUndefined()
    })

    // Same read-then-free shape as `slotAt`, plus `via` — the field that
    // says which path the resolution walked, which `slotAt`'s `Position`
    // does not carry at all (see `Landed`'s own doc).
    it('reads page/half/via into a plain Landed and frees the handle', async () => {
      const r = fakeSlot(6, 'L', 'inverted')
      const resolveSlot = vi.fn(
        (from: string, to: string, page: number, half?: string) =>
          from === 'en-mono' && to === 'ja-raw' && page === 4 && half === 'R'
            ? r
            : undefined,
      )
      hoisted.fromJson.mockReturnValue(fakeSidecar({ resolveSlot }))
      const resolver = await wasmResolver('{}')
      const landed = resolver.resolve('en-mono', 'ja-raw', {
        page: 4,
        half: 'R',
      })
      expect(landed).toEqual({ page: 6, half: 'L', via: 'inverted' })
      expect(r.free).toHaveBeenCalledTimes(1)
    })

    it('passes an undefined half through resolveSlot for a whole-page slot', async () => {
      const resolveSlot = vi.fn(() => fakeSlot(1, undefined, 'identity'))
      hoisted.fromJson.mockReturnValue(fakeSidecar({ resolveSlot }))
      const resolver = await wasmResolver('{}')
      resolver.resolve('en-mono', 'ja-raw', { page: 1 })
      expect(resolveSlot).toHaveBeenCalledExactlyOnceWith(
        'en-mono',
        'ja-raw',
        1,
        undefined,
      )
    })
  })

  describe('chapterAt', () => {
    it('is undefined, with nothing to free, past the last chapter', async () => {
      hoisted.fromJson.mockReturnValue(fakeSidecar())
      const resolver = await wasmResolver('{}')
      expect(resolver.chapterAt('en-mono', 999)).toBeUndefined()
    })

    it('reads member/of/path into a plain Chapter and frees the handle', async () => {
      const c = fakeChapter(2, 5, 'v01/c03.zip')
      const chapterAt = vi.fn((edition: string, index: number) =>
        edition === 'en-mono' && index === 40 ? c : undefined,
      )
      hoisted.fromJson.mockReturnValue(fakeSidecar({ chapterAt }))
      const resolver = await wasmResolver('{}')
      const chapter = resolver.chapterAt('en-mono', 40)
      expect(chapter).toEqual({ member: 2, of: 5, path: 'v01/c03.zip' })
      expect(c.free).toHaveBeenCalledTimes(1)
    })
  })

  describe('memberPage', () => {
    it('is undefined, with nothing to free, where the sidecar has no page', async () => {
      hoisted.fromJson.mockReturnValue(fakeSidecar())
      const resolver = await wasmResolver('{}')
      expect(resolver.memberPage('en-mono', 999)).toBeUndefined()
    })

    // The wasm hands `half` over in the wire's spelling, so the `At` goes
    // onto the wire as read: a conversion to `Position`'s `L`/`R` here would
    // send a half the server does not read.
    it('reads the four fields into a plain At and frees the handle', async () => {
      const a = fakeAt('d1', 1, 6, 'right')
      const memberPage = vi.fn((edition: string, index: number) =>
        edition === 'en-mono' && index === 9 ? a : undefined,
      )
      hoisted.fromJson.mockReturnValue(fakeSidecar({ memberPage }))
      const resolver = await wasmResolver('{}')
      const at = resolver.memberPage('en-mono', 9)
      expect(at).toEqual({ sha256: 'd1', nth: 1, page: 6, half: 'right' })
      expect(JSON.stringify(at)).toBe(
        '{"sha256":"d1","nth":1,"page":6,"half":"right"}',
      )
      expect(a.free).toHaveBeenCalledTimes(1)
    })

    it('carries no half for a whole page', async () => {
      const a = fakeAt('d1', 0, 2, undefined)
      hoisted.fromJson.mockReturnValue(
        fakeSidecar({ memberPage: vi.fn(() => a) }),
      )
      const resolver = await wasmResolver('{}')
      expect(JSON.stringify(resolver.memberPage('en-mono', 2))).toBe(
        '{"sha256":"d1","nth":0,"page":2}',
      )
    })
  })

  describe('memberPath', () => {
    it('forwards edition and index to WasmSidecar.memberPath', async () => {
      const memberPath = vi.fn((edition: string, index: number) =>
        edition === 'en-mono' && index === 9 ? 'v01/c01.pdf' : undefined,
      )
      hoisted.fromJson.mockReturnValue(fakeSidecar({ memberPath }))
      const resolver = await wasmResolver('{}')
      expect(resolver.memberPath).toBeDefined()
      if (!resolver.memberPath) return
      expect(resolver.memberPath('en-mono', 9)).toBe('v01/c01.pdf')
      expect(memberPath).toHaveBeenCalledExactlyOnceWith('en-mono', 9)
    })

    it('is undefined where the sidecar has no path for the slot', async () => {
      const memberPath = vi.fn(() => undefined)
      hoisted.fromJson.mockReturnValue(fakeSidecar({ memberPath }))
      const resolver = await wasmResolver('{}')
      expect(resolver.memberPath).toBeDefined()
      if (!resolver.memberPath) return
      expect(resolver.memberPath('en-mono', 999)).toBeUndefined()
      expect(memberPath).toHaveBeenCalledExactlyOnceWith('en-mono', 999)
    })
  })

  describe('credits', () => {
    // The sidecar hands back a `Uint32Array` (`taiyaku_wasm.d.ts`); the
    // reader-facing `Resolver` interface promises `number[]`. `Array.from`
    // is the conversion — pinned by checking the result is a real `Array`,
    // not merely by checking its contents, since a typed array and a plain
    // array can compare equal element-by-element while still being the
    // wrong thing to hand a caller expecting `Array.prototype` methods.
    it('converts the wasm Uint32Array into a plain number array', async () => {
      hoisted.fromJson.mockReturnValue(
        fakeSidecar({ credits: vi.fn(() => new Uint32Array([2, 5, 9])) }),
      )
      const resolver = await wasmResolver('{}')
      const result = resolver.credits('en-mono')
      expect(result).toEqual([2, 5, 9])
      expect(Array.isArray(result)).toBe(true)
    })
  })

  describe('dispose', () => {
    it('frees the underlying WasmSidecar', async () => {
      const sc = fakeSidecar()
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')
      resolver.dispose?.()
      expect(sc.free).toHaveBeenCalledTimes(1)
    })

    // A freed binding throws when asked. A table outliving it would answer
    // instead, and a caller still holding a disposed resolver would go on
    // reading a sidecar that has been replaced.
    it('drops the slot tables, so a later call reaches the binding again', async () => {
      const { sc } = tabledSidecar({ 'ja-raw': WITH_A_SPREAD })
      hoisted.fromJson.mockReturnValue(sc)
      const resolver = await wasmResolver('{}')
      resolver.slotCount('ja-raw')
      resolver.dispose?.()
      for (const method of [sc.slotCount, sc.slotAt, sc.indexOf]) {
        method.mockImplementation(() => {
          throw new Error('null pointer passed to rust')
        })
      }
      expect(() => resolver.slotCount('ja-raw')).toThrow('null pointer')
      expect(() => resolver.slotAt('ja-raw', 0)).toThrow('null pointer')
      expect(() => resolver.indexOf('ja-raw', { page: 0 })).toThrow(
        'null pointer',
      )
    })
  })
})
