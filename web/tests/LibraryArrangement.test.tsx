import { act } from 'react'
import { afterEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import contractJson from '../../docs/contracts/library-arrangement.json'
import { MemoryRouter } from 'react-router'
import { getJson, type Me } from '../src/api'
import type { Arrangement, SavedItem } from '../src/arrangement'
import { Gate } from '../src/Gate.tsx'
import { useGate } from '../src/gate'
import { Library } from '../src/Library.tsx'
import { LibraryArrangementSection } from '../src/LibraryArrangement'
import type { LibraryStatus } from '../src/library'
import {
  gridRead,
  homeRead,
  LIBRARY_ARRANGEMENT,
  LIBRARY_STATUS,
  searchRead,
  seriesRead,
} from '../src/pageReads'
import { entryOf, invalidate, readSet } from '../src/reads'
import { withoutAct } from './support/act'
import { deferred, flush, land } from './support/async'
import { pressEnter, submit, typeInto } from './support/input'
import { changesIn } from './support/liveRegion'
import { mount, unmount } from './support/mount'

interface Save {
  base: number
  items: SavedItem[]
}

interface Contract {
  libraries: { id: number; name: string }[]
  saves: {
    visible: number[]
    current: Arrangement
    cases: { case: string; code: number; save: Save; answer: unknown }[]
    group_count: { limit: number; answer: string }
  }
}

const contract = contractJson as unknown as Contract

const ADDRESS = '/api/me/library-arrangement'
const STATUS = '/api/library/status'

/**
 * The arrangement the contract's saves meet: Manga holding Volumes and Raw,
 * comics, Ebooks holding Literature, and Light Novels.
 */
const CURRENT = contract.saves.current

/** The contract's 400 case called `name`: the group name it sends, and the answer. */
function refusedName(name: string): { sent: string; answer: string } {
  const found = contract.saves.cases.find((one) => one.case === name)
  // The last group, the one a case refuses: in the case-folding case the
  // first is the name the last meets.
  const group = found?.save.items.findLast((item) => item.kind === 'group')
  if (found === undefined || group?.kind !== 'group')
    throw new Error(`no contract case ${name}`)
  return { sent: group.name, answer: String(found.answer) }
}

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json' },
  })

/** The status the server answers beside `arrangement`. */
const statusOf = (arrangement: Arrangement): LibraryStatus => ({
  libraries: contract.libraries
    .filter((library) => contract.saves.visible.includes(library.id))
    .map((library) => ({ ...library, scanned: true })),
  arrangement: arrangement.items,
  restricted: false,
})

/**
 * What the server stores for `save` over `from`: the next revision, and
 * each group sent without an id given the next one (the contract's
 * `new_ids`: one above the highest group id `from` holds).
 */
function stores(from: Arrangement, save: Save): Arrangement {
  let next =
    Math.max(
      0,
      ...from.items.flatMap((item) => (item.kind === 'group' ? [item.id] : [])),
    ) + 1
  return {
    revision: from.revision + 1,
    items: save.items.map((item) =>
      item.kind === 'library'
        ? item
        : {
            kind: 'group',
            id: item.id ?? next++,
            name: item.name,
            libraries: item.libraries,
          },
    ),
  }
}

/**
 * A server holding `initial`, whose every `PUT` waits for the case to
 * answer it: `puts` holds what each sent, and `answer(n, …)` lets the
 * n-th land.
 */
function server(initial: Arrangement) {
  let stored = initial
  const puts: Save[] = []
  const held: ReturnType<typeof deferred<Response>>[] = []
  const fetch = vi.fn((input: string, init?: RequestInit) => {
    if (init?.method === 'PUT' && input === ADDRESS) {
      puts.push(JSON.parse(String(init.body)) as Save)
      const answer = deferred<Response>()
      held.push(answer)
      return answer.promise
    }
    if (input === ADDRESS) return Promise.resolve(json(stored))
    if (input === STATUS) return Promise.resolve(json(statusOf(stored)))
    return Promise.resolve(new Response(null, { status: 404 }))
  })
  vi.stubGlobal('fetch', fetch)
  return {
    puts,
    reads: (address: string) =>
      fetch.mock.calls.filter(
        ([asked, init]) => asked === address && init?.method === undefined,
      ).length,
    /** What later reads answer. */
    holds(arrangement: Arrangement) {
      stored = arrangement
    },
    async answer(n: number, response: Response | Error) {
      await act(async () => this.land(n, response))
      await land()
    },
    /** `answer`, without waiting for what it sets off. */
    land(n: number, response: Response | Error) {
      if (response instanceof Error) held[n].reject(response)
      else held[n].resolve(response)
    },
    /** The n-th `PUT` stored, answered as the server stores it. */
    async accept(n: number, from: Arrangement): Promise<Arrangement> {
      const answer = stores(from, puts[n])
      stored = answer
      await this.answer(n, json(answer))
      return answer
    },
  }
}

async function drawn(): Promise<HTMLElement> {
  const host = mount(<LibraryArrangementSection />)
  await land()
  return host
}

const nameOf = (handle: Element | null) =>
  handle?.getAttribute('aria-label')?.replace(/^Move /, '')

/**
 * The arrangement drawn, row by row: a library by its name, a group as its
 * name and its libraries' names, each read off the row's handle.
 */
function order(host: HTMLElement) {
  const list = host.querySelector('.settings-box > ol')
  if (list === null) throw new Error('no arrangement drawn')
  return [...list.children].map((row) => {
    const inside = row.querySelector('ol')
    const name = nameOf(row.querySelector('button'))
    return inside === null
      ? name
      : {
          group: name,
          libraries: [...inside.children].map((one) =>
            nameOf(one.querySelector('button')),
          ),
        }
  })
}

/** `CURRENT`, as `order` reads it. */
const CURRENT_ORDER = [
  { group: 'Manga', libraries: ['Volumes', 'Raw'] },
  'comics',
  { group: 'Ebooks', libraries: ['Literature'] },
  'Light Novels',
]

function handle(host: HTMLElement, name: string): HTMLButtonElement {
  const found = host.querySelector<HTMLButtonElement>(
    `button[aria-label="Move ${name}"]`,
  )
  if (found === null) throw new Error(`no handle for ${name}`)
  return found
}

function box(host: HTMLElement, label: string): HTMLInputElement {
  const found = host.querySelector<HTMLInputElement>(
    `input[aria-label="${label}"]`,
  )
  if (found === null) throw new Error(`no box labelled ${label}`)
  return found
}

const said = (host: HTMLElement) =>
  host.querySelector('[aria-live="polite"]')?.textContent

/** The status line at the section's foot. */
function line(host: HTMLElement): Element {
  const found = host.querySelector(
    '.settings-box > .arrangement-status > [role="status"]',
  )
  if (found === null) throw new Error('no status line')
  return found
}

/** `key` sent to what has focus: whether the page took it as its own. */
function key(name: string): boolean {
  const target = document.activeElement
  if (target === null) throw new Error('nothing has focus')
  const event = new KeyboardEvent('keydown', {
    key: name,
    bubbles: true,
    cancelable: true,
  })
  act(() => {
    target.dispatchEvent(event)
  })
  return event.defaultPrevented
}

function focus(el: HTMLElement) {
  act(() => {
    el.focus()
  })
}

const LIFT = 'Arrow keys move it, Space drops it, Escape puts it back.'

/** `name` moved one place up by the keys, and dropped there. */
function raise(host: HTMLElement, name: string) {
  focus(handle(host, name))
  key(' ')
  key('ArrowUp')
  key(' ')
}

/** Answers each `GET` `match` names with `answer`, and the rest as before. */
function alsoAnswers(match: RegExp, answer: () => Promise<Response>) {
  const fetch = vi.mocked(globalThis.fetch)
  const before = fetch.getMockImplementation()
  fetch.mockImplementation((input, init) =>
    init?.method === undefined && match.test(String(input))
      ? answer()
      : (before?.(input, init) ?? Promise.reject(new Error('no server'))),
  )
}

/**
 * `answer` landed on the n-th `PUT` and `act` run once the queue has taken
 * it in, before React draws it: the moment a drop can be made from rows
 * the queue no longer holds.
 */
async function beforeItIsDrawn(
  at: ReturnType<typeof server>,
  n: number,
  answer: Response,
  taken: () => boolean,
  then: () => void,
) {
  await withoutAct(async () => {
    void at.land(n, answer)
    for (let turn = 0; turn < 200 && !taken(); turn += 1)
      await Promise.resolve()
    expect(taken(), 'the queue has the answer').toBe(true)
    then()
  })
  await land()
}

/** `items` of `CURRENT` as a save sends them, with `change` made. */
const saved = (change: (items: SavedItem[]) => SavedItem[]) =>
  change(structuredClone(CURRENT.items))

