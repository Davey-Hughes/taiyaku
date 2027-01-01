/**
 * What stays in the browser of a note not yet saved once its reader has gone:
 * the real gate over the real notes of the book reader, which the comic
 * reader's share `KeptNotes` with. Only `fetch` is a stub.
 */
import { act } from 'react'
import { MemoryRouter } from 'react-router'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { Me } from '../src/api'
import { Gate } from '../src/Gate.tsx'
import { useGate, type Gated } from '../src/gate'
import type { Note } from '../src/notes'
import { type BookNotes, useBookNotes } from '../src/useBookNotes'
import { forgetVisitor } from '../src/visitorNotes'
import { deferred } from './support/async'
import { mount } from './support/mount'

const READER: Me = {
  user_id: 7,
  admin: false,
  can_download: true,
  can_stream: true,
  can_stamp: false,
}
const VISITOR: Me = { ...READER, user_id: 9, visitor: true }

const note = (id: string): Note => ({
  id,
  edition: 'en',
  slot: 0,
  body: id,
  created: '2026-12-31T10:00:00.000Z',
  updated: '2026-12-31T10:00:00.000Z',
})

const MARK = 'taiyaku.visitor'
const keyOf = (account: number) => `taiyaku.unsaved-notes.${account}.before.w`

/** Whose unsaved notes this browser holds. */
const kept = () =>
  Object.keys(localStorage)
    .filter((key) => key.startsWith('taiyaku.unsaved-notes.'))
    .map((key) => Number(key.split('.')[2]))
    .sort((a, b) => a - b)

/** Unsaved notes as an earlier page left them, for each of `accounts`. */
function leftBefore(...accounts: number[]) {
  for (const account of accounts) {
    localStorage.setItem(
      keyOf(account),
      JSON.stringify([{ now: note(`of ${account}`) }]),
    )
  }
}

async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0))
  })
}

/** A demo server signed in as `who`, whose answer to a notes write is `put`'s. */
function server(who: Me | null) {
  const serving = {
    who,
    /** What `/api/me` answers where it is not who is signed in. */
    broken: false,
    put: async () => new Response('larger than 64 KiB', { status: 413 }),
    puts: 0,
  }
  vi.stubGlobal('fetch', async (url: string, init?: RequestInit) => {
    if (url === '/api/demo') return Response.json({ open: true })
    if (url === '/api/me' && serving.broken) {
      return new Response('', { status: 502 })
    }
    if (serving.who === null) return new Response('', { status: 401 })
    if (url === '/api/me') return Response.json(serving.who)
    if (init?.method === 'PUT') {
      serving.puts += 1
      return serving.put()
    }
    return Response.json({ work: 'w', notes: [] }, { headers: { etag: '"1"' } })
  })
  return serving
}

/** The gate over a book's notes, once both have been answered. */
async function open() {
  let gate: Gated | undefined
  let notes: BookNotes | undefined
  function Book() {
    gate = useGate()
    notes = useBookNotes('w', gate?.who.user_id)
    return <p data-testid="book" />
  }
  const host = mount(
    <MemoryRouter>
      <Gate>
        <Book />
      </Gate>
    </MemoryRouter>,
  )
  await settle()
  await settle()
  return {
    reading: () => host.querySelector('[data-testid="book"]') !== null,
    /** Change the notes to `ids`, and send them now where `sent`. */
    write: async (ids: string[], sent = false) => {
      act(() => notes?.change(ids.map(note)))
      if (sent) act(() => notes?.flush())
      await settle()
    },
    signOut: () => act(() => gate?.signOut()),
  }
}

beforeEach(() => {
  localStorage.clear()
  vi.spyOn(console, 'error').mockImplementation(() => {})
})

afterEach(() => {
  forgetVisitor()
  vi.unstubAllGlobals()
})

