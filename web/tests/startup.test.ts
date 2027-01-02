/**
 * `openWork`, and the two things about a load that only a port seam can see:
 * when each of the four reads is sent and what the open waits for, and which
 * of them is allowed to fail.
 *
 * Both are pinned here rather than through `App.tsx`, which a test can mount
 * only with `resolver.ts` mocked. The resolver arrives here as `ports.resolve`,
 * which is what lets `fakeResolver` stand in for the wasm one.
 */
import { afterEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { deferred } from './support/async'
import { bSlots, fakeResolver, whole } from './support/fixtures'
import {
  type FetchedNotes,
  type FetchedSidecar,
  Unauthenticated,
  WorkMissing,
  WorkNotFound,
} from '../src/api'
import type { VolumeHandoff } from '../src/reading'
import { forgetDirectionSaves, saveDirection } from '../src/readingDirection'
import type { Resolver } from '../src/resolver'
import {
  allSlots,
  type EditionKind,
  openWork,
  type StartupPorts,
} from '../src/startup'

const resolver = fakeResolver({ a: whole(8), b: bSlots }, {})

const sidecar = (over: object = {}) =>
  JSON.stringify({
    work: { reading: 'rtl' },
    editions: { a: {}, b: {} },
    hub: 'a',
    alignments: [{ from: 'a', to: 'b', quality: { verdict: 'sound' } }],
    ...over,
  })

/** Every read recorded as it is made, so what was sent when is assertable. */
function scripted(over: Partial<StartupPorts> = {}) {
  const calls: string[] = []
  const ports: StartupPorts = {
    sidecar: async () => {
      calls.push('sidecar')
      return { json: sidecar(), etag: '"v1"' }
    },
    warmWasm: async () => {
      calls.push('warmWasm')
    },
    resolve: async () => {
      calls.push('resolve')
      return resolver
    },
    progress: async () => {
      calls.push('progress')
      return { positions: [] }
    },
    notes: async () => {
      calls.push('notes')
      return { doc: { work: 'gotoubun', notes: [] }, etag: '"n1"' }
    },
    ...over,
  }
  // The overrides above bypass the recording wrappers, so anything a test
  // replaces records itself.
  return { calls, ports }
}

describe('openWork', () => {
  it('opens the work at the slug it was given', async () => {
    const { ports } = scripted()
    const opened = await openWork(ports, 'gotoubun')
    expect(opened.session.work).toBe('gotoubun')
    expect(opened.session.resolver).toBe(resolver)
    expect(opened.session.reading).toBe('rtl')
    expect(opened.session.editions).toEqual(['a', 'b'])
    expect(opened.session.alignments).toHaveLength(1)
    expect(opened.etag).toBe('"v1"')
  })

  it('reads the sidecar for the slug it was given, not the first work listed', async () => {
    const sidecarFn = vi.fn(async () => ({ json: sidecar(), etag: '"v1"' }))
    const progressFn = vi.fn(async () => ({ positions: [] }))
    const notesFn = vi.fn(async () => ({
      doc: { work: 'gotoubun-v03', notes: [] },
      etag: '"n1"',
    }))
    const ports: StartupPorts = {
      sidecar: sidecarFn,
      resolve: async () => resolver,
      progress: progressFn,
      notes: notesFn,
    }
    await openWork(ports, 'gotoubun-v03')
    expect(sidecarFn).toHaveBeenCalledWith('gotoubun-v03')
    expect(progressFn).toHaveBeenCalledWith('gotoubun-v03')
    expect(notesFn).toHaveBeenCalledWith('gotoubun-v03')
  })

  it('starts at slot 0 of the hub with nothing recorded', async () => {
    const { ports } = scripted()
    const opened = await openWork(ports, 'gotoubun')
    expect(opened.session.state).toEqual({
      authority: 'a',
      slot: 0,
      viewing: 'a',
    })
    expect(opened.positions).toEqual([])
    expect(opened.cleared).toBeUndefined()
    expect(opened.progress).toBeUndefined()
  })

  it('forwards cleared from the progress read onto opened', async () => {
    const { ports } = scripted({
      progress: async () => ({ positions: [], cleared: 'c1' }),
    })
    const opened = await openWork(ports, 'gotoubun')
    expect(opened.positions).toEqual([])
    expect(opened.cleared).toBe('c1')
    expect(opened.progress).toBeUndefined()
  })

  it('restores a stored position and exposes all positions with progress as the newest', async () => {
    const positions = [
      {
        edition: 'b',
        slot: 4,
        updated: '2026-12-16 09:00:00',
        save: 's2',
      },
      {
        edition: 'a',
        slot: 2,
        updated: '2026-12-15 20:30:00',
        save: 's1',
      },
    ]
    const { ports } = scripted({
      progress: async () => ({ positions }),
    })
    const opened = await openWork(ports, 'gotoubun')
    expect(opened.session.state).toEqual({
      authority: 'b',
      slot: 4,
      viewing: 'b',
    })
    expect(opened.positions).toStrictEqual(positions)
    expect(opened.progress).toStrictEqual(positions[0])
  })

  it('opens at the carried ending and seeds previous from the restored authority', async () => {
    const { ports } = scripted({
      sidecar: async () => ({
        json: sidecar({
          editions: { en: {}, jp: {} },
          hub: 'en',
          alignments: [],
        }),
      }),
      resolve: async () => fakeResolver({ en: whole(20), jp: whole(16) }, {}),
      progress: async () => ({
        positions: [
          { edition: 'en', slot: 12, updated: '2026-12-16 09:00:00' },
        ],
      }),
    })
    const { session } = await openWork(ports, 'gotoubun', {
      carriedEdition: 'jp',
      landAtEnd: true,
    })
    expect(session.state).toEqual({ authority: 'jp', slot: 15, viewing: 'jp' })
    expect(session.previous).toBe('en')
  })

  it('waits to hear what kind the asked edition is, place or no place', async () => {
    const { ports } = scripted({
      progress: async () => ({
        positions: [{ edition: 'a', slot: 5, updated: '2026-12-16 09:00:00' }],
      }),
    })
    const kind = deferred<EditionKind>()
    const editionKind = vi.fn(() => kind.promise)
    const settled = vi.fn()
    const opening = openWork(
      ports,
      'gotoubun',
      { startEdition: 'b' },
      editionKind,
    )
    void opening.then(settled)
    await new Promise((resolve) => setTimeout(resolve, 0))
    expect(settled).not.toHaveBeenCalled()
    expect(editionKind.mock.calls).toEqual([['b']])

    kind.resolve('pages')
    const opened = await opening
    expect(opened.session.state).toEqual({
      authority: 'b',
      slot: 0,
      viewing: 'b',
    })
    expect(opened.askedKind).toBe('pages')
  })

  it('cannot tell the asked edition’s kind with no one to ask', async () => {
    const { ports } = scripted()
    const opened = await openWork(ports, 'gotoubun', { startEdition: 'b' })
    expect(opened.askedKind).toBe('unknown')
  })

  it.each([
    ['none', undefined],
    ['one it does not hold', { startEdition: 'gone' }],
  ])(
    'does not ask where no edition is named, or the work does not hold it: %s',
    async (_, handoff) => {
      const { ports } = scripted({
        progress: async () => ({
          positions: [
            { edition: 'a', slot: 5, updated: '2026-12-16 09:00:00' },
          ],
        }),
      })
      const editionKind = vi.fn(() => deferred<EditionKind>().promise)
      const opened = await openWork(ports, 'gotoubun', handoff, editionKind)
      expect(opened.session.state).toEqual({
        authority: 'a',
        slot: 5,
        viewing: 'a',
      })
      expect(editionKind).not.toHaveBeenCalled()
      expect(opened).not.toHaveProperty('askedKind')
    },
  )

  describe('the place an asked edition opens at', () => {
    const at = (edition: string, slot: number) => ({
      edition,
      slot,
      updated: `2026-12-16 09:00:0${slot}`,
      save: `s-${edition}-${slot}`,
    })
    const openAt = (
      positions: ReturnType<typeof at>[],
      handoff: VolumeHandoff,
      kind: EditionKind = 'pages',
    ) =>
      openWork(
        scripted({ progress: async () => ({ positions }) }).ports,
        'gotoubun',
        handoff,
        async () => kind,
      )

    it('opens the asked edition at its own place, behind a newer one elsewhere', async () => {
      const positions = [at('a', 5), at('b', 4)]
      const opened = await openAt(positions, { startEdition: 'b' })
      expect(opened.session.state).toEqual({
        authority: 'b',
        slot: 4,
        viewing: 'b',
      })
      expect(opened.resumeAt).toBe(1)
      expect(opened.progress).toStrictEqual(positions[0])
    })

    it('opens the asked edition at its start where it has no place', async () => {
      const opened = await openAt([at('a', 5)], { startEdition: 'b' })
      expect(opened.session.state).toEqual({
        authority: 'b',
        slot: 0,
        viewing: 'b',
      })
      expect(opened.resumeAt).toBe(-1)
    })

    it('resumes the newest place when the work does not hold the asked edition', async () => {
      const opened = await openAt([at('a', 5), at('gone', 3)], {
        startEdition: 'gone',
      })
      expect(opened.session.state).toEqual({
        authority: 'a',
        slot: 5,
        viewing: 'a',
      })
      expect(opened.resumeAt).toBe(0)
    })

    it('opens at the page named, not at the asked edition’s place', async () => {
      const opened = await openAt([at('a', 5), at('b', 2)], {
        startEdition: 'b',
        startPage: 4,
      })
      expect(opened.session.state).toEqual({
        authority: 'b',
        slot: 5,
        viewing: 'b',
      })
      expect(opened.resumeAt).toBe(1)
    })

    it('sets aside the asked edition’s place where its kind is not known', async () => {
      const opened = await openAt(
        [at('b', 4)],
        { startEdition: 'b' },
        'unknown',
      )
      expect(opened.session.state).toEqual({
        authority: 'b',
        slot: 0,
        viewing: 'b',
      })
      expect(opened.resumeAt).toBe(-1)
    })

    it('sets it aside at a page named too', async () => {
      const opened = await openAt(
        [at('b', 5)],
        { startEdition: 'b', startPage: 4 },
        'unknown',
      )
      expect(opened.session.state).toEqual({
        authority: 'b',
        slot: 5,
        viewing: 'b',
      })
      expect(opened.resumeAt).toBe(-1)
    })
  })

  /**
   * Why the stored position is applied only once the resolver is built,
   * though the two are read at once: `restore` checks a stored slot against
   * the edition it names, so a slot that no longer exists is dropped rather
   * than trusted.
   */
  it('drops a stored slot the edition no longer has', async () => {
    const { ports } = scripted({
      progress: async () => ({
        positions: [
          { edition: 'b', slot: 400, updated: '2026-12-16 09:00:00' },
        ],
      }),
    })
    const { session } = await openWork(ports, 'gotoubun')
    expect(session.state).toEqual({ authority: 'b', slot: 0, viewing: 'b' })
  })

  /** Never the hub itself — see `initialPrevious`'s own doc for the no-op `Space` that costs. */
  it('seeds `previous` one step ahead of the authority, not at it', async () => {
    const { ports } = scripted()
    const { session } = await openWork(ports, 'gotoubun')
    expect(session.previous).toBe('b')
    expect(session.previous).not.toBe(session.state.authority)
  })

  /**
   * None of the four reads needs another's answer to be sent, so a load
   * costs the slowest of them rather than their sum. The sidecar is held
   * open, so every read recorded before it answers was sent alongside it.
   */
  it('sends the sidecar, wasm, progress and notes reads at once, before the sidecar answers', async () => {
    const held = deferred<FetchedSidecar>()
    const { calls, ports } = scripted({
      sidecar: () => {
        calls.push('sidecar')
        return held.promise
      },
    })
    const opening = openWork(ports, 'gotoubun')
    expect([...calls].sort()).toEqual([
      'notes',
      'progress',
      'sidecar',
      'warmWasm',
    ])
    held.resolve({ json: sidecar(), etag: '"v1"' })
    await opening
    expect(calls.at(-1)).toBe('resolve')
  })

  /**
   * The first page waits on the sidecar, the wasm module and the stored
   * position, and on nothing else: a notes read the network holds open costs
   * the reader their notes for as long as it is out, never their pages.
   */
  it('opens before the notes read answers, and hands the notes over when it does', async () => {
    const held = deferred<FetchedNotes>()
    const { ports } = scripted({ notes: () => held.promise })
    const opened = await openWork(ports, 'gotoubun')
    expect(opened.session.work).toBe('gotoubun')
    expect(opened.etag).toBe('"v1"')

    let answered = false
    const ready = opened.notesReady.then((read) => {
      answered = true
      return read
    })
    await Promise.resolve()
    expect(answered).toBe(false)

    held.resolve({ doc: { work: 'gotoubun', notes: [] }, etag: '"n3"' })
    expect(await ready).toEqual({
      notes: { work: 'gotoubun', notes: [] },
      notesEtag: '"n3"',
    })
  })

  /**
   * `resolver.ts`'s `wasmResolver` waits on the same warm-up, so this is
   * the open's own failure either way; awaited here as well, so that a
   * warm-up that fails while the sidecar is still out is the open's
   * rejection rather than an unhandled one.
   */
  it('rejects when the wasm module cannot load', async () => {
    const { ports } = scripted({
      warmWasm: async () => {
        throw new Error('wasm did not compile')
      },
    })
    await expect(openWork(ports, 'gotoubun')).rejects.toThrow(
      'wasm did not compile',
    )
  })

  /**
   * A work not in the library is told by the sidecar read's 404,
   * and a wasm module that failed to load says nothing of the kind, so the
   * 404 is the open's failure in whichever order the two arrive — for a
   * `WorkMissing` as for a `WorkNotFound`, the two kept apart because
   * `App.tsx` says each in a sentence of its own. Both reads are held open
   * and failed by hand, so the order is the test's rather than the event
   * loop's.
   */
  describe('a sidecar 404 and a wasm module that failed to load', () => {
    const wasmFailed = () => new Error('wasm did not compile')
    const notFound = () =>
      new WorkNotFound('gotoubun', 'loading gotoubun: 404 no work `gotoubun`')
    const missing = () =>
      new WorkMissing(
        'gotoubun',
        'loading gotoubun: 404 {"error":"the files of work `gotoubun` are missing","missing":true}',
      )

    /** Both reads held, and every rejection the page would report recorded. */
    function held() {
      const sidecarRead = deferred<FetchedSidecar>()
      const warm = deferred<void>()
      const { calls, ports } = scripted({
        sidecar: () => sidecarRead.promise,
        warmWasm: () => warm.promise,
      })
      const unhandled: unknown[] = []
      const record = (reason: unknown) => {
        unhandled.push(reason)
      }
      process.on('unhandledRejection', record)
      onTestFinished(() => {
        process.off('unhandledRejection', record)
      })
      return { sidecarRead, warm, calls, ports, unhandled }
    }

    /** Whether `opening` has settled, after letting every queued turn run. */
    async function settled(opening: Promise<unknown>): Promise<boolean> {
      let done = false
      opening.then(
        () => {
          done = true
        },
        () => {
          done = true
        },
      )
      await new Promise((resolve) => setTimeout(resolve, 0))
      return done
    }

    it.each([
      ['WorkNotFound', notFound],
      ['WorkMissing', missing],
    ] as const)(
      'fails with the %s when the wasm failure arrives first',
      async (_, make) => {
        const { sidecarRead, warm, calls, ports, unhandled } = held()
        const err = make()
        const opening = openWork(ports, 'gotoubun')
        warm.reject(wasmFailed())
        // The warm-up's failure alone settles nothing: the sidecar read may
        // yet say this is a work the library does not hold.
        expect(await settled(opening)).toBe(false)
        sidecarRead.reject(err)
        await expect(opening).rejects.toBe(err)
        await new Promise((resolve) => setTimeout(resolve, 0))
        expect(unhandled).toEqual([])
        expect(calls).not.toContain('resolve')
      },
    )

    it.each([
      ['WorkNotFound', notFound],
      ['WorkMissing', missing],
    ] as const)(
      'fails with the %s when it arrives first, and the later wasm failure is handled',
      async (_, make) => {
        const { sidecarRead, warm, ports, unhandled } = held()
        const err = make()
        const opening = openWork(ports, 'gotoubun')
        sidecarRead.reject(err)
        await expect(opening).rejects.toBe(err)
        warm.reject(wasmFailed())
        await new Promise((resolve) => setTimeout(resolve, 0))
        expect(unhandled).toEqual([])
      },
    )

    /** A known 404 is the open's answer at once: a warm-up still out is not waited for. */
    it('fails with a 404 at once while the warm-up is still out', async () => {
      const { sidecarRead, ports } = held()
      const err = notFound()
      const opening = openWork(ports, 'gotoubun')
      sidecarRead.reject(err)
      expect(await settled(opening)).toBe(true)
      await expect(opening).rejects.toBe(err)
    })

    /**
     * And the warm-up stays a read sent beside the sidecar rather than after
     * it: holding the sidecar for the warm-up's verdict is not holding the
     * warm-up for the sidecar.
     */
    it('still starts the warm-up beside the sidecar read', () => {
      const { calls, ports } = scripted({
        sidecar: () => {
          calls.push('sidecar')
          return new Promise<never>(() => {})
        },
      })
      void openWork(ports, 'gotoubun')
      expect(calls).toContain('warmWasm')
    })

    /**
     * A sidecar that answers and cannot be used is a failure of the sidecar's
     * own, and wins as a 404 does, by the same rule and at the same moment.
     */
    const unusable = [
      ['a body that is not valid JSON', '{', { name: 'SyntaxError' }],
      [
        'a sidecar that names no hub',
        sidecar({ hub: '', editions: {} }),
        { message: 'gotoubun defines no editions' },
      ],
    ] as const

    it.each(unusable)(
      'fails with the sidecar error for %s when the wasm failure arrives first',
      async (_, json, error) => {
        const { sidecarRead, warm, calls, ports, unhandled } = held()
        const opening = openWork(ports, 'gotoubun')
        warm.reject(wasmFailed())
        expect(await settled(opening)).toBe(false)
        sidecarRead.resolve({ json, etag: '"v1"' })
        await expect(opening).rejects.toMatchObject(error)
        await new Promise((resolve) => setTimeout(resolve, 0))
        expect(unhandled).toEqual([])
        expect(calls).not.toContain('resolve')
      },
    )

    it.each(unusable)(
      'fails with the sidecar error for %s at once while the warm-up is still out, and handles its later failure',
      async (_, json, error) => {
        const { sidecarRead, warm, calls, ports, unhandled } = held()
        const opening = openWork(ports, 'gotoubun')
        sidecarRead.resolve({ json, etag: '"v1"' })
        expect(await settled(opening)).toBe(true)
        await expect(opening).rejects.toMatchObject(error)
        warm.reject(wasmFailed())
        await new Promise((resolve) => setTimeout(resolve, 0))
        expect(unhandled).toEqual([])
        expect(calls).not.toContain('resolve')
      },
    )

    /** Where the sidecar answers and can be used, the wasm failure is the open's. */
    it('fails with the wasm error once the sidecar has answered', async () => {
      const { sidecarRead, warm, calls, ports, unhandled } = held()
      const wasm = wasmFailed()
      const opening = openWork(ports, 'gotoubun')
      warm.reject(wasm)
      expect(await settled(opening)).toBe(false)
      sidecarRead.resolve({ json: sidecar(), etag: '"v1"' })
      await expect(opening).rejects.toBe(wasm)
      await new Promise((resolve) => setTimeout(resolve, 0))
      expect(unhandled).toEqual([])
      expect(calls).not.toContain('resolve')
    })

    it('fails with the wasm error when the sidecar answers first', async () => {
      const { sidecarRead, warm, ports } = held()
      const wasm = wasmFailed()
      const opening = openWork(ports, 'gotoubun')
      sidecarRead.resolve({ json: sidecar(), etag: '"v1"' })
      expect(await settled(opening)).toBe(false)
      warm.reject(wasm)
      await expect(opening).rejects.toBe(wasm)
    })
  })

  /**
   * The progress and notes reads are already out when the sidecar or
   * resolver fails. Their rejections must be handled so the page does not
   * report them beside the open's error.
   */
  it.each<[string, Partial<StartupPorts>, string]>([
    [
      'the sidecar read fails',
      {
        sidecar: async () => {
          throw new Error('sidecar is down')
        },
      },
      'sidecar is down',
    ],
    [
      'the resolver refuses the document',
      {
        resolve: async () => {
          throw new Error('bad sidecar')
        },
      },
      'bad sidecar',
    ],
  ])(
    'fails with its own error, leaving no read unhandled, when %s',
    async (_, over, message) => {
      const unhandled: unknown[] = []
      const record = (reason: unknown) => {
        unhandled.push(reason)
      }
      process.on('unhandledRejection', record)
      try {
        const { ports } = scripted({
          ...over,
          progress: async () => {
            throw new Error('progress is down')
          },
          notes: async () => {
            throw new Error('notes are down')
          },
        })
        await expect(openWork(ports, 'gotoubun')).rejects.toThrow(message)
        await new Promise((resolve) => setTimeout(resolve, 0))
      } finally {
        process.off('unhandledRejection', record)
      }
      expect(unhandled).toEqual([])
    },
  )

  it('rejects when the sidecar read fails, rather than opening something else', async () => {
    const { ports } = scripted({
      sidecar: async () => {
        throw new Error('loading x: 404 no work `x`')
      },
    })
    await expect(openWork(ports, 'x')).rejects.toThrow(/404/)
  })

  /**
   * **The reachable shape of this throw is a sidecar with no `hub`, not one
   * with an empty `editions` map** — `orderedEditions` puts the hub first
   * unconditionally, so `editions: {}` still yields a one-edition list and
   * opens fine. Written against the state that actually reaches the guard,
   * because a test that cannot reach the line it names tests nothing.
   */
  it('throws where the work names no hub edition', async () => {
    const { ports } = scripted({
      sidecar: async () => ({ json: sidecar({ hub: '', editions: {} }) }),
    })
    await expect(openWork(ports, 'gotoubun')).rejects.toThrow(
      'gotoubun defines no editions',
    )
  })

  it('opens a work whose only edition is its hub', async () => {
    const { ports } = scripted({
      sidecar: async () => ({ json: sidecar({ editions: {} }) }),
    })
    const { session } = await openWork(ports, 'gotoubun')
    expect(session.editions).toEqual(['a'])
  })

  /** A server older than the correction route answers no validator, and a load is still a load. */
  it('carries an absent sidecar validator through as undefined', async () => {
    const { ports } = scripted({
      sidecar: async () => ({ json: sidecar() }),
    })
    const opened = await openWork(ports, 'gotoubun')
    expect(opened.etag).toBeUndefined()
    expect(opened.session.work).toBe('gotoubun')
  })

  it('carries the notes document and its validator', async () => {
    const note = {
      id: '01',
      edition: 'a',
      slot: 1,
      body: 'hi',
      created: 'T',
      updated: 'T',
    }
    const { ports } = scripted({
      notes: async () => ({
        doc: { work: 'gotoubun', notes: [note] },
        etag: '"n7"',
      }),
    })
    const opened = await openWork(ports, 'gotoubun')
    const read = await opened.notesReady
    expect(read.notes.notes).toEqual([note])
    expect(read.notesEtag).toBe('"n7"')
    expect(read.notesError).toBeUndefined()
  })

  /**
   * The one read that is allowed to fail. A reader who cannot see their notes
   * should still get their pages — so the session arrives, and `notesReady`
   * answers rather than rejects: the document is empty rather than absent,
   * and the validator is missing, which is what makes a later write refuse
   * rather than write unconditionally.
   */
  it('still opens the work when the notes read fails, and hands over its error', async () => {
    const boom = new Error('notes are down')
    const { ports } = scripted({
      notes: async () => {
        throw boom
      },
    })
    const opened = await openWork(ports, 'gotoubun')
    expect(opened.session.work).toBe('gotoubun')
    expect(await opened.notesReady).toEqual({
      notes: { work: 'gotoubun', notes: [] },
      notesEtag: undefined,
      notesError: boom,
    })
  })

  /** Every other read is not: a work whose sidecar cannot be fetched has no reader to show. */
  it('rejects when the sidecar read fails', async () => {
    const { ports } = scripted({
      sidecar: async () => {
        throw new Error('sidecar is down')
      },
    })
    await expect(openWork(ports, 'gotoubun')).rejects.toThrow('sidecar is down')
  })

  it('still opens at slot 0 of the hub with positions [] and progress undefined when the progress read fails with a non-Unauthenticated error', async () => {
    const unhandled: unknown[] = []
    const record = (reason: unknown) => {
      unhandled.push(reason)
    }
    process.on('unhandledRejection', record)
    try {
      const { ports } = scripted({
        progress: async () => {
          throw new Error('reading progress: 500 database is locked')
        },
      })
      const opened = await openWork(ports, 'gotoubun')
      await new Promise((resolve) => setTimeout(resolve, 0))
      expect(opened.session.state).toEqual({
        authority: 'a',
        slot: 0,
        viewing: 'a',
      })
      expect(opened.positions).toEqual([])
      expect(opened.progress).toBeUndefined()
    } finally {
      process.off('unhandledRejection', record)
    }
    expect(unhandled).toEqual([])
  })

  it('rejects with Unauthenticated when the progress read rejects with Unauthenticated', async () => {
    const authErr = new Unauthenticated()
    const { ports } = scripted({
      progress: async () => {
        throw authErr
      },
    })
    await expect(openWork(ports, 'gotoubun')).rejects.toBe(authErr)
  })

  it('leaves no unhandled rejection when sidecar fails beside a progress Unauthenticated rejection', async () => {
    const unhandled: unknown[] = []
    const record = (reason: unknown) => {
      unhandled.push(reason)
    }
    process.on('unhandledRejection', record)
    try {
      const { ports } = scripted({
        sidecar: async () => {
          throw new Error('sidecar is down')
        },
        progress: async () => {
          throw new Unauthenticated()
        },
      })
      await expect(openWork(ports, 'gotoubun')).rejects.toThrow(
        'sidecar is down',
      )
      await new Promise((resolve) => setTimeout(resolve, 0))
    } finally {
      process.off('unhandledRejection', record)
    }
    expect(unhandled).toEqual([])
  })
})

describe('the direction a work opens in', () => {
  afterEach(() => {
    forgetDirectionSaves()
    vi.unstubAllGlobals()
  })

  const LTR = { work: { reading: 'ltr' } }

  /** A server that says `direction` beside a document of `reading`. */
  const saying = (
    direction: FetchedSidecar['direction'],
    document: object = {},
  ) =>
    scripted({
      sidecar: async () => ({ json: sidecar(document), direction }),
    }).ports

  /** Holds the one save made, until the server's answer to it. */
  function heldSave() {
    const answer = deferred<Response>()
    vi.stubGlobal('fetch', () => answer.promise)
    return {
      store: () => answer.resolve(new Response(null, { status: 204 })),
    }
  }

  it('is what the server sent, not the document’s own', async () => {
    const { session } = await openWork(
      saying({ direction: 'ltr', series: 42 }),
      'gotoubun',
    )
    expect(session.reading).toBe('ltr')
  })

  it.each([
    ['rtl', {}],
    ['ltr', LTR],
  ])(
    'is the document’s where the server sent none: %s',
    async (reading, document) => {
      const { session } = await openWork(
        saying(undefined, document),
        'gotoubun',
      )
      expect(session.reading).toBe(reading)
    },
  )

  it('is chosen for the series, or for the book where it is in none', async () => {
    const target = async (direction: FetchedSidecar['direction']) =>
      (await openWork(saying(direction), 'gotoubun')).session.directionTarget
    expect(await target({ direction: 'rtl', series: 42 })).toEqual({
      kind: 'series',
      id: 42,
    })
    const book = { kind: 'work', slug: 'gotoubun' }
    expect(await target({ direction: 'rtl' })).toEqual(book)
    expect(await target(undefined)).toEqual(book)
  })

  it('is the one just chosen for the series, though its save is still out', async () => {
    heldSave()
    void saveDirection({ kind: 'series', id: 42 }, 'ltr')
    const reading = async (series: number) =>
      (await openWork(saying({ direction: 'rtl', series }), 'gotoubun-v02'))
        .session.reading
    expect(await reading(42)).toBe('ltr')
    expect(await reading(43)).toBe('rtl')
  })

  it('is what the server sent where the choice still out clears the series’ own', async () => {
    heldSave()
    void saveDirection({ kind: 'series', id: 42 }, null)
    const { session } = await openWork(
      saying({ direction: 'ltr', series: 42 }),
      'gotoubun',
    )
    expect(session.reading).toBe('ltr')
  })

  // The server may work the header out before it stores a choice whose own
  // answer comes back first.
  it('is one stored while the document was on its way', async () => {
    const save = heldSave()
    const document = deferred<FetchedSidecar>()
    const stored = saveDirection({ kind: 'series', id: 42 }, 'ltr')
    const opening = openWork(
      scripted({ sidecar: () => document.promise }).ports,
      'gotoubun-v02',
    )
    save.store()
    expect(await stored).toBe(true)
    document.resolve({
      json: sidecar(),
      direction: { direction: 'rtl', series: 42 },
    })
    expect((await opening).session.reading).toBe('ltr')
  })

  // The outgoing reader may tell of it too, but it is leaving the screen.
  it('comes with the save that failed while the document was on its way', async () => {
    const answer = deferred<Response>()
    vi.stubGlobal('fetch', () => answer.promise)
    const document = deferred<FetchedSidecar>()
    const stored = saveDirection({ kind: 'series', id: 42 }, 'ltr')
    const opening = openWork(
      scripted({ sidecar: () => document.promise }).ports,
      'gotoubun-v02',
    )
    answer.resolve(new Response('no', { status: 500 }))
    expect(await stored).toBe(false)
    document.resolve({
      json: sidecar(),
      direction: { direction: 'rtl', series: 42 },
    })
    const opened = await opening
    expect(opened.session.reading).toBe('ltr')
    expect(await opened.directionSave).toBe(false)
  })

  /** Two volumes of the series, opened in turn after `choice`'s save failed. */
  const openedAfterFailing = async (choice: 'ltr' | null) => {
    vi.stubGlobal('fetch', async () => new Response('no', { status: 500 }))
    expect(await saveDirection({ kind: 'series', id: 42 }, choice)).toBe(false)
    const volume = (slug: string) =>
      openWork(saying({ direction: 'rtl', series: 42 }), slug)
    return [await volume('gotoubun-v02'), await volume('gotoubun-v03')]
  }

  it('comes with a save that had failed before, in every volume it turns', async () => {
    for (const opened of await openedAfterFailing('ltr')) {
      expect(opened.session.reading).toBe('ltr')
      expect(await opened.directionSave).toBe(false)
    }
  })

  // The pages are drawn as the server sent them, so the sentence would be
  // untrue of them.
  it('comes with no save where the choice that failed clears the series’ own', async () => {
    for (const opened of await openedAfterFailing(null)) {
      expect(opened.session.reading).toBe('rtl')
      expect(opened.directionSave).toBeUndefined()
    }
  })

  it('is what the server sent where the choice was stored before the document was asked for', async () => {
    const save = heldSave()
    const stored = saveDirection({ kind: 'series', id: 42 }, 'ltr')
    save.store()
    await stored
    const { session } = await openWork(
      saying({ direction: 'rtl', series: 42 }),
      'gotoubun',
    )
    expect(session.reading).toBe('rtl')
  })
})

describe('allSlots', () => {
  it('gives every slot of an edition in order', () => {
    expect(allSlots(resolver, 'b')).toEqual(bSlots)
  })

  /** `slotCount` answers `undefined` for an edition the sidecar does not name. */
  it('gives nothing for an unknown edition', () => {
    expect(allSlots(resolver, 'nope')).toEqual([])
  })

  it('gives nothing for an edition with no slots', () => {
    const empty: Resolver = fakeResolver({ a: [] }, {})
    expect(allSlots(empty, 'a')).toEqual([])
  })
})