describe('the Libraries section', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it('draws groups as boxes holding their libraries', async () => {
    server(CURRENT)
    const host = await drawn()
    const section = host.querySelector('section.settings-section')
    expect(
      section?.querySelector('h2.settings-section-title')?.textContent,
    ).toBe('Libraries')
    expect(
      section?.querySelector('.settings-section-description')?.textContent,
    ).toBe(
      'The order and groups of the libraries in your sidebar. Each account arranges its own.',
    )
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(
      [
        ...host.querySelectorAll(
          '.settings-box > ol button[aria-label^="Move "]',
        ),
      ].map((one) => [
        one.tagName,
        one.getAttribute('type'),
        one.getAttribute('aria-label'),
      ]),
    ).toEqual(
      [
        'Manga',
        'Volumes',
        'Raw',
        'comics',
        'Ebooks',
        'Literature',
        'Light Novels',
      ].map((name) => ['BUTTON', 'button', `Move ${name}`]),
    )
    for (const name of ['Manga', 'Ebooks']) {
      const group = handle(host, name).closest('li')
      expect(group?.querySelector('ol')).not.toBeNull()
      expect(box(host, `Rename ${name}`).value).toBe(name)
      expect(group?.contains(box(host, `Rename ${name}`))).toBe(true)
      const remove = group?.querySelector(`button[aria-label="Delete ${name}"]`)
      expect(remove?.textContent).toBe('Delete')
    }
    // A library row holds its handle and its name, and nothing to rename.
    const volumes = handle(host, 'Volumes').closest('li')
    expect(volumes?.textContent).toContain('Volumes')
    expect(volumes?.querySelector('input')).toBeNull()
    expect(box(host, 'New group name')).toBeDefined()
    const add = [...host.querySelectorAll('button')].find(
      (one) => one.textContent === 'New group',
    )
    expect(add?.getAttribute('type')).toBe('submit')
  })

  it('says the arrangement was not loaded where its read fails', async () => {
    server(CURRENT)
    const fetch = vi.mocked(globalThis.fetch)
    const answers = fetch.getMockImplementation()
    fetch.mockImplementation((input, init) =>
      input === ADDRESS
        ? Promise.resolve(new Response(null, { status: 500 }))
        : (answers?.(input, init) ?? Promise.reject(new Error('no server'))),
    )
    const host = await drawn()
    expect(
      [...(host.querySelector('.settings-box')?.children ?? [])].map(
        (one) => one.textContent,
      ),
    ).toEqual(['The arrangement was not loaded: the server answered 500'])
  })

  it('draws the status line, empty, from the first draw, at the section’s foot', async () => {
    server(CURRENT)
    const host = await drawn()
    const status = line(host)
    expect(status.textContent).toBe('')
    expect(status.getAttribute('role')).toBe('status')
    // The sentence its room is kept for is for the eye's layout alone.
    expect(status.nextElementSibling?.getAttribute('aria-hidden')).toBe('true')
    // The polite region follows it, hidden, so the line is the last thing seen.
    const region = status.parentElement?.nextElementSibling
    expect(region?.getAttribute('aria-live')).toBe('polite')
    expect(region?.nextElementSibling).toBeNull()
    expect(said(host)).toBe('')
  })

  it.each([
    ['Space', ' '],
    ['Enter', 'Enter'],
  ])('%s lifts, the arrows step, and it drops', async (_, lift) => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'Volumes'))
    const heard: (string | null | undefined)[] = []
    const taken: boolean[] = []
    taken.push(key(lift))
    heard.push(said(host))
    for (const [n, arrow] of [
      'ArrowUp',
      'ArrowDown',
      'ArrowDown',
      'ArrowDown',
      'ArrowDown',
      'ArrowDown',
    ].entries()) {
      taken.push(key(arrow))
      heard.push(said(host))
      // Each step, its handle has focus, though the step drew the row anew.
      expect(document.activeElement, `focus after step ${n + 1}`).toBe(
        handle(host, 'Volumes'),
      )
      expect(at.puts, `a save after step ${n + 1}`).toEqual([])
      if (arrow === 'ArrowUp')
        expect(order(host)).toEqual([
          'Volumes',
          { group: 'Manga', libraries: ['Raw'] },
          'comics',
          { group: 'Ebooks', libraries: ['Literature'] },
          'Light Novels',
        ])
    }
    expect(at.puts).toEqual([])
    taken.push(key(lift))
    heard.push(said(host))
    expect(heard).toEqual([
      `Volumes lifted, in Manga, 1 of 2. ${LIFT}`,
      'Volumes, top level, first',
      'Volumes, in Manga, 1 of 2',
      'Volumes, in Manga, 2 of 2',
      'Volumes, top level, after Manga',
      'Volumes, top level, after comics',
      'Volumes, in Ebooks, 1 of 2',
      'Volumes dropped, in Ebooks, 1 of 2.',
    ])
    expect(taken).toEqual(Array(8).fill(true))
    expect(document.activeElement).toBe(handle(host, 'Volumes'))
    expect(order(host)).toEqual([
      { group: 'Manga', libraries: ['Raw'] },
      'comics',
      { group: 'Ebooks', libraries: ['Volumes', 'Literature'] },
      'Light Novels',
    ])
    expect(at.puts).toEqual([
      {
        base: CURRENT.revision,
        items: saved((items) => [
          { kind: 'group', id: 7, name: 'Manga', libraries: [12] },
          items[1],
          { kind: 'group', id: 8, name: 'Ebooks', libraries: [11, 13] },
          items[3],
        ]),
      },
    ])
    expect(line(host).textContent).toBe('Saving…')
    await at.accept(0, CURRENT)
    expect(line(host).textContent).toBe('Saved.')
    expect(order(host)).toEqual([
      { group: 'Manga', libraries: ['Raw'] },
      'comics',
      { group: 'Ebooks', libraries: ['Volumes', 'Literature'] },
      'Light Novels',
    ])
  })

  it('leaves the arrows to the page while nothing is lifted', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'Volumes'))
    expect(key('ArrowDown')).toBe(false)
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(said(host)).toBe('')
    expect(at.puts).toEqual([])
  })

  it('drops a row where it was lifted without a save', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowDown')
    key('ArrowUp')
    key(' ')
    expect(said(host)).toBe('comics dropped, top level, after Manga.')
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(at.puts).toEqual([])
    expect(line(host).textContent).toBe('')
  })

  it('Escape puts the row back', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'Volumes'))
    key(' ')
    key('ArrowDown')
    key('ArrowDown')
    expect(order(host)).not.toEqual(CURRENT_ORDER)
    expect(key('Escape')).toBe(true)
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(said(host)).toBe('Volumes put back, in Manga, 1 of 2.')
    expect(document.activeElement).toBe(handle(host, 'Volumes'))
    // Put back, the arrows are the page's again.
    expect(key('ArrowDown')).toBe(false)
    expect(at.puts).toEqual([])
  })

  it('puts a lifted row back when focus leaves it', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'Volumes'))
    key(' ')
    key('ArrowDown')
    key('ArrowDown')
    await act(async () => {
      box(host, 'New group name').focus()
    })
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(said(host)).toBe('Volumes put back, in Manga, 1 of 2.')
    expect(at.puts).toEqual([])
  })

  it('steps a group among the top level alone', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'Ebooks'))
    key('Enter')
    expect(said(host)).toBe(`Ebooks lifted, top level, after comics. ${LIFT}`)
    key('ArrowUp')
    expect(said(host)).toBe('Ebooks, top level, after Manga')
    key('ArrowUp')
    expect(said(host)).toBe('Ebooks, top level, first')
    // At the top, there is no place further up.
    expect(key('ArrowUp')).toBe(true)
    expect(said(host)).toBe('Ebooks, top level, first')
    expect(document.activeElement).toBe(handle(host, 'Ebooks'))
    key('Enter')
    expect(order(host)).toEqual([
      { group: 'Ebooks', libraries: ['Literature'] },
      { group: 'Manga', libraries: ['Volumes', 'Raw'] },
      'comics',
      'Light Novels',
    ])
    expect(at.puts.map((one) => one.items)).toEqual([
      saved((items) => [items[2], items[0], items[1], items[3]]),
    ])
  })

  it('a second drop waits for the first answer', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    await typeInto(box(host, 'New group name'), 'Later')
    await pressEnter(box(host, 'New group name'))
    expect(at.puts).toEqual([
      {
        base: CURRENT.revision,
        items: saved((items) => [
          ...items,
          { kind: 'group', name: 'Later', libraries: [] },
        ]),
      },
    ])
    expect(box(host, 'New group name').value).toBe('')
    focus(handle(host, 'Light Novels'))
    key(' ')
    key('ArrowDown')
    expect(said(host)).toBe('Light Novels, in Later, 1 of 1')
    key(' ')
    expect(order(host).at(-1)).toEqual({
      group: 'Later',
      libraries: ['Light Novels'],
    })
    expect(at.puts).toHaveLength(1)
    // The group's row is the one drawn before its id arrived, not a new one.
    const row = handle(host, 'Later').closest('li')
    const first = await at.accept(0, CURRENT)
    const later = first.items.find(
      (item) => item.kind === 'group' && item.name === 'Later',
    )
    expect(typeof later?.id).toBe('number')
    expect(handle(host, 'Later').closest('li')).toBe(row)
    expect(at.puts).toHaveLength(2)
    expect(at.puts[1]).toEqual({
      base: first.revision,
      items: saved((items) => [
        items[0],
        items[1],
        items[2],
        { kind: 'group', id: later?.id, name: 'Later', libraries: [14] },
      ]),
    })
    expect(line(host).textContent).toBe('Saving…')
    await at.accept(1, first)
    expect(line(host).textContent).toBe('Saved.')
    expect(at.puts).toHaveLength(2)
    expect(handle(host, 'Later').closest('li')).toBe(row)
  })

  it('sends only the latest of the edits made while a save is out', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    key(' ')
    expect(at.puts).toHaveLength(1)
    focus(handle(host, 'Light Novels'))
    key(' ')
    key('ArrowUp')
    key(' ')
    focus(handle(host, 'Light Novels'))
    key(' ')
    key('ArrowUp')
    key(' ')
    expect(at.puts).toHaveLength(1)
    const first = await at.accept(0, CURRENT)
    expect(at.puts).toHaveLength(2)
    expect(at.puts[1]).toEqual({
      base: first.revision,
      items: [
        { kind: 'group', id: 7, name: 'Manga', libraries: [11, 12, 15] },
        { kind: 'group', id: 8, name: 'Ebooks', libraries: [14, 13] },
      ],
    })
    await at.accept(1, first)
    expect(at.puts).toHaveLength(2)
    expect(order(host)).toEqual([
      { group: 'Manga', libraries: ['Volumes', 'Raw', 'comics'] },
      { group: 'Ebooks', libraries: ['Light Novels', 'Literature'] },
    ])
  })

  it('a conflict draws what is current', async () => {
    const older: Arrangement = {
      revision: CURRENT.revision - 1,
      items: [CURRENT.items[1], CURRENT.items[0], ...CURRENT.items.slice(2)],
    }
    const at = server(older)
    const host = await drawn()
    expect(order(host)).toEqual([
      'comics',
      { group: 'Manga', libraries: ['Volumes', 'Raw'] },
      { group: 'Ebooks', libraries: ['Literature'] },
      'Light Novels',
    ])
    focus(handle(host, 'Light Novels'))
    key(' ')
    key('ArrowUp')
    key(' ')
    expect(at.puts.map((one) => one.base)).toEqual([older.revision])
    // A second edit, made of the older arrangement too, waits for the answer.
    key(' ')
    key('ArrowUp')
    key(' ')
    expect(order(host).at(-1)).toEqual({
      group: 'Ebooks',
      libraries: ['Light Novels', 'Literature'],
    })
    expect(at.puts).toHaveLength(1)
    const statusReads = at.reads(STATUS)
    at.holds(CURRENT)
    await at.answer(0, json(CURRENT, 409))
    // Sent on the conflict's revision, it would undo the other device's edit.
    expect(at.puts).toHaveLength(1)
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(line(host).textContent).toBe(
      'These libraries were changed elsewhere, so this shows them as they are now.',
    )
    expect(entryOf(LIBRARY_ARRANGEMENT)?.answer).toEqual(CURRENT)
    expect(at.reads(STATUS)).toBe(statusReads + 1)
    // The next save is made from what the conflict answered.
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    key(' ')
    expect(at.puts.map((one) => one.base)).toEqual([
      older.revision,
      CURRENT.revision,
    ])
  })

  it('a conflict during a lift puts the row back', async () => {
    const older: Arrangement = {
      revision: CURRENT.revision - 1,
      items: [CURRENT.items[1], CURRENT.items[0], ...CURRENT.items.slice(2)],
    }
    const at = server(older)
    const host = await drawn()
    focus(handle(host, 'Light Novels'))
    key(' ')
    key('ArrowUp')
    key(' ')
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowDown')
    expect(said(host)).toBe('comics, in Manga, 1 of 3')
    await at.answer(0, json(CURRENT, 409))
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(document.activeElement).toBe(handle(host, 'comics'))
    expect(said(host)).toBe('comics put back, top level, after Manga.')
    // The lift has ended: the arrows are the page's, and Space lifts anew.
    expect(key('ArrowDown')).toBe(false)
    expect(order(host)).toEqual(CURRENT_ORDER)
    key(' ')
    expect(said(host)).toBe(`comics lifted, top level, after Manga. ${LIFT}`)
    expect(at.puts).toHaveLength(1)
  })

  it.each([
    ['a 500', () => new Response('boom', { status: 500 })],
    ['a network failure', () => new TypeError('Failed to fetch')],
  ])(
    'a failed save keeps the last stored arrangement: %s',
    async (_, failure) => {
      const at = server(CURRENT)
      const host = await drawn()
      focus(handle(host, 'comics'))
      key(' ')
      key('ArrowUp')
      key(' ')
      // A second edit, waiting for the first answer, is dropped with it.
      focus(handle(host, 'Light Novels'))
      key(' ')
      key('ArrowUp')
      key(' ')
      expect(at.puts).toHaveLength(1)
      await at.answer(0, failure())
      expect(order(host)).toEqual(CURRENT_ORDER)
      expect(line(host).textContent).toBe('This change was not saved.')
      expect(at.puts).toHaveLength(1)
      expect(entryOf(LIBRARY_ARRANGEMENT)?.answer).toEqual(CURRENT)
    },
  )

  it('a refused save keeps the last stored arrangement and says why', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    key(' ')
    await at.answer(
      0,
      new Response('no group 9', {
        status: 400,
        headers: { 'content-type': 'text/plain' },
      }),
    )
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(line(host).textContent).toBe(
      'This change was not saved: no group 9.',
    )
  })

  it('a failure after a stored save draws what that save stored', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    key(' ')
    await at.accept(0, CURRENT)
    const stored = [
      { group: 'Manga', libraries: ['Volumes', 'Raw', 'comics'] },
      { group: 'Ebooks', libraries: ['Literature'] },
      'Light Novels',
    ]
    expect(order(host)).toEqual(stored)
    focus(handle(host, 'Light Novels'))
    key(' ')
    key('ArrowUp')
    key(' ')
    await at.answer(1, new Response('boom', { status: 500 }))
    expect(order(host)).toEqual(stored)
  })

  it.each([
    'a name of white space alone',
    'names that differ only in ASCII case',
    'a name over a hundred characters',
  ])('a name is checked before it is sent: %s', async (name) => {
    const { sent, answer } = refusedName(name)
    const at = server(CURRENT)
    const host = await drawn()
    await typeInto(box(host, 'New group name'), sent)
    await submit(box(host, 'New group name').form as HTMLFormElement)
    expect(line(host).textContent).toBe(answer)
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(at.puts).toEqual([])
  })

  it('says a refused name until the saves next move on', async () => {
    const { sent, answer } = refusedName('a name of white space alone')
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    key(' ')
    expect(line(host).textContent).toBe('Saving…')
    await typeInto(box(host, 'New group name'), sent)
    await submit(box(host, 'New group name').form as HTMLFormElement)
    expect(line(host).textContent).toBe(answer)
    await at.accept(0, CURRENT)
    expect(line(host).textContent).toBe('Saved.')
  })

  it('a rename is checked before it is sent', async () => {
    const { sent, answer } = refusedName('names that differ only in ASCII case')
    const at = server(CURRENT)
    const host = await drawn()
    const rename = box(host, 'Rename Ebooks')
    focus(rename)
    await typeInto(rename, sent)
    await pressEnter(rename)
    expect(line(host).textContent).toBe(answer)
    expect(at.puts).toEqual([])
    // Left with the name still refused, the box shows the stored name again.
    await act(async () => {
      rename.blur()
    })
    expect(rename.value).toBe('Ebooks')
    expect(at.puts).toEqual([])
  })

  it('refuses a group past the most a save holds', async () => {
    const { limit, answer } = contract.saves.group_count
    const full: Arrangement = {
      revision: CURRENT.revision,
      items: Array.from({ length: limit }, (_, n) => ({
        kind: 'group' as const,
        id: n + 1,
        name: String(n + 1),
        libraries: [],
      })),
    }
    const at = server(full)
    const host = await drawn()
    await typeInto(box(host, 'New group name'), 'One more')
    await submit(box(host, 'New group name').form as HTMLFormElement)
    expect(line(host).textContent).toBe(answer)
    expect(at.puts).toEqual([])
  })

  it('deleting a group leaves its libraries where it was', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    const remove = host.querySelector<HTMLButtonElement>(
      'button[aria-label="Delete Manga"]',
    )
    focus(remove as HTMLButtonElement)
    await flush(() => remove?.click())
    expect(order(host)).toEqual([
      'Volumes',
      'Raw',
      'comics',
      { group: 'Ebooks', libraries: ['Literature'] },
      'Light Novels',
    ])
    expect(at.puts).toEqual([
      {
        base: CURRENT.revision,
        items: saved((items) => [
          { kind: 'library', id: 11 },
          { kind: 'library', id: 12 },
          ...items.slice(1),
        ]),
      },
    ])
    expect(document.activeElement).toBe(handle(host, 'Volumes'))
  })

  it('a rename saves on Enter, and Escape restores it', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    const manga = box(host, 'Rename Manga')
    focus(manga)
    await typeInto(manga, 'Comics and manga ')
    expect(at.puts).toEqual([])
    await pressEnter(manga)
    expect(at.puts).toEqual([
      {
        base: CURRENT.revision,
        items: saved((items) => [
          {
            kind: 'group',
            id: 7,
            name: 'Comics and manga',
            libraries: [11, 12],
          },
          ...items.slice(1),
        ]),
      },
    ])
    expect(box(host, 'Rename Comics and manga').value).toBe('Comics and manga')
    expect(handle(host, 'Comics and manga')).toBeDefined()
    const ebooks = box(host, 'Rename Ebooks')
    focus(ebooks)
    await typeInto(ebooks, 'Books')
    focus(ebooks)
    expect(key('Escape')).toBe(true)
    expect(ebooks.value).toBe('Ebooks')
    await act(async () => {
      ebooks.blur()
    })
    expect(at.puts).toHaveLength(1)
  })

  it('a rename saves as the box is left, and only when it changed', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    const ebooks = box(host, 'Rename Ebooks')
    focus(ebooks)
    await act(async () => {
      ebooks.blur()
    })
    expect(at.puts).toEqual([])
    focus(ebooks)
    await typeInto(ebooks, 'Books')
    await act(async () => {
      ebooks.blur()
    })
    expect(at.puts.map((one) => one.items[2])).toEqual([
      { kind: 'group', id: 8, name: 'Books', libraries: [13] },
    ])
  })

  it('a save refreshes the sidebar', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    key(' ')
    const before = at.reads(STATUS)
    await at.accept(0, CURRENT)
    expect(at.reads(STATUS)).toBe(before + 1)
    expect(entryOf(LIBRARY_ARRANGEMENT)?.answer?.revision).toBe(
      CURRENT.revision + 1,
    )
  })

  it('leaves a newer arrangement read undrawn while a save is out', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    key(' ')
    const dropped = order(host)
    at.holds({
      revision: CURRENT.revision + 1,
      items: [CURRENT.items[3], ...CURRENT.items.slice(0, 3)],
    })
    await act(async () => {
      await invalidate(LIBRARY_ARRANGEMENT)
    })
    await land()
    expect(order(host)).toEqual(dropped)
  })

  it('draws a newer arrangement read while no save is out', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    const newer: Arrangement = {
      revision: CURRENT.revision + 1,
      items: [CURRENT.items[3], ...CURRENT.items.slice(0, 3)],
    }
    at.holds(newer)
    await act(async () => {
      await invalidate(LIBRARY_ARRANGEMENT)
    })
    await land()
    expect(order(host)).toEqual([
      'Light Novels',
      { group: 'Manga', libraries: ['Volumes', 'Raw'] },
      'comics',
      { group: 'Ebooks', libraries: ['Literature'] },
    ])
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    key(' ')
    expect(at.puts.map((one) => one.base)).toEqual([newer.revision])
  })

  // An administrator's change to the libraries moves no revision.
  it.each([
    ['added', 3, 4],
    ['removed', 4, 3],
  ])(
    'draws a library %s since the last visit, the revision the same',
    async (_, then, now) => {
      const holding = (items: number): Arrangement => ({
        revision: CURRENT.revision,
        items: CURRENT.items.slice(0, items),
      })
      const at = server(holding(then))
      const visit = await drawn()
      expect(order(visit)).toEqual(CURRENT_ORDER.slice(0, then))
      unmount(visit)
      at.holds(holding(now))
      const host = await drawn()
      expect(order(host)).toEqual(CURRENT_ORDER.slice(0, now))
    },
  )

  it('leaves an older arrangement read undrawn', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    at.holds({
      revision: CURRENT.revision - 1,
      items: CURRENT.items.toReversed(),
    })
    await act(async () => {
      await invalidate(LIBRARY_ARRANGEMENT)
    })
    await land()
    expect(order(host)).toEqual(CURRENT_ORDER)
  })

  it('drops an edit made from rows a conflict has replaced, though not yet on screen', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    raise(host, 'comics')
    focus(handle(host, 'Light Novels'))
    key(' ')
    key('ArrowUp')
    const theirs: Arrangement = {
      revision: CURRENT.revision + 1,
      items: CURRENT.items.toReversed(),
    }
    at.holds(theirs)
    await beforeItIsDrawn(
      at,
      0,
      json(theirs, 409),
      () => entryOf(LIBRARY_ARRANGEMENT)?.answer?.revision === theirs.revision,
      () => {
        // The fixture tells: the row is still drawn lifted, so Space drops it.
        expect(host.querySelector('.arrangement-lifted')).not.toBeNull()
        handle(host, 'Light Novels').dispatchEvent(
          new KeyboardEvent('keydown', { key: ' ', bubbles: true }),
        )
      },
    )
    expect(at.puts.map((one) => one.base)).toEqual([CURRENT.revision])
    expect(order(host)).toEqual(CURRENT_ORDER.toReversed())
    expect(line(host).textContent).toBe(
      'These libraries were changed elsewhere, so this shows them as they are now.',
    )
    // The next edit is made from what is drawn, and is saved.
    raise(host, 'comics')
    expect(at.puts.map((one) => one.base)).toEqual([
      CURRENT.revision,
      theirs.revision,
    ])
  })

  it('says so of an edit made from rows a newer read has replaced', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'Light Novels'))
    key(' ')
    key('ArrowUp')
    const theirs: Arrangement = {
      revision: CURRENT.revision + 1,
      items: CURRENT.items.toReversed(),
    }
    at.holds(theirs)
    await withoutAct(async () => {
      await invalidate(LIBRARY_ARRANGEMENT)
      // The page is handed the read, and hands it to the queue, before the
      // rows are drawn from it.
      for (let turn = 0; turn < 50; turn += 1) await Promise.resolve()
      expect(host.querySelector('.arrangement-lifted')).not.toBeNull()
      handle(host, 'Light Novels').dispatchEvent(
        new KeyboardEvent('keydown', { key: ' ', bubbles: true }),
      )
    })
    await land()
    expect(at.puts).toEqual([])
    expect(order(host)).toEqual(CURRENT_ORDER.toReversed())
    expect(line(host).textContent).toBe(
      'These libraries were changed elsewhere, so this shows them as they are now.',
    )
  })

  it('keeps an edit made as an answer that only gives an id lands', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    await typeInto(box(host, 'New group name'), 'Later')
    await pressEnter(box(host, 'New group name'))
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    const first = stores(CURRENT, at.puts[0])
    at.holds(first)
    await beforeItIsDrawn(
      at,
      0,
      json(first),
      () => entryOf(LIBRARY_ARRANGEMENT)?.answer?.revision === first.revision,
      () => {
        handle(host, 'comics').dispatchEvent(
          new KeyboardEvent('keydown', { key: ' ', bubbles: true }),
        )
      },
    )
    expect(at.puts[1]).toEqual({
      base: first.revision,
      items: [
        { kind: 'group', id: 7, name: 'Manga', libraries: [11, 12, 15] },
        ...first.items.slice(2),
      ],
    })
  })

  describe('as its account signs out', () => {
    const READER: Me = {
      user_id: 2,
      admin: false,
      can_download: false,
      can_stream: true,
      can_stamp: false,
    }

    /** The section behind the sign-in gate, with a way out of it. */
    async function signedIn() {
      function Page() {
        const gate = useGate()
        return (
          <>
            <button type="button" id="out" onClick={() => gate?.signOut()} />
            <LibraryArrangementSection />
          </>
        )
      }
      const host = mount(
        <Gate initialAccount={READER}>
          <Page />
        </Gate>,
      )
      await land()
      return host
    }

    it.each([
      [
        'by Sign out',
        async (host: HTMLElement) =>
          host.querySelector<HTMLElement>('#out')?.click(),
      ],
      [
        'by a 401',
        async () => {
          alsoAnswers(/about/, async () => new Response(null, { status: 401 }))
          await getJson('/api/about').catch(() => undefined)
        },
      ],
    ])(
      'sends no waiting save, and keeps nothing of a later answer: %s',
      async (_, signOut) => {
        const at = server(CURRENT)
        const host = await signedIn()
        raise(host, 'comics')
        raise(host, 'Light Novels')
        expect(at.puts).toHaveLength(1)
        await act(async () => {
          await signOut(host)
        })
        // The fixture tells: the gate has taken the section away.
        expect(host.querySelector('.arrangement')).toBeNull()
        await at.accept(0, CURRENT)
        expect(at.puts).toHaveLength(1)
        expect(entryOf(LIBRARY_ARRANGEMENT)).toBeUndefined()
        expect(entryOf(LIBRARY_STATUS)).toBeUndefined()
      },
    )

    it('leaves the next account’s page alone as a late failure lands', async () => {
      const at = server(CURRENT)
      const host = await signedIn()
      raise(host, 'comics')
      act(() => host.querySelector<HTMLElement>('#out')?.click())
      const next = await drawn()
      const reads = [at.reads(ADDRESS), at.reads(STATUS)]
      await at.answer(0, new Response('boom', { status: 500 }))
      expect([at.reads(ADDRESS), at.reads(STATUS)]).toEqual(reads)
      expect(order(next)).toEqual(CURRENT_ORDER)
      expect(line(next).textContent).toBe('')
    })
  })

  describe('a group’s pages kept from before an edit', () => {
    /** An answer with nothing in it, whichever of the reads asks. */
    const EMPTY = {
      series: [],
      unfiled: [],
      continuing: [],
      added: [],
      read: [],
    }

    it.each([
      ['stored', 200],
      ['met by a conflict', 409],
      ['answered by neither', 500],
    ])('are stale once it is %s, and a library’s are not', async (_, code) => {
      const at = server(CURRENT)
      alsoAnswers(/^\/api\/library\/(series|home|search)/, async () =>
        json(EMPTY),
      )
      const group = [
        gridRead({ group: 7 }),
        homeRead({ group: 7 }),
        searchRead('moon', { group: 7 }),
        seriesRead(5, { group: 7 }),
      ]
      const others = [
        gridRead(undefined),
        gridRead({ library: 11 }),
        searchRead('group=7', { library: 11 }),
        seriesRead(5),
      ]
      await act(async () => {
        await readSet([...group, ...others])
      })
      const stale = (reads: typeof group | typeof others) =>
        reads.map((one) => entryOf<unknown>(one)?.stale)
      expect(stale([...group, ...others])).toEqual(Array(8).fill(false))
      const host = await drawn()
      raise(host, 'comics')
      await at.answer(0, json(stores(CURRENT, at.puts[0]), code))
      expect(stale(group)).toEqual(Array(4).fill(true))
      expect(stale(others)).toEqual(Array(4).fill(false))
    })

    it('are not what its page opens on', async () => {
      const at = server(CURRENT)
      const card = (id: number, title: string) => ({
        id,
        title,
        works: 2,
        editions: 2,
        aligned: 0,
        added: id,
        unread: 2,
        cover: null,
      })
      const answer = { ...EMPTY, series: [card(1, 'Before the edit')] }
      let asked = deferred<Response>()
      asked.resolve(json(answer))
      alsoAnswers(/^\/api\/library\/(series|home)\?group=7/, async () =>
        (await asked.promise).clone(),
      )
      const page = () =>
        mount(
          <MemoryRouter initialEntries={['/?group=7']}>
            <Library />
          </MemoryRouter>,
        )
      const before = page()
      await land()
      // The fixture tells: the page draws the series it is answered.
      expect(before.textContent).toContain('Before the edit')
      unmount(before)
      const host = await drawn()
      raise(host, 'comics')
      await at.accept(0, CURRENT)
      unmount(host)
      asked = deferred<Response>()
      const after = page()
      await land()
      expect(after.textContent).not.toContain('Before the edit')
      await act(async () => {
        asked.resolve(json({ ...EMPTY, series: [card(2, 'After the edit')] }))
      })
      await land()
      expect(after.textContent).toContain('After the edit')
    })
  })

  describe('after a save that failed', () => {
    const failures = [
      ['a 500', () => new Response('boom', { status: 500 })],
      ['a network failure', () => new TypeError('Failed to fetch')],
    ] as const

    it.each(failures)(
      'draws as it stands a change stored though its answer was lost: %s',
      async (_, failure) => {
        const at = server(CURRENT)
        const host = await drawn()
        raise(host, 'comics')
        const stored = stores(CURRENT, at.puts[0])
        const reads = at.reads(STATUS)
        at.holds(stored)
        await at.answer(0, failure())
        expect(order(host)).toEqual([
          { group: 'Manga', libraries: ['Volumes', 'Raw', 'comics'] },
          ...CURRENT_ORDER.slice(2),
        ])
        expect(line(host).textContent).toBe('Saved.')
        expect(at.reads(STATUS)).toBe(reads + 1)
        raise(host, 'Light Novels')
        expect(at.puts.at(-1)?.base).toBe(stored.revision)
      },
    )

    it('says a new group is stored, which only then has an id', async () => {
      const at = server(CURRENT)
      const host = await drawn()
      await typeInto(box(host, 'New group name'), 'Later')
      await pressEnter(box(host, 'New group name'))
      at.holds(stores(CURRENT, at.puts[0]))
      await at.answer(0, new TypeError('Failed to fetch'))
      expect(order(host).at(-1)).toEqual({ group: 'Later', libraries: [] })
      expect(line(host).textContent).toBe('Saved.')
    })

    it('says so still where a second change was waiting, and dropped with it', async () => {
      const at = server(CURRENT)
      const host = await drawn()
      raise(host, 'comics')
      raise(host, 'Light Novels')
      at.holds(stores(CURRENT, at.puts[0]))
      await at.answer(0, new Response('boom', { status: 500 }))
      expect(order(host)[0]).toEqual({
        group: 'Manga',
        libraries: ['Volumes', 'Raw', 'comics'],
      })
      expect(line(host).textContent).toBe('This change was not saved.')
    })

    it('does not call saved a second change dropped before the first’s failure is drawn', async () => {
      const at = server(CURRENT)
      const host = await drawn()
      raise(host, 'comics')
      focus(handle(host, 'Light Novels'))
      key(' ')
      key('ArrowUp')
      at.holds(stores(CURRENT, at.puts[0]))
      const reads = at.reads(ADDRESS)
      await beforeItIsDrawn(
        at,
        0,
        new Response('boom', { status: 500 }),
        () => at.reads(ADDRESS) > reads,
        () => {
          // The fixture tells: the row is still drawn lifted, so Space drops it.
          expect(host.querySelector('.arrangement-lifted')).not.toBeNull()
          handle(host, 'Light Novels').dispatchEvent(
            new KeyboardEvent('keydown', { key: ' ', bubbles: true }),
          )
        },
      )
      expect(at.puts).toHaveLength(1)
      // The read has landed: the first change is drawn as it was stored.
      expect(order(host)).toEqual([
        { group: 'Manga', libraries: ['Volumes', 'Raw', 'comics'] },
        ...CURRENT_ORDER.slice(2),
      ])
      expect(line(host).textContent).toBe(
        'These libraries were changed elsewhere, so this shows them as they are now.',
      )
    })

    it('draws another device’s change, its own still not saved', async () => {
      const at = server(CURRENT)
      const host = await drawn()
      raise(host, 'comics')
      const theirs = {
        revision: CURRENT.revision + 1,
        items: CURRENT.items.toReversed(),
      }
      // Read while the save was out, so the read after it changes nothing
      // the page was handed.
      at.holds(theirs)
      await act(async () => {
        await invalidate(LIBRARY_ARRANGEMENT)
      })
      await at.answer(0, new Response('boom', { status: 500 }))
      expect(order(host)).toEqual(CURRENT_ORDER.toReversed())
      expect(line(host).textContent).toBe('This change was not saved.')
    })

    it('reads nothing again where the server refused it', async () => {
      const at = server(CURRENT)
      const host = await drawn()
      raise(host, 'comics')
      const reads = at.reads(ADDRESS)
      await at.answer(0, new Response('no group 9', { status: 400 }))
      expect(at.reads(ADDRESS)).toBe(reads)
    })
  })

  it.each([
    ['Enter', { isComposing: true }],
    ['Enter', { keyCode: 229 }],
    ['Escape', { isComposing: true }],
    ['Escape', { keyCode: 229 }],
  ])(
    'leaves the %s that ends a composition to the input method: %o',
    async (name, marked) => {
      const at = server(CURRENT)
      const host = await drawn()
      const manga = box(host, 'Rename Manga')
      focus(manga)
      await typeInto(manga, '漫画')
      const event = new KeyboardEvent('keydown', {
        key: name,
        bubbles: true,
        cancelable: true,
        ...marked,
      })
      act(() => {
        manga.dispatchEvent(event)
      })
      expect(event.defaultPrevented).toBe(false)
      expect(at.puts).toEqual([])
      expect(manga.value).toBe('漫画')
      // The next one is the box's own.
      key('Enter')
      expect(at.puts.map((one) => one.items[0])).toEqual([
        { kind: 'group', id: 7, name: '漫画', libraries: [11, 12] },
      ])
    },
  )

  describe('a handle clicked with no press before it, as some screen readers do', () => {
    /** `detail` is 0 from a script or a button's default, 1 from a tap. */
    const click = (el: HTMLElement, detail = 0) =>
      act(() => {
        el.dispatchEvent(
          new MouseEvent('click', { bubbles: true, cancelable: true, detail }),
        )
      })

    it.each([0, 1])(
      'lifts the row, and drops it (detail %i)',
      async (detail) => {
        const at = server(CURRENT)
        const host = await drawn()
        click(handle(host, 'comics'), detail)
        expect(said(host)).toBe(
          `comics lifted, top level, after Manga. ${LIFT}`,
        )
        expect(document.activeElement).toBe(handle(host, 'comics'))
        key('ArrowUp')
        expect(at.puts).toEqual([])
        click(handle(host, 'comics'), detail)
        expect(said(host)).toBe('comics dropped, in Manga, 3 of 3.')
        expect(host.querySelector('.arrangement-lifted')).toBeNull()
        expect(at.puts).toHaveLength(1)
      },
    )

    it('puts back another row that was lifted', async () => {
      const at = server(CURRENT)
      const host = await drawn()
      focus(handle(host, 'Volumes'))
      key(' ')
      key('ArrowUp')
      click(handle(host, 'comics'))
      await land()
      expect(order(host)).toEqual(CURRENT_ORDER)
      expect(said(host)).toBe(`comics lifted, top level, after Manga. ${LIFT}`)
      expect(nameOf(host.querySelector('.arrangement-lifted button'))).toBe(
        'comics',
      )
      expect(at.puts).toEqual([])
    })

    it('lifts the row as leaving an edited name saves it', async () => {
      const at = server(CURRENT)
      const host = await drawn()
      focus(box(host, 'Rename Manga'))
      await typeInto(box(host, 'Rename Manga'), 'Comics')
      click(handle(host, 'comics'))
      await land()
      expect(at.puts.map((one) => one.items[0])).toEqual([
        { kind: 'group', id: 7, name: 'Comics', libraries: [11, 12] },
      ])
      expect(said(host)).toBe(`comics lifted, top level, after Comics. ${LIFT}`)
      expect(host.querySelector('.arrangement-lifted')).not.toBeNull()
    })
  })

  it('a conflict that takes a lifted row away gives focus to what stands there', async () => {
    const at = server(CURRENT)
    const host = await drawn()
    focus(handle(host, 'Light Novels'))
    key(' ')
    key('ArrowUp')
    key(' ')
    focus(handle(host, 'Manga'))
    key(' ')
    key('ArrowDown')
    const without: Arrangement = {
      revision: CURRENT.revision + 1,
      items: [
        { kind: 'library', id: 11 },
        { kind: 'library', id: 12 },
        ...CURRENT.items.slice(1),
      ],
    }
    at.holds(without)
    await at.answer(0, json(without, 409))
    expect(order(host)).toEqual(['Volumes', 'Raw', ...CURRENT_ORDER.slice(1)])
    expect(document.activeElement).toBe(handle(host, 'Volumes'))
    expect(said(host)).toBe('Manga let go: it is no longer in the arrangement.')
    expect(key('ArrowDown')).toBe(false)
    expect(at.puts).toHaveLength(1)
  })

  describe('a refusal on the status line', () => {
    const refused = refusedName('names that differ only in ASCII case')

    /** The section with a refusal shown, and a button outside it. */
    async function refusing() {
      const at = server(CURRENT)
      const host = await drawn()
      const outside = document.createElement('button')
      document.body.append(outside)
      onTestFinished(() => outside.remove())
      return { at, host, outside }
    }

    it('goes when focus leaves the section, and not before', async () => {
      const { host, outside } = await refusing()
      const name = box(host, 'New group name')
      focus(name)
      await typeInto(name, refused.sent)
      await submit(name.form as HTMLFormElement)
      expect(line(host).textContent).toBe(refused.answer)
      // From the form to the list, and within the list: still the section.
      focus(handle(host, 'comics'))
      expect(line(host).textContent).toBe(refused.answer)
      focus(handle(host, 'Volumes'))
      expect(line(host).textContent).toBe(refused.answer)
      focus(outside)
      expect(line(host).textContent).toBe('')
      focus(name)
      await submit(name.form as HTMLFormElement)
      expect(line(host).textContent).toBe(refused.answer)
      focus(outside)
      expect(line(host).textContent).toBe('')
    })

    it('leaves what the saves last said in its place', async () => {
      const { at, host, outside } = await refusing()
      focus(handle(host, 'comics'))
      key(' ')
      key('ArrowUp')
      key(' ')
      await at.accept(0, CURRENT)
      const name = box(host, 'New group name')
      focus(name)
      await typeInto(name, refused.sent)
      await submit(name.form as HTMLFormElement)
      expect(line(host).textContent).toBe(refused.answer)
      focus(outside)
      expect(line(host).textContent).toBe('Saved.')
    })

    it('gives way to another that leaving the section raises', async () => {
      const { at, host, outside } = await refusing()
      const blank = refusedName('a name of white space alone')
      const rename = box(host, 'Rename Ebooks')
      focus(rename)
      await typeInto(rename, refused.sent)
      await pressEnter(rename)
      expect(line(host).textContent).toBe(refused.answer)
      await typeInto(rename, blank.sent)
      focus(outside)
      expect(rename.value).toBe('Ebooks')
      expect(line(host).textContent).toBe(blank.answer)
      expect(at.puts).toEqual([])
    })

    it('stays where leaving the section raises it again', async () => {
      const { host, outside } = await refusing()
      const rename = box(host, 'Rename Ebooks')
      focus(rename)
      await typeInto(rename, refused.sent)
      await pressEnter(rename)
      expect(line(host).textContent).toBe(refused.answer)
      focus(outside)
      expect(rename.value).toBe('Ebooks')
      expect(line(host).textContent).toBe(refused.answer)
    })

    it.each([
      ['a name taken', refused],
      ['no name', refusedName('a name of white space alone')],
    ])(
      'is said each time leaving the section raises it: %s',
      async (_, one) => {
        const { at, host, outside } = await refusing()
        // So that a refusal gone in silence would leave the saves' last word.
        focus(handle(host, 'comics'))
        key(' ')
        key('ArrowUp')
        key(' ')
        await at.accept(0, CURRENT)
        expect(line(host).textContent).toBe('Saved.')
        const rename = box(host, 'Rename Ebooks')
        for (const time of ['first', 'second', 'third']) {
          focus(rename)
          await typeInto(rename, one.sent)
          focus(outside)
          expect(rename.value, time).toBe('Ebooks')
          expect(line(host).textContent, time).toBe(one.answer)
        }
        expect(at.puts).toHaveLength(1)
      },
    )

    it('goes where the refused name was let go before the section is left', async () => {
      const { host, outside } = await refusing()
      const rename = box(host, 'Rename Ebooks')
      focus(rename)
      await typeInto(rename, refused.sent)
      await pressEnter(rename)
      expect(line(host).textContent).toBe(refused.answer)
      key('Escape')
      expect(rename.value).toBe('Ebooks')
      focus(outside)
      expect(line(host).textContent).toBe('')
    })

    it('is said again where the saves had since taken its place', async () => {
      const { at, host, outside } = await refusing()
      focus(handle(host, 'comics'))
      key(' ')
      key('ArrowUp')
      key(' ')
      const rename = box(host, 'Rename Ebooks')
      focus(rename)
      await typeInto(rename, refused.sent)
      await pressEnter(rename)
      expect(line(host).textContent).toBe(refused.answer)
      await at.accept(0, CURRENT)
      expect(line(host).textContent).toBe('Saved.')
      focus(outside)
      expect(rename.value).toBe('Ebooks')
      expect(line(host).textContent).toBe(refused.answer)
    })

    // Nothing else says why the name went back to what it was.
    it('is said where leaving the section is what raised it', async () => {
      const { at, host, outside } = await refusing()
      const rename = box(host, 'Rename Ebooks')
      focus(rename)
      await typeInto(rename, refused.sent)
      focus(outside)
      expect(rename.value).toBe('Ebooks')
      expect(line(host).textContent).toBe(refused.answer)
      expect(at.puts).toEqual([])
    })

    // A screen reader is given a live region's changes, not what it holds, so
    // the same words again have to be a change to it (O966). `textContent` is
    // the same either way.
    describe('the same words again', () => {
      /**
       * Does `again`, which raises the refusal shown once more, and holds that
       * it changed the line, in place and to the same words.
       */
      async function changesTheLine(
        host: HTMLElement,
        again: () => Promise<void>,
      ) {
        const region = line(host)
        expect(region.textContent).toBe(refused.answer)
        const changes = changesIn(region)
        await again()
        const count = changes()
        expect(line(host)).toBe(region)
        expect(region.textContent).toBe(refused.answer)
        expect(count).toBeGreaterThan(0)
      }

      it('changes the line for a rename refused by Enter, then by Enter again', async () => {
        const { host } = await refusing()
        const rename = box(host, 'Rename Ebooks')
        focus(rename)
        await typeInto(rename, refused.sent)
        await pressEnter(rename)
        await changesTheLine(host, () => pressEnter(rename))
      })

      it('changes the line for a rename refused by Enter, then by leaving the section', async () => {
        const { host, outside } = await refusing()
        const rename = box(host, 'Rename Ebooks')
        focus(rename)
        await typeInto(rename, refused.sent)
        await pressEnter(rename)
        await changesTheLine(host, async () => focus(outside))
      })

      it('changes the line for a rename refused by leaving the box, then typed and left again', async () => {
        const { host } = await refusing()
        const rename = box(host, 'Rename Ebooks')
        const leave = async () => {
          focus(rename)
          await typeInto(rename, refused.sent)
          focus(handle(host, 'comics'))
          expect(rename.value).toBe('Ebooks')
        }
        await leave()
        await changesTheLine(host, leave)
      })

      it('changes the line for a new group’s name refused, then sent again', async () => {
        const { host } = await refusing()
        const name = box(host, 'New group name')
        focus(name)
        await typeInto(name, refused.sent)
        await submit(name.form as HTMLFormElement)
        await changesTheLine(host, () => submit(name.form as HTMLFormElement))
      })

      it('leaves the line alone while the refused name is typed on', async () => {
        const { host } = await refusing()
        const name = box(host, 'New group name')
        focus(name)
        await typeInto(name, refused.sent)
        await submit(name.form as HTMLFormElement)
        expect(line(host).textContent).toBe(refused.answer)
        const changes = changesIn(line(host))
        await typeInto(name, `${refused.sent}s`)
        expect(changes()).toBe(0)
        expect(line(host).textContent).toBe(refused.answer)
      })
    })
  })
})

