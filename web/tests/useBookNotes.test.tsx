import { act } from 'react'
import { afterEach, describe, expect, it, vi } from 'vitest'
import type { Note } from '../src/notes'
import { type BookNotes, useBookNotes } from '../src/useBookNotes'
import { deferred, land } from './support/async'
import { mount, rerender } from './support/mount'

/**
 * `useBookNotes`, mounted on its own, for what the book reader cannot reach:
 * the reader offers no change before the notes are read, and switches work
 * only by remounting.
 */

const note = (body: string): Note => ({
  id: body,
  edition: 'en',
  slot: 0,
  body,
  created: '2026-11-15T10:00:00Z',
  updated: '2026-11-15T10:00:00Z',
})

/** Answers each work's read when the test says, and counts the writes. */
function notesServer() {
  const answers = new Map<string, (res: Response) => void>()
  const fetch = vi.fn(
    (url: string, init?: RequestInit) =>
      new Promise<Response>((resolve) => {
        const work = decodeURIComponent(url.split('/')[3] ?? '')
        if (init?.method === 'PUT') {
          resolve(new Response(String(init.body), { headers: { etag: '"2"' } }))
        } else answers.set(work, resolve)
      }),
  )
  vi.stubGlobal('fetch', fetch)
  const answer = async (work: string, res: Response) => {
    await act(async () => {
      answers.get(work)?.(res)
      await new Promise((resolve) => setTimeout(resolve, 0))
    })
  }
  const read = (work: string, notes: Note[]) =>
    answer(
      work,
      new Response(JSON.stringify({ work, notes }), {
        headers: { etag: '"1"' },
      }),
    )
  const puts = () =>
    fetch.mock.calls.filter(([, init]) => init?.method === 'PUT').length
  return { answer, read, puts }
}

function probe(work: string) {
  let last: BookNotes | undefined
  function Probe({ work }: { work: string }) {
    last = useBookNotes(work)
    return null
  }
  mount(<Probe work={work} />)
  return {
    last: () => last as BookNotes,
    switchTo: (to: string) => rerender(<Probe work={to} />),
  }
}

afterEach(() => {
  vi.unstubAllGlobals()
  vi.useRealTimers()
})

describe('useBookNotes', () => {
  it('writes nothing for a change made before the notes are read', async () => {
    const server = notesServer()
    const hook = probe('a')
    expect(hook.last().ready).toBe(false)
    act(() => hook.last().change([note('early')]))
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 750))
    })
    expect(server.puts()).toBe(0)
  })

  it('keeps a switched-to work’s notes over the late answer for the one before', async () => {
    const server = notesServer()
    const hook = probe('a')
    hook.switchTo('b')
    await server.read('b', [note('of b')])
    await server.read('a', [note('of a')])
    expect(hook.last().notes.map((n) => n.body)).toEqual(['of b'])
  })

  it('says nothing of a read that failed for a work switched away from', async () => {
    const server = notesServer()
    const hook = probe('a')
    hook.switchTo('b')
    await server.answer('a', new Response('gone', { status: 500 }))
    expect(hook.last().notice).toBeUndefined()
  })
})

/**
 * A conditional server for one work, as `notesWrite.test.ts`'s `server` is:
 * a PUT lands only against the tag in force, so a write meets another
 * device's as the reader's does, with a 412 and a re-read.
 *
 * `elsewhere` is the other device's write. `hold` makes the next PUT that
 * would land hold its answer until the test releases it, so a change can be
 * made while the merged write is out; the write itself lands at once, as a
 * server's does before its answer reaches a slow client.
 */
