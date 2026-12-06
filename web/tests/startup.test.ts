/**
 * `openWork`, and the two things about a load that only a port seam can see:
 * when each of the four reads is sent and what the open waits for, and which
 * of them is allowed to fail.
 *
 * Both are pinned here rather than through `App.tsx`, which a test can mount
 * only with `resolver.ts` mocked. The resolver arrives here as `ports.resolve`,
 * which is what lets `fakeResolver` stand in for the wasm one.
 */
import { describe, expect, it, vi } from 'vitest'
import { deferred } from './support/async'
import { bSlots, fakeResolver, whole } from './support/fixtures'
import type { FetchedNotes, FetchedSidecar } from '../src/api'
import type { Resolver } from '../src/resolver'
import { allSlots, openWork, type StartupPorts } from '../src/startup'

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
      return undefined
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
    const progressFn = vi.fn(async () => undefined)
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
    const { session } = await openWork(ports, 'gotoubun')
    expect(session.state).toEqual({ authority: 'a', slot: 0, viewing: 'a' })
  })

  it('restores a stored position', async () => {
    const { ports } = scripted({
      progress: async () => ({ edition: 'b', slot: 4 }),
    })
    const { session } = await openWork(ports, 'gotoubun')
    expect(session.state).toEqual({ authority: 'b', slot: 4, viewing: 'b' })
  })

  /**
   * Why the stored position is applied only once the resolver is built,
   * though the two are read at once: `restore` checks a stored slot against
   * the edition it names, so a slot that no longer exists is dropped rather
   * than trusted.
   */
  it('drops a stored slot the edition no longer has', async () => {
    const { ports } = scripted({
      progress: async () => ({ edition: 'b', slot: 400 }),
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
   * The reads are all out before any of them can fail, so a failure of the
   * open meets the others still in flight. The open reports the sidecar's
   * or the resolver's failure even where another read failed first: the
   * reader tells a work not in the library by the sidecar read's error, and
   * that work's progress read fails as well. Each of the others has to end
   * handled: an unhandled rejection is reported on the page as an error of
   * its own, beside the one the reader is shown.
   */
  it.each<[string, Partial<StartupPorts>, string]>([
    [
      'the sidecar read fails',
      {
        sidecar: async () => {
          throw new Error('sidecar is down')
        },
        warmWasm: async () => {
          throw new Error('wasm did not compile')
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