/** The height `laidOut` gives each row's own line, and a group's foot. */
const LINE = 40
const FOOT = 10

/**
 * A layout for the arrangement drawn, which jsdom has none of: each row's
 * own line one under the last, no gap between them, and a group as tall as
 * its lines and a foot below them. Where a drop lands in a real layout is
 * `LibraryArrangement.browser.test.tsx`'s.
 */
function laidOut(host: HTMLElement) {
  vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(
    function (this: HTMLElement) {
      const lines = [...host.querySelectorAll('.arrangement-row')]
      const groups = [...host.querySelectorAll('.arrangement-group')]
      const own = lines.filter((line) => this.contains(line))
      const first = lines.indexOf(own[0])
      const feet = (upTo: Element) =>
        groups.filter(
          (group) =>
            !group.contains(upTo) &&
            group.compareDocumentPosition(upTo) &
              Node.DOCUMENT_POSITION_FOLLOWING,
        ).length * FOOT
      const top = own.length === 0 ? 0 : first * LINE + feet(own[0])
      const foot = groups.filter((group) => this.contains(group)).length * FOOT
      const height = own.length * LINE + foot
      return {
        left: 0,
        top,
        width: 300,
        height,
        bottom: top + height,
      } as DOMRect
    },
  )
}

/** A pointer event on `on`, as a primary pointer with its button down sends it. */
function pointer(
  type: string,
  on: Element,
  y: number,
  init: PointerEventInit = {},
) {
  act(() => {
    on.dispatchEvent(
      new PointerEvent(type, {
        bubbles: true,
        cancelable: true,
        pointerId: 1,
        isPrimary: true,
        button: 0,
        buttons: type === 'pointerup' ? 0 : 1,
        clientX: 10,
        clientY: y,
        ...init,
      }),
    )
  })
}