function conditional(
  notes: Note[],
  // A write's answer is read back, as the server's is, so it can differ.
  readBack: (notes: Note[]) => Note[] = (stored) => stored,
) {
  let doc = { work: 'w', notes }
  let tag = '"1"'
  let minted = 0
  const puts: { etag: string; notes: Note[] }[] = []
  const held: ReturnType<typeof deferred<void>>[] = []
  const answer = (ifMatch: string, body: { work: string; notes: Note[] }) => {
    if (ifMatch !== tag) {
      return new Response('these notes have changed since you read them', {
        status: 412,
      })
    }
    doc = body
    tag = `"mine-${++minted}"`
    return Response.json(read(), { headers: { etag: tag } })
  }
  const read = () => ({ ...doc, notes: readBack(doc.notes) })
  vi.stubGlobal(
    'fetch',
    vi.fn(async (_url: string, init?: RequestInit) => {
      if (init?.method !== 'PUT') {
        return Response.json(read(), { headers: { etag: tag } })
      }
      const ifMatch = (init.headers as Record<string, string>)['if-match']
      const body = JSON.parse(String(init.body))
      puts.push({ etag: ifMatch, notes: body.notes })
      const wait = ifMatch === tag ? held.shift() : undefined
      const landed = answer(ifMatch, body)
      if (wait) await wait.promise
      return landed
    }),
  )
  return {
    puts,
    get etag() {
      return tag
    },
    get notes() {
      return doc.notes
    },
    elsewhere(next: Note[]) {
      doc = { work: 'w', notes: next }
      tag = `"elsewhere-${++minted}"`
    },
    hold() {
      const gate = deferred<void>()
      held.push(gate)
      const release = async () => {
        gate.resolve()
        await land()
        await land()
      }
      // `answer` lets the answer come without letting React draw it.
      return Object.assign(release, { answer: () => gate.resolve() })
    },
  }
}

const ids = (notes: Note[]) => notes.map((n) => n.id)

/** Let the 700 ms after the last change pass, and the writes it starts land. */
async function waitOut(ms = 700) {
  act(() => vi.advanceTimersByTime(ms))
  await land()
  await land()
}

describe('useBookNotes, writes that land', () => {
  it('sends the next write against the tag the last one landed with, and tells of no other device', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await waitOut()
    expect(server.puts.map((p) => p.etag)).toEqual(['"1"', '"mine-1"'])
    expect(ids(server.notes)).toEqual(['kept', 'A', 'B'])
    expect(hook.last().notice).toBeUndefined()
  })

  it('writes the notes an undo steps back to, and those a redo steps on to', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    act(() => hook.last().undo())
    await waitOut()
    expect(server.puts).toHaveLength(2)
    expect(ids(server.puts[1].notes)).toEqual(['kept'])
    act(() => hook.last().redo())
    await waitOut()
    expect(server.puts).toHaveLength(3)
    expect(ids(server.puts[2].notes)).toEqual(['kept', 'A'])
  })
})

/**
 * Read `[kept]`; another device writes `[kept, other]`; the reader adds `A`,
 * and its write meets the other device's, re-reads and sends the merge, which
 * is held open. What the test does then is the change made while it is out.
 */
async function mergedWriteOut(readBack?: (notes: Note[]) => Note[]) {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
  const server = conditional([note('kept')], readBack)
  const hook = probe('w')
  await land()
  expect(hook.last().ready).toBe(true)
  server.elsewhere([note('kept'), note('other')])
  act(() => hook.last().change([note('kept'), note('A')]))
  const release = server.hold()
  await waitOut()
  expect(server.puts.map((p) => p.etag)).toEqual(['"1"', '"elsewhere-1"'])
  expect(ids(server.puts[1].notes)).toEqual(['kept', 'other', 'A'])
  return { server, hook, release }
}