describe('notes not saved as their reader leaves', () => {
  it.each([
    ['a visitor signs out', VISITOR, []],
    ['an ordinary account signs out', READER, [7]],
  ])('where %s', async (_, who, stay) => {
    server(who)
    const book = await open()
    await book.write(['refused'], true)
    expect(kept()).toEqual([who.user_id])
    book.signOut()
    await settle()
    expect(book.reading()).toBe(false)
    expect(kept()).toEqual(stay)
    expect(localStorage.getItem(MARK)).toBeNull()
  })

  it.each([
    ['a visitor', VISITOR, []],
    ['an ordinary account', READER, [7]],
  ])(
    'where the session of %s is refused as a note is sent',
    async (_, who, stay) => {
      const serving = server(who)
      const book = await open()
      await book.write(['not sent yet'])
      expect(kept()).toEqual([who.user_id])
      serving.who = null
      await book.write(['refused'], true)
      expect(book.reading()).toBe(false)
      expect(kept()).toEqual(stay)
    },
  )

  it.each([
    ['a visitor', VISITOR, []],
    ['an ordinary account', READER, [7]],
  ])(
    'where a write of %s answers after they signed out',
    async (_, who, stay) => {
      const serving = server(who)
      const answer = deferred<Response>()
      serving.put = () => answer.promise
      const book = await open()
      await book.write(['sent'], true)
      await book.write(['sent', 'typed since'])
      book.signOut()
      await settle()
      answer.resolve(
        Response.json(
          { work: 'w', notes: [note('sent')] },
          { headers: { etag: '"2"' } },
        ),
      )
      await settle()
      expect(kept()).toEqual(stay)
    },
  )

  it.each<[string, Me | null, boolean, number[]]>([
    ['nobody is signed in', null, false, [7]],
    ['another account is', READER, false, [7]],
    ['the next visitor is', { ...VISITOR, user_id: 10 }, false, [7]],
    ['the same visitor is', VISITOR, false, [7, 9]],
    ['the server does not say who is', VISITOR, true, [7, 9]],
  ])(
    'a page loaded where %s forgets a visitor deleted since the last one',
    async (_, who, broken, stay) => {
      localStorage.setItem(MARK, '9')
      leftBefore(7, 9)
      const serving = server(who)
      serving.broken = broken
      mount(
        <MemoryRouter>
          <Gate />
        </MemoryRouter>,
      )
      await settle()
      expect(kept()).toEqual(stay)
    },
  )

  // The ids meet where another store is behind the address: the demo's made
  // anew, or one from before its visitors.
  describe('of an ordinary account with the id of a visitor here before', () => {
    const NAMESAKE: Me = { ...READER, user_id: VISITOR.user_id }

    it.each(['signs out', 'has its session refused'])(
      'stay where it %s',
      async (ends) => {
        localStorage.setItem(MARK, '9')
        // Of a book not open here, so that nothing puts it back.
        localStorage.setItem(
          'taiyaku.unsaved-notes.9.before.other',
          JSON.stringify([{ now: note('of 9') }]),
        )
        const serving = server(NAMESAKE)
        const book = await open()
        expect(localStorage.getItem(MARK)).toBeNull()
        if (ends === 'signs out') book.signOut()
        else {
          serving.who = null
          await book.write(['refused'], true)
        }
        await settle()
        expect(book.reading()).toBe(false)
        expect(
          localStorage.getItem('taiyaku.unsaved-notes.9.before.other'),
        ).not.toBeNull()
      },
    )

    it('are kept in the tab the visitor left', async () => {
      const serving = server(VISITOR)
      const visit = await open()
      visit.signOut()
      await settle()
      serving.who = NAMESAKE
      const book = await open()
      await book.write(['refused'], true)
      expect(kept()).toEqual([9])
    })
  })

  it('are kept again for a visitor let back in', async () => {
    const serving = server(VISITOR)
    const book = await open()
    serving.who = null
    await book.write(['refused'], true)
    expect(kept()).toEqual([])
    serving.who = VISITOR
    const again = await open()
    await again.write(['back'])
    expect(kept()).toEqual([9])
  })

  /** What the browser tells this tab once another has set the mark to `to`. */
  const markedElsewhere = async (to: string | null, key = MARK) => {
    if (to === null) localStorage.removeItem(key)
    else localStorage.setItem(key, to)
    act(() => {
      window.dispatchEvent(new StorageEvent('storage', { key, newValue: to }))
    })
    await settle()
  }

  it.each([
    ['signed the visitor out', VISITOR, null, false],
    ['is the next visitor’s', VISITOR, '10', false],
    ['reads as the same visitor', VISITOR, '9', true],
    ['signed a visitor out, and this one is not', READER, null, true],
  ])(
    'and a note not sent yet, where another tab %s',
    async (_, who, mark, stays) => {
      const serving = server(who)
      const book = await open()
      await book.write(['not sent yet'])
      serving.who = { ...VISITOR, user_id: 10 }
      await markedElsewhere(mark)
      expect(book.reading()).toBe(stays)
      expect(kept()).toEqual(stays ? [who.user_id] : [])
      // Sent, it would have gone into the notes of whoever is signed in now.
      expect(serving.puts).toBe(0)
      expect(localStorage.getItem(MARK)).toBe(mark)
    },
  )

  it('are no matter of another tab’s other records', async () => {
    server(VISITOR)
    const book = await open()
    await markedElsewhere('{}', 'taiyaku.prefs.annotations')
    expect(book.reading()).toBe(true)
  })
})