const dragged = (host: HTMLElement) =>
  nameOf(host.querySelector('.arrangement-dragged button'))

describe('a row dragged in the Libraries section', () => {
  afterEach(() => {
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
  })

  /** The middle of Light Novels' line, the list's last, and one in Ebooks. */
  const LIGHT_NOVELS = 6.5 * LINE + 2 * FOOT
  const FIRST_IN_EBOOKS = 5.5 * LINE + FOOT

  async function ready() {
    const at = server(CURRENT)
    const host = await drawn()
    laidOut(host)
    return { at, host }
  }

  it('lands where it is let go, saved once and said', async () => {
    const { at, host } = await ready()
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, LIGHT_NOVELS - 20)
    expect(dragged(host)).toBe('Light Novels')
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    const room = host.querySelector('.arrangement-placeholder')
    expect(room?.closest('.arrangement-group')).toBe(
      handle(host, 'Ebooks').closest('li'),
    )
    expect(at.puts).toEqual([])
    pointer('pointerup', grip, FIRST_IN_EBOOKS)
    expect(host.querySelector('.arrangement-placeholder')).toBeNull()
    expect(dragged(host)).toBeUndefined()
    expect(order(host)).toEqual([
      ...CURRENT_ORDER.slice(0, 2),
      { group: 'Ebooks', libraries: ['Light Novels', 'Literature'] },
    ])
    expect(said(host)).toBe('Light Novels dropped, in Ebooks, 1 of 2.')
    expect(document.activeElement).toBe(handle(host, 'Light Novels'))
    expect(at.puts).toEqual([
      {
        base: CURRENT.revision,
        items: saved((items) => [
          items[0],
          items[1],
          { kind: 'group', id: 8, name: 'Ebooks', libraries: [14, 13] },
        ]),
      },
    ])
  })

  it('let go where it was, saves nothing', async () => {
    const { at, host } = await ready()
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    pointer('pointermove', grip, LIGHT_NOVELS)
    pointer('pointerup', grip, LIGHT_NOVELS)
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(said(host)).toBe('Light Novels dropped, top level, after Ebooks.')
    expect(at.puts).toEqual([])
  })

  it('a press that goes nowhere is a click, and leaves the keys their lift', async () => {
    const { at, host } = await ready()
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, LIGHT_NOVELS - 2)
    expect(dragged(host)).toBeUndefined()
    pointer('pointerup', grip, LIGHT_NOVELS - 2)
    // Let go, the press is over: no move takes the row up any more.
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    expect(dragged(host)).toBeUndefined()
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(said(host)).toBe('')
    expect(at.puts).toEqual([])
    focus(grip)
    key(' ')
    expect(said(host)).toBe(
      `Light Novels lifted, top level, after Ebooks. ${LIFT}`,
    )
  })

  it.each([
    ['a button other than the primary', { button: 2, buttons: 2 }],
    ['a pointer other than the primary', { pointerId: 2, isPrimary: false }],
  ])('%s drags nothing', async (_, init) => {
    const { at, host } = await ready()
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS, init)
    pointer('pointermove', grip, FIRST_IN_EBOOKS, { ...init, buttons: 1 })
    expect(dragged(host)).toBeUndefined()
    pointer('pointerup', grip, FIRST_IN_EBOOKS, { ...init, buttons: 0 })
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(at.puts).toEqual([])
  })

  it('a second pointer neither moves the row, drops it nor takes up another', async () => {
    const { at, host } = await ready()
    const grip = handle(host, 'Light Novels')
    const other = handle(host, 'comics')
    // A mouse beside a finger: each is its own kind's primary pointer.
    const second = { pointerId: 2 }
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    pointer('pointerdown', other, 3.5 * LINE + FOOT, second)
    pointer('pointermove', other, 0, second)
    expect(dragged(host)).toBe('Light Novels')
    expect(
      host
        .querySelector('.arrangement-placeholder')
        ?.closest('.arrangement-group'),
    ).toBe(handle(host, 'Ebooks').closest('li'))
    pointer('pointerup', other, 0, second)
    pointer('pointercancel', other, 0, second)
    expect(dragged(host)).toBe('Light Novels')
    expect(at.puts).toEqual([])
    pointer('pointerup', grip, FIRST_IN_EBOOKS)
    expect(order(host).at(-1)).toEqual({
      group: 'Ebooks',
      libraries: ['Light Novels', 'Literature'],
    })
    expect(at.puts).toHaveLength(1)
  })

  it.each([
    [
      'a cancelled pointer',
      (grip: Element) => pointer('pointercancel', grip, 0, { buttons: 0 }),
    ],
    ['Escape', () => expect(key('Escape')).toBe(true)],
  ])('%s puts the row back', async (_, end) => {
    const { at, host } = await ready()
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    end(grip)
    expect(dragged(host)).toBeUndefined()
    expect(host.querySelector('.arrangement-placeholder')).toBeNull()
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(said(host)).toBe('Light Novels put back, top level, after Ebooks.')
    expect(document.activeElement).toBe(handle(host, 'Light Novels'))
    // The button still down, what is left of the press does nothing.
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    pointer('pointerup', grip, FIRST_IN_EBOOKS)
    expect(order(host)).toEqual(CURRENT_ORDER)
    expect(at.puts).toEqual([])
    // And the next press drags as the first did.
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    expect(dragged(host)).toBe('Light Novels')
  })

  it('leaves the row to the pointer while it has it, the keys to neither', async () => {
    const { at, host } = await ready()
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    const heard = said(host)
    // Taken all the same, so the page scrolls for none of them.
    for (const one of ['ArrowUp', 'ArrowDown', ' ', 'Enter'])
      expect(key(one), one).toBe(true)
    expect(dragged(host)).toBe('Light Novels')
    expect(said(host)).toBe(heard)
    expect(at.puts).toEqual([])
  })

  it('a move with the button up ends the press as a release does', async () => {
    const { at, host } = await ready()
    const grip = handle(host, 'Light Novels')
    // Its release heard nowhere, as under a context menu: no drag begins.
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, FIRST_IN_EBOOKS, { buttons: 0 })
    expect(dragged(host)).toBeUndefined()
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, LIGHT_NOVELS - 20)
    pointer('pointermove', grip, FIRST_IN_EBOOKS, { buttons: 2 })
    expect(dragged(host)).toBeUndefined()
    expect(order(host).at(-1)).toEqual({
      group: 'Ebooks',
      libraries: ['Light Novels', 'Literature'],
    })
    expect(at.puts).toHaveLength(1)
  })

  it('takes up a row the keys had lifted from where they left it', async () => {
    const { at, host } = await ready()
    focus(handle(host, 'Light Novels'))
    key(' ')
    key('ArrowUp')
    // Last in Ebooks now, and its line where its drop would put it.
    const grip = handle(host, 'Light Novels')
    const last = 6.5 * LINE + FOOT
    pointer('pointerdown', grip, last)
    pointer('pointermove', grip, last - 20)
    expect(handle(host, 'Light Novels')).toBe(grip)
    expect(dragged(host)).toBe('Light Novels')
    pointer('pointermove', grip, last)
    pointer('pointerup', grip, last)
    expect(order(host).at(-1)).toEqual({
      group: 'Ebooks',
      libraries: ['Literature', 'Light Novels'],
    })
    expect(at.puts).toHaveLength(1)
  })

  // A finger's press moves no focus, so in these two what leaving the old
  // focus sets off comes as the row is taken up.
  it('puts back a row the keys had lifted as another is taken up', async () => {
    const { at, host } = await ready()
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    expect(said(host)).toBe('comics, in Manga, 3 of 3')
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS)
    expect(document.activeElement).toBe(handle(host, 'comics'))
    pointer('pointermove', grip, LIGHT_NOVELS - 20)
    expect(said(host)).toBe('comics put back, top level, after Manga.')
    expect(dragged(host)).toBe('Light Novels')
    expect(document.activeElement).toBe(grip)
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    pointer('pointerup', grip, FIRST_IN_EBOOKS)
    expect(order(host)).toEqual([
      ...CURRENT_ORDER.slice(0, 2),
      { group: 'Ebooks', libraries: ['Light Novels', 'Literature'] },
    ])
    expect(at.puts).toEqual([
      {
        base: CURRENT.revision,
        items: saved((items) => [
          items[0],
          items[1],
          { kind: 'group', id: 8, name: 'Ebooks', libraries: [14, 13] },
        ]),
      },
    ])
  })

  it('keeps the row in hand as taking it up saves a rename', async () => {
    const { at, host } = await ready()
    const rename = box(host, 'Rename Ebooks')
    focus(rename)
    await typeInto(rename, 'Books')
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS)
    expect(document.activeElement).toBe(rename)
    expect(at.puts).toEqual([])
    pointer('pointermove', grip, LIGHT_NOVELS - 20)
    expect(dragged(host)).toBe('Light Novels')
    expect(said(host)).toBe('')
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    pointer('pointerup', grip, FIRST_IN_EBOOKS)
    expect(order(host).at(-1)).toEqual({
      group: 'Books',
      libraries: ['Light Novels', 'Literature'],
    })
    const first = await at.accept(0, CURRENT)
    expect(at.puts).toEqual([
      {
        base: CURRENT.revision,
        items: saved((items) => [
          items[0],
          items[1],
          { kind: 'group', id: 8, name: 'Books', libraries: [13] },
          items[3],
        ]),
      },
      {
        base: first.revision,
        items: saved((items) => [
          items[0],
          items[1],
          { kind: 'group', id: 8, name: 'Books', libraries: [14, 13] },
        ]),
      },
    ])
  })

  it('a conflict ends the drag, with focus on the row’s handle', async () => {
    const { at, host } = await ready()
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    key(' ')
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    const current: Arrangement = {
      revision: CURRENT.revision + 1,
      items: [CURRENT.items[3], ...CURRENT.items.slice(0, 3)],
    }
    at.holds(current)
    await at.answer(0, json(current, 409))
    const drawnNow = ['Light Novels', ...CURRENT_ORDER.slice(0, 3)]
    expect(dragged(host)).toBeUndefined()
    expect(order(host)).toEqual(drawnNow)
    expect(document.activeElement).toBe(handle(host, 'Light Novels'))
    expect(said(host)).toBe('Light Novels put back, top level, first.')
    pointer('pointermove', grip, FIRST_IN_EBOOKS + 5)
    pointer('pointerup', grip, FIRST_IN_EBOOKS + 5)
    expect(order(host)).toEqual(drawnNow)
    expect(at.puts).toHaveLength(1)
  })

  it('a conflict that takes the dragged row away gives focus to what stands there', async () => {
    const { at, host } = await ready()
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    key(' ')
    const grip = handle(host, 'Volumes')
    pointer('pointerdown', grip, 1.5 * LINE)
    pointer('pointermove', grip, 2.5 * LINE)
    expect(dragged(host)).toBe('Volumes')
    const current: Arrangement = {
      revision: CURRENT.revision + 1,
      items: [
        { kind: 'group', id: 7, name: 'Manga', libraries: [12] },
        ...CURRENT.items.slice(1),
      ],
    }
    at.holds(current)
    await at.answer(0, json(current, 409))
    expect(dragged(host)).toBeUndefined()
    expect(order(host)[0]).toEqual({ group: 'Manga', libraries: ['Raw'] })
    expect(document.activeElement).toBe(handle(host, 'Raw'))
    expect(said(host)).toBe(
      'Volumes let go: it is no longer in the arrangement.',
    )
    // Its handle gone with it, the pointer is let go over the page.
    pointer('pointerup', document.body, 2.5 * LINE)
    expect(at.puts).toHaveLength(1)
    // And the press is over: another row can be taken up.
    const raw = handle(host, 'Raw')
    pointer('pointerdown', raw, 1.5 * LINE)
    pointer('pointermove', raw, 2.5 * LINE)
    expect(dragged(host)).toBe('Raw')
  })

  it('answers no click of its own press, gone nowhere or dragged', async () => {
    const { at, host } = await ready()
    const grip = handle(host, 'Light Novels')
    const click = () =>
      act(() => {
        // As a browser counts a pointer's click.
        const event = new MouseEvent('click', { bubbles: true, detail: 1 })
        handle(host, 'Light Novels').dispatchEvent(event)
      })
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointerup', grip, LIGHT_NOVELS)
    click()
    expect(said(host)).toBe('')
    expect(host.querySelector('.arrangement-lifted')).toBeNull()
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    pointer('pointerup', grip, FIRST_IN_EBOOKS)
    click()
    expect(said(host)).toBe('Light Novels dropped, in Ebooks, 1 of 2.')
    expect(host.querySelector('.arrangement-lifted')).toBeNull()
    expect(at.puts).toHaveLength(1)
  })

  it('answers a screen reader’s click after a press that made none', async () => {
    const { host } = await ready()
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointercancel', grip, LIGHT_NOVELS)
    act(() => grip.click())
    expect(said(host)).toBe(
      `Light Novels lifted, top level, after Ebooks. ${LIFT}`,
    )
  })

  it('drops a row let go before it was drawn in hand', async () => {
    const { at, host } = await ready()
    const grip = handle(host, 'Light Novels')
    const send = (type: string, clientY: number, buttons: number) =>
      grip.dispatchEvent(
        new PointerEvent(type, {
          bubbles: true,
          pointerId: 1,
          isPrimary: true,
          buttons,
          clientX: 10,
          clientY,
        }),
      )
    // A flick: its events one after the other, with no render between them.
    await withoutAct(() => {
      send('pointerdown', LIGHT_NOVELS, 1)
      send('pointermove', FIRST_IN_EBOOKS, 1)
      send('pointerup', FIRST_IN_EBOOKS, 0)
    })
    await land()
    expect(dragged(host)).toBeUndefined()
    expect(order(host).at(-1)).toEqual({
      group: 'Ebooks',
      libraries: ['Light Novels', 'Literature'],
    })
    expect(at.puts).toHaveLength(1)
  })

  it('holds the pointer from the moment the row is taken up, and no sooner', async () => {
    const capture = vi.fn()
    Element.prototype.setPointerCapture = capture
    onTestFinished(() => {
      Reflect.deleteProperty(Element.prototype, 'setPointerCapture')
    })
    const { host } = await ready()
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, LIGHT_NOVELS - 2)
    expect(capture).not.toHaveBeenCalled()
    pointer('pointermove', grip, LIGHT_NOVELS - 20)
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    expect(capture.mock.calls).toEqual([[1]])
    expect(capture.mock.contexts).toEqual([grip])
  })

  it('saves nothing where the page is left with the row in hand', async () => {
    const { at, host } = await ready()
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    unmount(host)
    pointer('pointerup', document.body, FIRST_IN_EBOOKS)
    expect(at.puts).toEqual([])
  })

  it('an answer that only gives ids leaves the row in hand', async () => {
    const { at, host } = await ready()
    focus(handle(host, 'comics'))
    key(' ')
    key('ArrowUp')
    key(' ')
    const grip = handle(host, 'Light Novels')
    pointer('pointerdown', grip, LIGHT_NOVELS)
    pointer('pointermove', grip, FIRST_IN_EBOOKS)
    await at.accept(0, CURRENT)
    expect(dragged(host)).toBe('Light Novels')
    pointer('pointerup', grip, FIRST_IN_EBOOKS)
    expect(order(host).at(-1)).toEqual({
      group: 'Ebooks',
      libraries: ['Light Novels', 'Literature'],
    })
    expect(at.puts.map((one) => one.base)).toEqual([
      CURRENT.revision,
      CURRENT.revision + 1,
    ])
  })
})