describe('useBookNotes, a change made while a merged write is out (O293)', () => {
  it('keeps a change made while a merged write was out, on top of the other device’s notes', async () => {
    const { server, hook, release } = await mergedWriteOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await release()
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A', 'B'])
    expect(hook.last().notice).toContain('kept on top')
    const minted = server.etag
    await waitOut()
    expect(server.puts).toHaveLength(3)
    expect(server.puts[2].etag).toBe(minted)
    expect(ids(server.puts[2].notes)).toEqual(['kept', 'other', 'A', 'B'])
  })

  it('steps back to the merge on undo, and no further', async () => {
    const { hook, release } = await mergedWriteOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await release()
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A', 'B'])
    act(() => hook.last().undo())
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A'])
    act(() => hook.last().undo())
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A'])
    act(() => hook.last().redo())
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A', 'B'])
  })

  it('leaves a note deleted while a merged write was out deleted', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept'), note('X')])
    const hook = probe('w')
    await land()
    server.elsewhere([note('kept'), note('X'), note('other')])
    act(() => hook.last().change([note('kept'), note('X'), note('A')]))
    const release = server.hold()
    await waitOut()
    expect(ids(server.puts[1].notes)).toEqual(['kept', 'X', 'other', 'A'])
    act(() => hook.last().change(hook.last().notes.filter((n) => n.id !== 'X')))
    await release()
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A'])
    await waitOut()
    expect(server.puts).toHaveLength(3)
    expect(ids(server.puts[2].notes)).toEqual(['kept', 'other', 'A'])
  })

  it('writes nothing after the book is closed with a merged write out, over the other device’s notes', async () => {
    const { server, hook, release } = await mergedWriteOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    // Closing the book sends B at once, against the tag read first; it meets
    // the held write's notes, re-reads and lands its own merge, whose answer
    // is held too. The first answer then comes back before the second.
    const releaseSecond = server.hold()
    rerender(null)
    await land()
    expect(server.puts.map((p) => p.etag)).toEqual([
      '"1"',
      '"elsewhere-1"',
      '"1"',
      '"mine-2"',
    ])
    await release()
    await releaseSecond()
    expect(ids(server.notes)).toEqual(['kept', 'other', 'A', 'B'])
    await waitOut(750)
    expect(ids(server.notes)).toEqual(['kept', 'other', 'A', 'B'])
    expect(server.puts).toHaveLength(4)
  })

  it('writes nothing more after a merged write when nothing changed while it was out', async () => {
    const { server, hook, release } = await mergedWriteOut()
    await release()
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A'])
    await waitOut(750)
    expect(server.puts).toHaveLength(2)
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A'])
  })

  it('takes the merged notes as the server answered them when nothing changed while the write was out', async () => {
    // A read gives each note the page it is on (O240), which the notes sent
    // here lack, so the answer differs from them.
    const paged = (notes: Note[]) =>
      notes.map((n) => ({ ...n, at: { sha256: 'w', nth: 0, page: n.slot } }))
    const { server, hook, release } = await mergedWriteOut(paged)
    await release()
    const answered = paged(server.notes)
    expect(hook.last().notes).toEqual(answered)
    act(() => hook.last().change([...hook.last().notes, note('C')]))
    await waitOut()
    expect(server.puts[2].notes).toEqual([...answered, note('C')])
    act(() => hook.last().undo())
    expect(hook.last().notes).toEqual(answered)
    act(() => hook.last().undo())
    expect(hook.last().notes).toEqual(answered)
  })
})

/**
 * Lets a held answer come back and the hook take it in, with the hook's
 * update not yet drawn, as in a browser, where React draws it in a task of
 * its own: all inside one `act`, which draws only as it ends. `before` is
 * what happens in that gap.
 */
async function undrawn(answer: () => void, before: () => void) {
  await act(async () => {
    answer()
    await new Promise((resolve) => setImmediate(resolve))
    before()
  })
}

describe('useBookNotes, a merged answer taken in and not yet drawn (O658)', () => {
  it('sends the merged notes, against the merged write’s tag, from a write that fires before the merge is drawn', async () => {
    const { server, hook, release } = await mergedWriteOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    act(() => vi.advanceTimersByTime(699))
    await undrawn(release.answer, () => {
      expect(ids(hook.last().notes)).toEqual(['kept', 'A', 'B'])
      vi.advanceTimersByTime(1)
    })
    await land()
    await land()
    expect(server.puts).toHaveLength(3)
    expect(server.puts[2].etag).toBe('"mine-2"')
    expect(ids(server.puts[2].notes)).toEqual(['kept', 'other', 'A', 'B'])
    expect(ids(server.notes)).toEqual(['kept', 'other', 'A', 'B'])
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A', 'B'])
  })

  it('lays a change built from the notes drawn before the merge over the merge', async () => {
    const { server, hook, release } = await mergedWriteOut()
    const drawn = hook.last()
    await undrawn(release.answer, () => {
      expect(ids(hook.last().notes)).toEqual(['kept', 'A'])
      drawn.change(drawn.notes.filter((n) => n.id !== 'A'))
    })
    expect(ids(hook.last().notes)).toEqual(['kept', 'other'])
    await waitOut()
    expect(server.puts).toHaveLength(3)
    expect(server.puts[2].etag).toBe('"mine-2"')
    expect(ids(server.puts[2].notes)).toEqual(['kept', 'other'])
    expect(ids(server.notes)).toEqual(['kept', 'other'])
  })
})
