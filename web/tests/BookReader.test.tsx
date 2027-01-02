import { act, type ComponentProps, Profiler, StrictMode } from 'react'
import {
  Link,
  MemoryRouter,
  Route,
  Routes,
  useLocation,
  useNavigate,
} from 'react-router'
import {
  afterEach,
  beforeEach,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from 'vitest'
import {
  lookUpAt,
  progressSaved,
  putProgress,
  type ServerPosition,
  type StoredProgress,
  whenSignedOut,
} from '../src/api'
import {
  bookImageUrl,
  CARDS_WAIT_MS,
  type CharacterCard,
  type Mark,
} from '../src/book'
import * as bookLinks from '../src/book'
import * as bookNotes from '../src/bookNotes'
import {
  clearBookPreload,
  preloadBook,
  takeBookPreload,
} from '../src/bookPreload'
import { BookReader, Sentences } from '../src/BookReader'
import { GateContext, type Gated } from '../src/gate'
import { lookupModule } from '../src/modules/lookup'
import type { Note } from '../src/notes'
import { ReaderSessionHost } from '../src/ReaderSessionHost'
import { forgetNotesWrites } from '../src/notesTurns'
import type { VolumeTransitionRequest } from '../src/useVolumeBoundary'
import { saveBookLayout } from './support/bookLayout'
import { deferred, flush, land } from './support/async'
import { ADA, MARA, NED, naming } from './support/characters'
import './support/dialog'
import { typeInto } from './support/input'
import { mount, rerender, unmount } from './support/mount'
import { fakeStorage } from './support/storage'

vi.mock('../src/Account', () => ({
  Account: ({ visible }: { visible: boolean }) =>
    visible ? <div data-testid="account" /> : null,
}))

const book = {
  title: 'The Book',
  hub: 'en',
  editions: {
    en: {
      label: 'English',
      language: 'en',
      blocks: [
        { text: 'CHAPTER ONE', heading: true, sentences: [[0, 11]] },
        { text: '“Who?” he asked.', heading: false, sentences: [[0, 16]] },
        { text: 'Nobody.', heading: false, sentences: [[0, 7]] },
        { text: 'CHAPTER TWO', heading: true, sentences: [[0, 11]] },
        { text: 'The End', heading: true, sentences: [[0, 7]] },
        { text: 'Done.', heading: false, sentences: [[0, 5]] },
      ],
    },
    ko: {
      label: 'Korean',
      language: 'ko',
      blocks: [
        { text: '1장', heading: true, sentences: [[0, 2]] },
        { text: '“누구?”', heading: false, sentences: [[0, 5]] },
        { text: '그가 물었다.', heading: false, sentences: [[0, 7]] },
        { text: '아무도.', heading: false, sentences: [[0, 4]] },
      ],
    },
  },
  alignments: [
    {
      to: 'ko',
      links: [
        [0, 1, 0, 1],
        [1, 2, 1, 3],
        [2, 3, 3, 4],
        [3, 6, 4, 4],
      ],
      sentences: [
        [0, 1, 0, 1],
        [1, 2, 1, 3],
        [2, 3, 3, 4],
        [3, 6, 4, 4],
      ],
      pins: [],
    },
  ],
}

/** An administrator, signed in from this browser, who may pin. */
const administrator: Gated = {
  who: {
    user_id: 1,
    admin: true,
    can_download: true,
    can_stream: true,
    can_stamp: false,
  },
  signOut: () => {},
}

/**
 * The server: `sent` as the book (a 500 for `null`), `saved` as the stored
 * position, or the stored positions newest first, and `notes` as the notes,
 * each write of which it keeps and answers with a fresh tag. `puts` are the
 * positions written, `written` the notes documents and `pinned` the pins.
 */
function server(
  saved?: { edition: string; slot: number } | ServerPosition[],
  sent: unknown = book,
  notes: Note[] = [],
) {
  const puts: unknown[] = []
  const written: { notes: Note[] }[] = []
  const pinned: unknown[] = []
  let held = notes
  const fetch = vi.fn(async (url: string, init?: RequestInit) => {
    if (url === '/api/works/w/book') {
      return sent === null
        ? new Response('gone', { status: 500 })
        : Response.json(sent)
    }
    if (url === '/api/works/w/book/pins') {
      pinned.push(JSON.parse(String(init?.body)))
      return new Response(null, { status: 204 })
    }
    // The library's answer for the work: filed in no series.
    if (url === '/api/library/works/w') return Response.json({ series: null })
    if (url === '/api/works/w/notes') {
      if (init?.method === 'PUT') {
        const doc = JSON.parse(String(init.body))
        written.push(doc)
        held = doc.notes
      }
      return Response.json(
        { work: 'w', notes: held },
        { headers: { etag: `"n${written.length}"` } },
      )
    }
    if (init?.method === 'PUT') {
      puts.push(JSON.parse(String(init.body)))
      return new Response(null, { status: 204 })
    }
    if (!saved) return new Response(null, { status: 204 })
    return Response.json({
      positions: Array.isArray(saved) ? saved : [{ ...saved, updated: 'now' }],
    })
  })
  return { fetch, puts, written, pinned }
}

const handoffBook = {
  ...book,
  editions: {
    en: { ...book.editions.en, progress_revision: 'the-served-revision' },
    ja: { ...book.editions.ko, language: 'ja', label: 'Japanese' },
  },
  alignments: book.alignments.map((alignment) => ({ ...alignment, to: 'ja' })),
}

async function handoffReader(
  props: Partial<ComponentProps<typeof BookReader>> = {},
  saved?: StoredProgress | ServerPosition[],
  sent: unknown = handoffBook,
) {
  const wire = server(saved, sent)
  const series = { id: 7, title: 'The Books' }
  const works = ['previous', 'w', 'next'].map((slug, index) => ({
    id: index + 1,
    slug,
    volume: index + 1,
    title: `Book ${index + 1}`,
    aligned: true,
    pages: 0,
    opens: 'en',
    unread: true,
    editions: [
      { key: 'en', label: 'English', book: true },
      { key: 'ja', label: 'Japanese', book: true },
    ],
  }))
  const fetch = vi.fn(async (url: string, init?: RequestInit) => {
    if (url === '/api/library/works/w') {
      return Response.json({ ...works[1], alignments: [], series })
    }
    if (url === '/api/library/series/7?library=13') {
      return Response.json({
        series: {
          ...series,
          works: 3,
          editions: 6,
          aligned: 3,
          added: 0,
          unread: 3,
          cover: null,
          titles: [],
        },
        works,
      })
    }
    return wire.fetch(url, init)
  })
  vi.stubGlobal('fetch', fetch)
  Element.prototype.scrollIntoView = vi.fn()
  const onLeave = vi.fn()
  const onSeries = vi.fn()
  const transition = vi.fn<(request: VolumeTransitionRequest) => void>()
  const reader = (overrides: Partial<ComponentProps<typeof BookReader>>) => (
    <MemoryRouter>
      <BookReader
        work="w"
        narrow={{ library: 13 }}
        onLeave={onLeave}
        onSeries={onSeries}
        onVolumeTransition={transition}
        {...props}
        {...overrides}
      />
    </MemoryRouter>
  )
  const host = mount(reader({}))
  await land()
  return { ...wire, fetch, host, reader, onLeave, onSeries, transition }
}

const boundaryPill = (host: HTMLElement) =>
  host.querySelector<HTMLButtonElement>('.volume-boundary-pill-armed')

function layoutEnding(host: HTMLElement) {
  const text = host.querySelector('.book-text')!
  Object.defineProperty(text, 'clientHeight', { value: 800 })
  Object.defineProperty(Range.prototype, 'getClientRects', {
    configurable: true,
    value(this: Range) {
      const block = this.startContainer.parentElement?.closest('[data-block]')
      const line = block?.getClientRects()[0]
      return line ? [new DOMRect(line.left, 40, 10, 20)] : []
    },
  })
  onTestFinished(() => {
    Reflect.deleteProperty(Range.prototype, 'getClientRects')
  })
}

describe('book volume handoffs', () => {
  it.each([
    ['mouse', 'Click again'],
    ['touch', 'Tap again'],
  ] as const)('arms from the paged outer third with %s', async (by, label) => {
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const { host, transition } = await handoffReader(
      {},
      { edition: 'en', slot: 5 },
    )
    vi.useFakeTimers({ toFake: ['Date'] })
    touch(host, { by, x: 500, sideways: -80 })
    expect(boundaryPill(host)).toBeNull()
    touch(host, { by, x: 500 })
    expect(boundaryPill(host)?.textContent).toContain(label)
    vi.setSystemTime(Date.now() + 250)
    touch(host, { by, x: 500 })
    expect(transition).toHaveBeenCalledWith(
      expect.objectContaining({
        direction: 'next',
        hint: expect.objectContaining({
          slug: 'next',
          carriedEditionKey: 'en',
        }),
      }),
    )
  })

  it.each([
    ['12px', 72],
    ['', 84],
  ] as const)(
    'disarms before closing the bars and measures the HUD with padding %j',
    async (padding, clearance) => {
      paged()
      paging([0, 0, 1, 1, 2, 2])
      const { host, transition, onLeave } = await handoffReader(
        {},
        { edition: 'en', slot: 0 },
      )
      press('Tab')
      const hud = host.querySelector<HTMLElement>('.reader-bottom-bar')!
      vi.spyOn(hud, 'getBoundingClientRect').mockReturnValue(
        new DOMRect(0, 0, 600, 84),
      )
      hud.style.paddingBottom = padding
      press('ArrowLeft')
      expect(boundaryPill(host)?.textContent).toContain(
        'Start of Vol. 2 · Press again for Vol. 1',
      )
      press('Escape')
      expect(boundaryPill(host)).toBeNull()
      expect(hud.isConnected).toBe(true)
      expect(onLeave).not.toHaveBeenCalled()
      press('ArrowLeft')
      act(() => boundaryPill(host)?.click())
      expect(transition).toHaveBeenCalledWith(
        expect.objectContaining({
          direction: 'previous',
          bottomClearance: clearance,
        }),
      )
    },
  )

  it.each([
    ['horizontal spread', true, 'en', 'ArrowRight', 'ArrowLeft'],
    ['vertical page', false, 'ja', 'ArrowLeft', 'ArrowRight'],
    ['vertical spread', true, 'ja', 'ArrowLeft', 'ArrowRight'],
  ] as const)(
    '%s arms only after turning to the edge',
    async (_, twoPages, edition, forward, back) => {
      saveBookLayout({ paged: true, twoPages })
      if (edition === 'ja') {
        localStorage.setItem(
          'taiyaku.prefs.book-text',
          JSON.stringify({ writingDirection: 'vertical' }),
        )
        vi.stubGlobal('CSS', { supports: () => true })
      }
      paging([0, 0, 0, 0, 0, 0])
      const { host, transition } = await handoffReader({}, { edition, slot: 0 })
      const text = host.querySelector<HTMLElement>('.book-text')!
      expect(text.hasAttribute('data-spread')).toBe(twoPages)
      expect(text.hasAttribute('data-vertical')).toBe(edition === 'ja')
      const verticalPage = edition === 'ja' && !twoPages
      if (verticalPage) {
        Object.defineProperties(text, {
          clientHeight: { value: 600 },
          scrollHeight: { value: 1200 },
        })
      } else {
        const tail = text.querySelector<HTMLElement>(
          ':scope > .book-flow:last-child > :last-child',
        )!
        const box = () =>
          new DOMRect(
            (edition === 'ja' ? -280 : 620) - text.scrollLeft,
            0,
            50,
            20,
          )
        tail.getBoundingClientRect = box
        tail.getClientRects = () => [box()] as unknown as DOMRectList
      }
      // Allow this simulated scrollport to move along either axis. Spreads
      // count the final item's box, not the scrollWidth of their trailing spacer.
      text.scrollTo = (options?: ScrollToOptions | number) => {
        if (!options || typeof options === 'number') return
        if (options.top !== undefined) text.scrollTop = options.top
        if (options.left !== undefined) {
          Object.defineProperty(text, 'scrollLeft', {
            value: options.left,
            configurable: true,
          })
        }
      }
      const before = verticalPage ? text.scrollTop : text.scrollLeft
      expect(Math.abs(before)).toBe(0)
      vi.useFakeTimers({ toFake: ['Date'] })
      press(forward)
      expect(verticalPage ? text.scrollTop : Math.abs(text.scrollLeft)).toBe(
        600,
      )
      expect(boundaryPill(host)).toBeNull()
      press(forward)
      expect(boundaryPill(host)?.textContent).toContain(
        'Press again for Vol. 3',
      )
      vi.setSystemTime(Date.now() + 250)
      press(forward, { repeat: true })
      expect(transition).not.toHaveBeenCalled()
      press(back)
      expect(boundaryPill(host)).toBeNull()
      press(back)
      expect(boundaryPill(host)?.textContent).toContain(
        'Press again for Vol. 1',
      )
    },
  )

  it('disarms after seeking away using the open progress control', async () => {
    paged()
    const shown = paging([0, 0, 1, 1, 2, 2])
    const { host } = await handoffReader({}, { edition: 'en', slot: 5 })
    press('Tab')
    press('PageDown')
    expect(boundaryPill(host)).not.toBeNull()
    const slider = host.querySelector('[aria-label="Place in the book"]')!
    act(() =>
      slider.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Home', bubbles: true }),
      ),
    )
    expect(shown()).toBe(0)
    expect(boundaryPill(host)).toBeNull()
  })

  it.each(['h', 's', 'A', 't', '/', 'n', 'a', 'p'])(
    'disarms while the overlay for %s is open',
    async (key) => {
      paged()
      paging([0, 0, 1, 1, 2, 2])
      const { host, transition } = await handoffReader(
        {},
        { edition: 'en', slot: 5 },
      )
      press('PageDown')
      expect(boundaryPill(host)).not.toBeNull()
      press(key)
      expect(boundaryPill(host)).toBeNull()
      press('PageDown')
      press('PageDown')
      expect(boundaryPill(host)).toBeNull()
      expect(transition).not.toHaveBeenCalled()
    },
  )

  it.each([
    ['horizontal', false, false, 'PageDown'],
    ['vertical', true, false, 'ArrowLeft'],
    ['compared', false, true, 'ArrowDown'],
  ] as const)(
    '%s scroll uses the reading axis for touch, wheel and keyboard',
    async (_, vertical, compare, key) => {
      if (vertical) {
        localStorage.setItem(
          'taiyaku.prefs.book-text',
          JSON.stringify({ writingDirection: 'vertical' }),
        )
      }
      if (compare) {
        saveBookLayout({ mode: 'compare' })
      }
      const { host, transition, reader } = await handoffReader(
        {},
        { edition: vertical ? 'ja' : 'en', slot: 0 },
      )
      const text = host.querySelector<HTMLElement>('.book-text')!
      Object.defineProperties(text, {
        clientWidth: { value: 600 },
        clientHeight: { value: 600 },
        scrollWidth: { value: 1200 },
        scrollHeight: { value: 1200 },
      })
      const at = (offset: number) => {
        if (vertical) text.scrollLeft = -offset
        else text.scrollTop = offset
      }
      const wheel = (target: EventTarget, amount: number) =>
        act(() => {
          target.dispatchEvent(
            new WheelEvent('wheel', {
              bubbles: true,
              deltaX: vertical ? -amount : 0,
              deltaY: vertical ? 0 : amount,
            }),
          )
        })
      vi.useFakeTimers({ toFake: ['Date'] })
      const wait = (ms: number) => vi.setSystemTime(Date.now() + ms)
      at(400)
      wheel(text, 100)
      at(600)
      wheel(text, 100)
      expect(boundaryPill(host)).toBeNull()
      wait(250)
      wheel(text, 79)
      expect(boundaryPill(host)).toBeNull()
      wheel(text, 1)
      expect(boundaryPill(host)?.textContent).toContain('Scroll again')
      wait(249)
      wheel(text, 90)
      expect(transition).not.toHaveBeenCalled()
      rerender(reader({ inputLocked: true }))
      wait(250)
      wheel(window, 100)
      rerender(reader({ inputLocked: false }))
      wait(249)
      wheel(text, 100)
      expect(boundaryPill(host)).toBeNull()
      wait(250)
      const pull = (distance: number) =>
        touch(host, {
          by: 'touch',
          travel: vertical ? 0 : -distance,
          sideways: vertical ? distance : 0,
        })
      pull(43)
      expect(boundaryPill(host)).toBeNull()
      pull(44)
      expect(boundaryPill(host)?.textContent).toContain('Swipe again')
      press('Escape')
      press(key)
      expect(boundaryPill(host)?.textContent).toContain('Press again')
      wait(250)
      press(key)
      expect(transition).toHaveBeenCalledWith(
        expect.objectContaining({
          direction: 'next',
          hint: expect.objectContaining({
            carriedEditionKey: vertical ? 'ja' : 'en',
          }),
        }),
      )
    },
  )

  it.each([undefined, 2])(
    'carries Japanese, mapping saved slot %s',
    async (slot) => {
      const { host } = await handoffReader(
        { handoff: { carriedEdition: 'ja' } },
        slot === undefined ? undefined : { edition: 'en', slot },
      )
      expect(
        host.querySelector('.book-text')?.getAttribute('data-edition'),
      ).toBe('ja')
      expect(scrolledTo().at(-1)).toBe(slot === undefined ? '0' : '3')
    },
  )

  it('uses the native touch lift after panning and cancels interrupted pulls', async () => {
    const { host, transition } = await handoffReader(
      {},
      { edition: 'en', slot: 5 },
    )
    const text = host.querySelector<HTMLElement>('.book-text')!
    Object.defineProperties(text, {
      clientHeight: { value: 600 },
      scrollHeight: { value: 1200 },
      scrollTop: { value: 600 },
    })
    const contact = (identifier: number, clientY: number) =>
      ({ identifier, clientX: 160, clientY }) as Touch
    function dispatch(
      type: string,
      touches: Touch[] = [],
      changedTouches: Touch[] = [],
    ) {
      act(() =>
        text.dispatchEvent(
          new TouchEvent(type, { bubbles: true, touches, changedTouches }),
        ),
      )
    }
    const start = contact(1, 200)
    const lift = contact(1, 156)
    const other = contact(2, 156)
    dispatch('touchstart', [start])
    dispatch('touchstart', [start, other])
    dispatch('touchend', [], [lift])
    dispatch('touchstart', [start])
    dispatch('touchcancel', [], [lift])
    dispatch('touchend', [], [lift])
    expect(boundaryPill(host)).toBeNull()

    vi.useFakeTimers({ toFake: ['Date'] })
    const pointer = (type: string) =>
      act(() =>
        text.dispatchEvent(
          new PointerEvent(type, {
            bubbles: true,
            pointerType: 'touch',
            pointerId: 1,
            clientX: start.clientX,
            clientY: start.clientY,
          }),
        ),
      )
    pointer('pointerdown')
    dispatch('touchstart', [start])
    pointer('pointercancel')
    dispatch('touchend', [start], [other])
    expect(boundaryPill(host)).toBeNull()
    dispatch('touchend', [], [lift])
    expect(boundaryPill(host)?.textContent).toContain('Swipe again')
    vi.setSystemTime(Date.now() + 250)
    dispatch('touchstart', [start])
    dispatch('touchend', [], [lift])
    expect(transition).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({ direction: 'next' }),
    )
  })

  it.each([
    ['opens the next volume', 1200, 1],
    ['refuses once reflow carries the end past the pull tolerance', 1216, 0],
  ])(
    'a pill armed by a pull short of the end %s',
    async (_outcome, grownHeight, opened) => {
      const { host, transition } = await handoffReader(
        {},
        { edition: 'en', slot: 5 },
      )
      const text = host.querySelector<HTMLElement>('.book-text')!
      let scrollHeight = 1200
      Object.defineProperties(text, {
        clientHeight: { value: 600 },
        scrollHeight: { get: () => scrollHeight },
        scrollTop: { value: 590 },
      })
      const contact = { identifier: 1, clientX: 160, clientY: 200 } as Touch
      const lift = { ...contact, clientY: 156 } as Touch
      const dispatch = (type: string, touches: Touch[], changed: Touch[]) =>
        act(() =>
          text.dispatchEvent(
            new TouchEvent(type, {
              bubbles: true,
              touches,
              changedTouches: changed,
            }),
          ),
        )
      dispatch('touchstart', [contact], [contact])
      dispatch('touchend', [], [lift])
      expect(boundaryPill(host)?.textContent).toContain('Swipe again')
      scrollHeight = grownHeight
      act(() => boundaryPill(host)?.click())
      expect(transition).toHaveBeenCalledTimes(opened)
      expect(boundaryPill(host)).toBeNull()
    },
  )

  it('keeps paged compare zoom separate from sideways boundary gestures', async () => {
    paged('compare')
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ textSize: 12 }),
    )
    paging([0, 0, 1, 1, 2, 2])
    const { host, transition } = await handoffReader(
      {},
      { edition: 'en', slot: 5 },
    )
    const text = host.querySelector<HTMLElement>('.book-text')!
    expect(text.hasAttribute('data-compared')).toBe(true)
    Object.defineProperty(text, 'scrollLeft', { value: 1200 })
    function wheel(deltaX: number, deltaY: number) {
      const event = new WheelEvent('wheel', {
        deltaX,
        deltaY,
        cancelable: true,
      })
      act(() => text.dispatchEvent(event))
      return event
    }
    vi.useFakeTimers({ toFake: ['Date'] })
    expect(wheel(80, 100).defaultPrevented).toBe(true)
    expect(boundaryPill(host)).toBeNull()
    vi.setSystemTime(Date.now() + 250)
    expect(wheel(80, 0).defaultPrevented).toBe(false)
    expect(boundaryPill(host)?.textContent).toContain('Scroll again')
    vi.setSystemTime(Date.now() + 240)
    wheel(80, 100)
    vi.setSystemTime(Date.now() + 10)
    wheel(80, 0)
    expect(transition).not.toHaveBeenCalled()
    vi.setSystemTime(Date.now() + 250)
    wheel(80, 0)
    expect(transition).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({ direction: 'next' }),
    )
  })

  it('uses horizontal arrows and outer-third clicks, not vertical arrows, at paged compare boundaries', async () => {
    paged('compare')
    paging([0, 0, 1, 1, 2, 2])
    const { host, transition } = await handoffReader(
      {},
      { edition: 'en', slot: 5 },
    )
    const text = host.querySelector<HTMLElement>('.book-text')!
    expect(text.hasAttribute('data-compared')).toBe(true)
    expect(text.hasAttribute('data-paged')).toBe(true)
    Object.defineProperty(text, 'scrollLeft', {
      value: 1200,
      writable: true,
    })
    vi.useFakeTimers({ toFake: ['Date'] })
    vi.setSystemTime(1000)

    // Vertical arrows do not arm horizontal paged compare boundaries.
    const down = new KeyboardEvent('keydown', {
      key: 'ArrowDown',
      bubbles: true,
      cancelable: true,
    })
    act(() => window.dispatchEvent(down))
    expect(down.defaultPrevented).toBe(false)
    expect(boundaryPill(host)).toBeNull()

    // Horizontal arrows arm and confirm along the paged compare rail.
    press('ArrowRight')
    expect(boundaryPill(host)?.textContent).toContain('Press again')
    vi.setSystemTime(1250)
    press('ArrowRight')
    expect(transition).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({ direction: 'next' }),
    )

    // At the start, ArrowUp does not arm while ArrowLeft does.
    text.scrollLeft = 0
    const up = new KeyboardEvent('keydown', {
      key: 'ArrowUp',
      bubbles: true,
      cancelable: true,
    })
    act(() => window.dispatchEvent(up))
    expect(up.defaultPrevented).toBe(false)
    expect(boundaryPill(host)).toBeNull()

    press('ArrowLeft')
    expect(boundaryPill(host)?.textContent).toContain('Start of Vol. 2')
    press('Escape')
    expect(boundaryPill(host)).toBeNull()

    // Clicking the outer-left margin also arms the previous-volume offer.
    vi.spyOn(text, 'getBoundingClientRect').mockReturnValue({
      left: 0,
      top: 0,
      right: 600,
      bottom: 800,
      width: 600,
      height: 800,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    })
    vi.spyOn(text.parentElement!, 'getBoundingClientRect').mockReturnValue({
      left: 0,
      top: 0,
      right: 600,
      bottom: 800,
      width: 600,
      height: 800,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    })
    act(() => {
      text.dispatchEvent(
        new PointerEvent('pointerdown', {
          bubbles: true,
          button: 0,
          pointerId: 1,
          pointerType: 'mouse',
          clientX: 40,
          clientY: 200,
        }),
      )
      text.dispatchEvent(
        new PointerEvent('pointerup', {
          bubbles: true,
          button: 0,
          pointerId: 1,
          pointerType: 'mouse',
          clientX: 40,
          clientY: 200,
        }),
      )
    })
    expect(boundaryPill(host)?.textContent).toContain('Click again')
  })

  it('revokes an offer when enlarging text puts another page after it', async () => {
    paged()
    const pages = [0, 0, 1, 1, 2, 2]
    paging(pages)
    const { host, transition } = await handoffReader(
      {},
      { edition: 'en', slot: 4 },
    )
    press('PageDown')
    const offer = boundaryPill(host)
    expect(offer).not.toBeNull()
    const text = host.querySelector<HTMLElement>('.book-text')!
    press('+')
    expect(boundaryPill(host)).toBe(offer)
    const size = text.style.getPropertyValue('--book-text-size')
    pages[5] = 3
    press('+')
    expect(text.style.getPropertyValue('--book-text-size')).not.toBe(size)
    expect(boundaryPill(host)).toBeNull()
    act(() => offer?.click())
    expect(transition).not.toHaveBeenCalled()
    press('PageDown')
    expect(boundaryPill(host)).toBeNull()
    press('PageDown')
    expect(boundaryPill(host)).not.toBeNull()
  })

  it.each(['load', 'error'])(
    'waits for a second figure revealed by staging reflow after image %s',
    async (result) => {
      paged()
      const figures = [1, 2]
      const shown = paging([0, 0, 1, 1, 1, 1], 0, figures)
      vi.spyOn(Element.prototype, 'clientHeight', 'get').mockReturnValue(800)
      const onReady = vi.fn()
      const { host } = await handoffReader(
        { staged: true, handoff: { landAtEnd: true }, onReady },
        undefined,
        {
          ...handoffBook,
          editions: {
            ...handoffBook.editions,
            en: {
              ...handoffBook.editions.en,
              figures: [
                {
                  before: 4,
                  image: 4,
                  alt: 'Revealed illustration',
                  width: 600,
                  height: 300,
                },
                { before: 6, image: 5, alt: 'Trailing illustration' },
              ],
            },
          },
        },
      )
      const [revealed, trailing] = host.querySelectorAll('[data-figure] img')
      expect(shown()).toBe(2)
      expect(revealed.getAttribute('loading')).toBe('lazy')
      expect(onReady).not.toHaveBeenCalled()
      figures[1] = 1
      act(() => trailing.dispatchEvent(new Event(result)))
      expect(shown()).toBe(1)
      expect(onReady).not.toHaveBeenCalled()
      expect(revealed.getAttribute('loading')).toBe('eager')
      act(() => revealed.dispatchEvent(new Event('load')))
      expect(onReady).toHaveBeenCalledTimes(1)
    },
  )

  it('attaches window key listeners only while the book is interactive', async () => {
    const add = vi.spyOn(window, 'addEventListener')
    const remove = vi.spyOn(window, 'removeEventListener')
    const { reader } = await handoffReader({ staged: true })
    const captureKeys = (calls: typeof add.mock.calls) =>
      calls.filter(
        ([type, , capture]) => type === 'keydown' && capture === true,
      )
    expect(add.mock.calls.filter(([type]) => type === 'keydown')).toEqual([])
    rerender(reader({ staged: false, inputLocked: true }))
    expect(add.mock.calls.filter(([type]) => type === 'keydown')).toEqual([])
    rerender(reader({ staged: false, inputLocked: false }))
    const [capture] = captureKeys(add.mock.calls)
    expect(capture).toBeDefined()
    rerender(reader({ staged: false, inputLocked: true }))
    expect(captureKeys(remove.mock.calls)).toContainEqual(capture)
  })

  it('looks for the reader’s hand only while the book is interactive', async () => {
    const HANDS = ['wheel', 'touchstart', 'pointerdown', 'keydown']
    const add = vi.spyOn(window, 'addEventListener')
    const remove = vi.spyOn(window, 'removeEventListener')
    const { reader } = await handoffReader({ staged: true })
    rerender(reader({ staged: false, inputLocked: true }))
    const early = add.mock.calls.map(([, listener]) => listener)
    rerender(reader({ staged: false, inputLocked: false }))
    // The one listener that hears them all.
    const typesOf = (calls: typeof add.mock.calls, listener: unknown) =>
      calls.filter((call) => call[1] === listener).map(([type]) => type)
    const hand = add.mock.calls
      .map(([, listener]) => listener)
      .find((listener) =>
        HANDS.every((type) => typesOf(add.mock.calls, listener).includes(type)),
      )
    expect(hand).toBeDefined()
    expect(early).not.toContain(hand)
    expect(typesOf(remove.mock.calls, hand)).toEqual([])
    rerender(reader({ staged: false, inputLocked: true }))
    expect(typesOf(remove.mock.calls, hand)).toEqual(HANDS)
  })

  it('lands a staged backward handoff on the carried edition’s trailing figure and accepts its error', async () => {
    paged()
    const shown = paging([0, 0, 1, 1], 0, [2])
    vi.spyOn(Element.prototype, 'clientHeight', 'get').mockReturnValue(800)
    const onReady = vi.fn()
    const onStageError = vi.fn()
    const { host, reader, puts } = await handoffReader(
      {
        staged: true,
        handoff: { carriedEdition: 'ja', landAtEnd: true },
        onReady,
        onStageError,
      },
      undefined,
      {
        ...handoffBook,
        editions: {
          ...handoffBook.editions,
          ja: {
            ...handoffBook.editions.ja,
            figures: [{ before: 4, image: 4, alt: 'Trailing illustration' }],
          },
        },
      },
    )
    expect(host.querySelector('.book-text')?.getAttribute('data-edition')).toBe(
      'ja',
    )
    expect(shown()).toBe(2)
    expect(onReady).not.toHaveBeenCalled()
    act(() =>
      host
        .querySelector('[data-figure] img')
        ?.dispatchEvent(new Event('error')),
    )
    expect(onStageError).not.toHaveBeenCalled()
    expect(onReady).toHaveBeenCalledTimes(1)
    rerender(reader({ staged: false }))
    expect(shown()).toBe(2)
    act(() => window.dispatchEvent(new Event('pagehide')))
    await progressSaved()
    expect(puts).toEqual([])
  })

  it('keeps staged text silent until promoted and does not save merely on promotion', async () => {
    paged()
    paging([0, 0, 0, 0, 0, 0])
    const title = document.title
    document.title = 'Outgoing volume'
    onTestFinished(() => {
      document.title = title
    })
    const onReady = vi.fn()
    const onDrawn = vi.fn()
    const { host, reader, onSeries, onLeave, puts, fetch } =
      await handoffReader({
        staged: true,
        onReady,
        onDrawn,
      })
    expect(onReady).toHaveBeenCalledTimes(1)
    expect(onDrawn).not.toHaveBeenCalled()
    expect(document.title).toBe('Outgoing volume')
    expect(onSeries).not.toHaveBeenCalled()
    press('Tab')
    press('Escape')
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    expect(onLeave).not.toHaveBeenCalled()
    rerender(reader({ staged: false, inputLocked: true }))
    press('Escape')
    expect(onLeave).not.toHaveBeenCalled()
    act(() => window.dispatchEvent(new Event('pagehide')))
    await progressSaved()
    expect(puts).toEqual([])
    expect(onSeries).toHaveBeenCalledExactlyOnceWith({
      id: 7,
      title: 'The Books',
    })
    expect(onDrawn).toHaveBeenCalledTimes(1)
    expect(document.title).toContain('The Book')
    expect(
      fetch.mock.calls.filter(([url]) => url === '/api/works/w/book'),
    ).toHaveLength(1)
  })

  it.each([
    ['paged', 'load'],
    ['scroll', 'error'],
  ] as const)(
    'waits for staged %s figures and accepts an image %s',
    async (mode, result) => {
      if (mode === 'paged') paged()
      paging([0, 0, 1, 1, 2, 2], 0, [0, 0])
      const onReady = vi.fn()
      const onStageError = vi.fn()
      const { host } = await handoffReader(
        { staged: true, onReady, onStageError },
        undefined,
        {
          ...handoffBook,
          editions: {
            ...handoffBook.editions,
            en: {
              ...handoffBook.editions.en,
              figures: [
                { before: 0, image: 4, alt: 'Frontispiece' },
                { before: 0, image: 5, alt: 'Illustration' },
              ],
            },
          },
        },
      )
      const [first, second] = host.querySelectorAll('[data-figure] img')
      expect(onReady).not.toHaveBeenCalled()
      act(() => first.dispatchEvent(new Event('load')))
      expect(onReady).not.toHaveBeenCalled()
      act(() => second.dispatchEvent(new Event(result)))
      expect(onReady).toHaveBeenCalledTimes(1)
      expect(onStageError).not.toHaveBeenCalled()
    },
  )

  it.each([
    ['a failed request', null],
    ['a missing edition', { ...handoffBook, editions: {} }],
  ])('reports %s through the staging host', async (_, sent) => {
    const onStageError = vi.fn()
    const { host } = await handoffReader(
      { staged: true, onStageError },
      undefined,
      sent,
    )
    expect(onStageError).toHaveBeenCalledTimes(1)
    expect(host.querySelector('[role="alert"]')).toBeNull()
  })

  it('writes the outgoing edition’s resume block and revision only on promotion', async () => {
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const { host, transition, puts, reader } = await handoffReader(
      {},
      { edition: 'en', slot: 5 },
    )
    layoutEnding(host)
    press('PageDown')
    act(() => boundaryPill(host)?.click())
    expect(transition).toHaveBeenCalledTimes(1)
    rerender(reader({ inputLocked: true }))
    rerender(reader({ inputLocked: false }))
    act(() => window.dispatchEvent(new Event('pagehide')))
    await progressSaved()
    expect(puts).toEqual([])
    press('PageDown')
    act(() => boundaryPill(host)?.click())
    const commit = transition.mock.calls[1][0].commitOutgoing
    commit()
    commit()
    await progressSaved()
    expect(puts).toEqual([
      expect.objectContaining({
        edition: 'en',
        slot: 4,
        end: { kind: 'epub', revision: 'the-served-revision' },
      }),
    ])
  })

  it('does not send again the finish the asked edition opened at', async () => {
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const { host, transition, puts } = await handoffReader(
      { handoff: { startEdition: 'en' } },
      [
        { edition: 'ja', slot: 1, updated: 't2', save: 's-ja-1' },
        {
          edition: 'en',
          slot: 4,
          end: { kind: 'epub', revision: 'the-served-revision' },
          updated: 't1',
          save: 's-en-end',
        },
      ],
    )
    const text = host.querySelector<HTMLElement>('.book-text')!
    expect(text.dataset.edition).toBe('en')
    expect(text.scrollLeft).toBe(2 * 600)
    layoutEnding(host)
    press('PageDown')
    act(() => boundaryPill(host)?.click())
    expect(transition).toHaveBeenCalledTimes(1)
    act(() => transition.mock.calls[0][0].commitOutgoing())
    await progressSaved()
    expect(puts).toEqual([])
  })

  it('does not send again the finish of another edition gone to from an asked one with no place', async () => {
    paged()
    paging([0, 0, 0, 0, 0, 0])
    const { host, transition, puts } = await handoffReader(
      { handoff: { startEdition: 'ja' } },
      [
        {
          edition: 'en',
          slot: 0,
          end: { kind: 'epub', revision: 'the-served-revision' },
          updated: 't1',
          save: 's-en-end',
        },
      ],
    )
    const read = () =>
      host.querySelector<HTMLElement>('.book-text')?.dataset.edition
    expect(read()).toBe('ja')
    // All in one frame, so no save of the edition gone to comes between.
    press(' ')
    expect(read()).toBe('en')
    layoutEnding(host)
    press('PageDown')
    act(() => boundaryPill(host)?.click())
    expect(transition).toHaveBeenCalledTimes(1)
    act(() => transition.mock.calls[0][0].commitOutgoing())
    await progressSaved()
    expect(puts).toEqual([])
  })

  it('orders the outgoing finish after an earlier save for the same volume', async () => {
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const { host, fetch, transition, puts } = await handoffReader(
      {},
      { edition: 'en', slot: 5 },
    )
    layoutEnding(host)
    const writing = deferred<Response>()
    onTestFinished(() => writing.resolve(new Response(null, { status: 204 })))
    fetch.mockImplementationOnce(() => writing.promise)
    const pending = putProgress('w', { edition: 'en', slot: 4 })
    press('PageDown')
    act(() => boundaryPill(host)?.click())
    transition.mock.calls[0][0].commitOutgoing()
    await flush()
    expect(puts).toEqual([])
    writing.resolve(new Response(null, { status: 204 }))
    await pending
    await progressSaved()
    expect(puts).toEqual([
      expect.objectContaining({
        edition: 'en',
        slot: 4,
        end: { kind: 'epub', revision: 'the-served-revision' },
      }),
    ])
  })

  it('flushes pending notes when a previous volume promotes', async () => {
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const { host, transition, written, puts } = await handoffReader(
      {},
      { edition: 'en', slot: 0 },
    )
    press('n')
    press('Escape')
    press('ArrowLeft')
    act(() => boundaryPill(host)?.click())
    expect(written).toEqual([])
    transition.mock.calls[0][0].commitOutgoing()
    await land()
    expect(written).toEqual([
      {
        work: 'w',
        notes: [expect.objectContaining({ edition: 'en', slot: 0 })],
      },
    ])
    expect(puts).toEqual([])
  })
})

/** `scrollIntoView`'s targets, by `data-block`. */
function scrolledTo(): string[] {
  const calls = vi.mocked(Element.prototype.scrollIntoView).mock.contexts
  return calls.map((el) => (el as HTMLElement).dataset.block ?? '')
}

/** Blocks before `first` are scrolled past the top of the text. */
function scrolledPast(first: number) {
  vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(
    function (this: Element) {
      const block = (this as HTMLElement).dataset?.block
      const bottom = block === undefined ? 0 : Number(block) < first ? -10 : 100
      return { top: 0, bottom } as DOMRect
    },
  )
}

async function opened(
  saved?: { edition: string; slot: number },
  sent: unknown = book,
  notes: Note[] = [],
  admin = false,
) {
  const { fetch, puts, written, pinned } = server(saved, sent, notes)
  vi.stubGlobal('fetch', fetch)
  Element.prototype.scrollIntoView = vi.fn()
  const onLeave = vi.fn()
  const reader = <BookReader work="w" onLeave={onLeave} />
  const host = mount(
    admin ? <GateContext value={administrator}>{reader}</GateContext> : reader,
  )
  await land()
  return { host, onLeave, puts, written, pinned, fetch }
}

function press(key: string, init: KeyboardEventInit = {}): KeyboardEvent {
  const event = new KeyboardEvent('keydown', {
    key,
    cancelable: true,
    ...init,
  })
  act(() => {
    window.dispatchEvent(event)
  })
  return event
}

let clock = 0

/** When the next touch starts: each far enough from the last not to be a double tap. */
function later(): number {
  clock += 10_000
  return clock
}

/**
 * A press and release on `on`, the text by default, `travel` pixels down and
 * `sideways` across, `held` milliseconds long and starting at `at`, by the
 * kind of pointer `by` names where it names one.
 */
function touch(
  host: HTMLElement,
  {
    on,
    travel = 0,
    sideways = 0,
    held = 0,
    at = later(),
    x = 100,
    y = 100,
    by,
  }: {
    on?: Element | null
    travel?: number
    sideways?: number
    x?: number
    y?: number
    held?: number
    at?: number
    by?: 'mouse' | 'touch'
  } = {},
  /** Whether a tap's wait, `TAP_MS`, runs out before the next touch. */
  waited = true,
) {
  const target = on ?? host.querySelector('.book-text')
  const pointer = (type: string, x: number, y: number, time: number) => {
    const event = new PointerEvent(type, {
      clientX: x,
      clientY: y,
      bubbles: true,
      pointerType: by,
    })
    Object.defineProperty(event, 'timeStamp', { value: time })
    return event
  }
  const faked = vi.isFakeTimers()
  if (!faked) vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
  act(() => {
    target?.dispatchEvent(pointer('pointerdown', x, y, at))
    target?.dispatchEvent(
      pointer('pointerup', x + sideways, y + travel, at + held),
    )
  })
  if (waited) act(() => vi.advanceTimersByTime(200))
  if (!faked) vi.useRealTimers()
}

const tap = (host: HTMLElement, travel = 0) => touch(host, { travel })

/** A double tap on block `block`, its taps 150 ms apart, starting at `at`. */
function doubleTap(host: HTMLElement, block: number, at = later()) {
  const on = host.querySelector(`.book-text [data-block="${block}"]`)
  touch(host, { on, at })
  touch(host, { on, at: at + 150 })
}

/**
 * A paged text 600 px wide, starting at the left edge, each block `i` on page
 * `pages[i]`, or running from one page to another, `[first, last]`, and each
 * figure, in the order drawn, on page `figures[i]`, or page 0, both read as
 * measured, so a test may change them; turned by `scrollTo`, which scrolls
 * as a browser would. When not paged, the blocks before `above` are scrolled
 * past. Answers the page shown.
 */
function paging(
  pages: (number | [number, number])[],
  above = 0,
  figures: number[] = [],
) {
  let left = 0
  const isText = (el: Element) => el.classList.contains('book-text')
  const span = (el: Element) => {
    const figure = [...document.querySelectorAll('[data-figure]')].indexOf(el)
    const on =
      figure >= 0
        ? (figures[figure] ?? 0)
        : (pages[Number((el as HTMLElement).dataset.block)] ?? 0)
    return typeof on === 'number' ? [on, on] : on
  }
  /** One line's box on page `page`, as the page shown places it. */
  const line = (page: number, bottom: number) => {
    const at = page * 600 - left + 24
    return { left: at, right: at + 552, top: 0, bottom } as DOMRect
  }
  // Counted as asked, so a test that changes `pages` or `figures` in place,
  // as an image loading would, lengthens the book.
  const last = () =>
    Math.max(
      ...pages.map((on) => (typeof on === 'number' ? on : on[1])),
      ...figures,
    )
  vi.spyOn(Element.prototype, 'clientWidth', 'get').mockImplementation(
    function (this: Element) {
      return isText(this) ? 600 : 0
    },
  )
  vi.spyOn(Element.prototype, 'scrollLeft', 'get').mockImplementation(
    () => left,
  )
  vi.spyOn(Element.prototype, 'scrollWidth', 'get').mockImplementation(
    function (this: Element) {
      return isText(this) ? (last() + 1) * 600 : 0
    },
  )
  Element.prototype.scrollTo = vi.fn(function (
    this: Element,
    to?: ScrollToOptions | number,
  ) {
    const was = left
    left = typeof to === 'object' ? (to.left ?? left) : left
    if (left !== was) this.dispatchEvent(new Event('scroll'))
  }) as Element['scrollTo']
  vi.spyOn(Element.prototype, 'getClientRects').mockImplementation(function (
    this: Element,
  ) {
    const [first, end] = span(this)
    return [line(first, 100), line(end, 100)] as unknown as DOMRectList
  })
  // The reading area's box as the text's, a page that fills its window, so a
  // tap's thirds are the same of either.
  vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(
    function (this: Element) {
      if (isText(this) || this.classList.contains('book-area')) {
        return {
          left: 0,
          right: 600,
          width: 600,
          top: 0,
          bottom: 800,
        } as DOMRect
      }
      const block = Number((this as HTMLElement).dataset.block)
      const [first, end] = span(this)
      const bottom = block < above ? -10 : 100
      return {
        ...line(first, bottom),
        right: line(end, bottom).right,
      } as DOMRect
    },
  )
  return () => left / 600
}

const paged = (mode = 'scroll') => saveBookLayout({ mode, paged: true })

/** A note, `over` the parts a test cares about. */
const note = (over: Partial<Note>): Note => ({
  id: 'n',
  edition: 'en',
  slot: 0,
  body: '',
  color: 'amber',
  created: '2026-11-15T10:00:00.000Z',
  updated: '2026-11-15T10:00:00.000Z',
  ...over,
})

/** A highlight, id `h`, on `edition`'s block `slot` from `start` up to `end`. */
const highlightOn = (
  edition: string,
  slot: number,
  start: number,
  end: number,
) => note({ id: 'h', edition, slot, text: { start, end } })

/** Where character `offset` of block `block`'s own words is, past the asides set among them. */
function pointIn(
  host: HTMLElement,
  block: number,
  offset: number,
): [Node, number] {
  const words = host.querySelector(
    `[data-block="${block}"] [data-text]`,
  ) as Node
  const walker = document.createTreeWalker(words, NodeFilter.SHOW_TEXT, {
    acceptNode: (node) =>
      node.parentElement?.closest('[data-aside]')
        ? NodeFilter.FILTER_REJECT
        : NodeFilter.FILTER_ACCEPT,
  })
  let left = offset
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    const length = node.textContent?.length ?? 0
    if (left <= length) return [node, left]
    left -= length
  }
  throw new Error(`block ${block} has no character ${offset}`)
}

/** Select block `block`'s own words from `start` up to `end`, across the spans its sentences are drawn in. */
function select(host: HTMLElement, block: number, start: number, end: number) {
  const range = document.createRange()
  range.setStart(...pointIn(host, block, start))
  range.setEnd(...pointIn(host, block, end))
  window.getSelection()?.removeAllRanges()
  window.getSelection()?.addRange(range)
}

/** Let the notes' write, a moment after the last change, land. */
async function saved() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 750))
  })
  await land()
}

async function savedProgress() {
  await act(() => new Promise((done) => requestAnimationFrame(done)))
  await act(async () => vi.advanceTimersByTime(1000))
  vi.useRealTimers()
  await land()
}

/** The peek's text, and the language it is set in. */
/** `en`'s second block is two sentences, each of which `ko` gives a block. */
const sentenced = {
  title: 'Sentences',
  hub: 'en',
  editions: {
    en: {
      label: 'English',
      language: 'en',
      blocks: [
        { text: 'CHAPTER ONE', heading: true, sentences: [[0, 11]] },
        {
          text: 'Who asked. Nobody knew.',
          heading: false,
          sentences: [
            [0, 10],
            [11, 23],
          ],
        },
      ],
    },
    ko: {
      label: 'Korean',
      language: 'ko',
      blocks: [
        { text: '1장', heading: true, sentences: [[0, 2]] },
        { text: '누가 물었다.', heading: false, sentences: [[0, 7]] },
        { text: '아무도 몰랐다.', heading: false, sentences: [[0, 8]] },
      ],
    },
  },
  alignments: [
    {
      to: 'ko',
      pins: [],
      links: [
        [0, 1, 0, 1],
        [1, 2, 1, 3],
      ],
      sentences: [
        [0, 1, 0, 1],
        [1, 2, 1, 2],
        [2, 3, 2, 3],
      ],
    },
  ],
}

/** `sentenced` with a French edition too, its second block two sentences as English's is. */
const three = {
  ...sentenced,
  editions: {
    ...sentenced.editions,
    fr: {
      label: 'French',
      language: 'fr',
      blocks: [
        { text: 'UN', heading: true, sentences: [[0, 2]] },
        {
          text: 'Qui demanda. Personne.',
          heading: false,
          sentences: [
            [0, 12],
            [13, 22],
          ],
        },
      ],
    },
  },
  alignments: [
    ...sentenced.alignments,
    {
      to: 'fr',
      pins: [],
      links: [
        [0, 1, 0, 1],
        [1, 2, 1, 2],
      ],
      sentences: [
        [0, 1, 0, 1],
        [1, 2, 1, 2],
        [2, 3, 2, 3],
      ],
    },
  ],
}

/** `book` with English a short heading and a paragraph of 100 characters. */
const headed = {
  ...book,
  editions: {
    ...book.editions,
    en: {
      ...book.editions.en,
      blocks: [
        { text: 'CHAPTER ONE', heading: true, sentences: [[0, 11]] },
        { text: 'x'.repeat(100), heading: false, sentences: [[0, 100]] },
      ],
    },
  },
}

const peeked = (host: HTMLElement) => {
  const peek = host.querySelector<HTMLElement>('.book-peek')
  return (
    peek && [
      peek.closest('[data-block]')?.getAttribute('data-block'),
      peek.lang,
      peek.textContent,
    ]
  )
}

/** The blocks lit. */
const lit = (host: HTMLElement) =>
  [...host.querySelectorAll<HTMLElement>('.book-text [data-lit]')].map(
    (b) => b.dataset.block,
  )

/** The readout row's text, without its Contents button. */
const readout = (host: HTMLElement) =>
  host.querySelector('.reader-readout span')?.textContent

/** The edition drawn, told by its first block. */
const edition = (host: HTMLElement) =>
  host.querySelector('.book-text [data-block="0"]')?.textContent

/**
 * The top bar's layout button of these words. It throws on a miss, so a test
 * that switches by a name the bar does not show fails there, rather than
 * skipping the switch and passing on what follows.
 */
function layoutButton(host: HTMLElement, name: string): HTMLElement {
  const button = [
    ...host.querySelectorAll<HTMLElement>('[aria-label="Layout"] button'),
  ].find((b) => b.textContent === name)
  if (!button) throw new Error(`no layout button named "${name}"`)
  return button
}

/** The top bar's editions menu opened by its button, where it is not open. */
function editionsOpened(host: HTMLElement) {
  const opener = host.querySelector<HTMLElement>(
    '.reader-top-bar [aria-haspopup="menu"]',
  )
  if (!opener) throw new Error('no editions menu in the top bar')
  if (opener.getAttribute('aria-expanded') !== 'true') act(() => opener.click())
}

/**
 * The editions menu's item of these words chosen. It throws on a miss, as
 * `layoutButton` does.
 */
async function layoutTo(host: HTMLElement, name: string) {
  editionsOpened(host)
  const item = [
    ...host.querySelectorAll<HTMLElement>('[role="menu"] [role^="menuitem"]'),
  ].find((i) => i.textContent === name)
  if (!item) throw new Error(`no editions menu item named "${name}"`)
  act(() => item.click())
  await laidOut()
}

/**
 * Let a change asked of the text's layout be drawn on its control, and then
 * the text be laid out for it: a frame, and a timer set within it. Awaited
 * too where the change should do nothing, which is not seen before.
 */
async function laidOut() {
  await act(
    () => new Promise((done) => requestAnimationFrame(() => setTimeout(done))),
  )
}

/** The settings dialog, while it is open. */
const settingsOf = (host: ParentNode) =>
  host.querySelector('.book-settings')?.closest('[role="dialog"]') ?? null

/**
 * A speech engine that speaks nothing: what it was asked to say, each
 * utterance's `start` and `end` fired when a test says, and the voices it has.
 */
function voices(listed: { lang: string; name: string }[] = []) {
  const spoken: SpeechSynthesisUtterance[] = []
  const cancel = vi.fn()
  vi.stubGlobal('speechSynthesis', {
    getVoices: () => listed,
    speak: (u: SpeechSynthesisUtterance) => spoken.push(u),
    cancel,
  })
  vi.stubGlobal(
    'SpeechSynthesisUtterance',
    class {
      lang = ''
      rate = 1
      voice: unknown = null
      onstart?: () => void
      onend?: () => void
      onerror?: () => void
      readonly text: string
      constructor(text: string) {
        this.text = text
      }
    },
  )
  const starts = () =>
    act(() =>
      spoken.at(-1)?.onstart?.(new Event('start') as SpeechSynthesisEvent),
    )
  const ends = () =>
    act(() => spoken.at(-1)?.onend?.(new Event('end') as SpeechSynthesisEvent))
  return { spoken, cancel, starts, ends }
}

const litSentences = (host: HTMLElement) =>
  [...host.querySelectorAll('[data-sentence][data-lit]')].map(
    (el) => el.textContent,
  )

beforeEach(() => {
  vi.stubGlobal('localStorage', fakeStorage())
  saveBookLayout()
})

afterEach(() => {
  clearBookPreload()
  vi.useRealTimers()
  vi.unstubAllGlobals()
  vi.restoreAllMocks()
})

describe('BookReader', () => {
  it('opens on the hub at its start, a heading drawn as one, the bars hidden', async () => {
    const { host } = await opened()
    expect(edition(host)).toBe('CHAPTER ONE')
    expect(host.querySelector('.book-text h2')?.textContent).toBe('CHAPTER ONE')
    expect(host.querySelectorAll('[data-block]')).toHaveLength(6)
    expect(scrolledTo()).toEqual(['0'])
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    expect(document.title).toContain('The Book')
  })

  it('draws plain blocks without building runs, keeping text nodes and absolute sentence IDs', async () => {
    const pieces = vi.spyOn(bookNotes, 'pieces')
    const text = ' \tA😀 \n B!  '
    const { host } = await opened(undefined, {
      ...book,
      editions: {
        en: {
          ...book.editions.en,
          blocks: [
            book.editions.en.blocks[0],
            {
              text,
              heading: false,
              sentences: [
                [2, 5],
                [8, 9],
                [9, 10],
              ],
              marks: [],
            },
            { text: ' no sentences here ', heading: false, sentences: [] },
          ],
        },
      },
      alignments: [],
    })
    const nodes = host.querySelector('[data-block="1"] [data-text]')?.childNodes
    expect(
      Array.from(nodes ?? [], (node) => [
        node instanceof Element ? node.getAttribute('data-sentence') : null,
        node.textContent,
      ]),
    ).toEqual([
      [null, ' \t'],
      ['1', 'A😀'],
      [null, ' \n '],
      ['2', 'B'],
      ['3', '!'],
      [null, '  '],
    ])
    const unsplit = host.querySelector('[data-block="2"] [data-text]')
    expect(unsplit?.textContent).toBe(' no sentences here ')
    expect(unsplit?.children).toHaveLength(0)
    expect(pieces).not.toHaveBeenCalled()
  })

  it('keeps a native selection in the second sentence when a delayed highlight lands on the first', async () => {
    const { fetch } = server(undefined, sentenced)
    const notes = deferred<Response>()
    vi.stubGlobal('fetch', (url: string, init?: RequestInit) =>
      url === '/api/works/w/notes' ? notes.promise : fetch(url, init),
    )
    Element.prototype.scrollIntoView = vi.fn()
    const host = mount(<BookReader work="w" onLeave={() => {}} />)
    await land()
    const second = host.querySelector('[data-block="1"] [data-sentence="2"]')
    const text = second?.firstChild
    if (!text) throw new Error('The second sentence has no text node')
    const selection = window.getSelection()
    if (!selection) throw new Error('No native selection')
    const range = document.createRange()
    range.setStart(text, 0)
    range.setEnd(text, 6)
    selection.removeAllRanges()
    selection.addRange(range)
    onTestFinished(() => selection.removeAllRanges())
    expect(selection.toString()).toBe('Nobody')

    const highlight = bookNotes.newNote('en', 1, 'yellow', new Date(0), {
      start: 0,
      end: 3,
    })
    await flush(() =>
      notes.resolve(
        Response.json(
          { work: 'w', notes: [highlight] },
          { headers: { etag: '"notes"' } },
        ),
      ),
    )
    await land()
    expect(host.querySelector('[data-sentence="1"] mark')?.textContent).toBe(
      'Who',
    )
    expect(selection.toString()).toBe('Nobody')
    expect(second?.firstChild).toBe(text)
    expect(selection.anchorNode).toBe(text)
    expect(selection.focusNode).toBe(text)
  })

  it('resumes the saved edition at its saved block', async () => {
    const { host } = await opened({ edition: 'ko', slot: 2 })
    expect(edition(host)).toBe('1장')
    expect(scrolledTo()).toEqual(['2'])
  })

  function withSpeculation(response: Promise<Response>) {
    const { fetch } = server({ edition: 'ko', slot: 2 })
    const opened = vi.fn(async (url: string, init?: RequestInit) =>
      url === '/api/works/w/book' &&
      new Headers(init?.headers).get('if-none-match') === '"book"'
        ? new Response(null, { status: 304, headers: { etag: '"book"' } })
        : fetch(url, init),
    )
    opened.mockImplementationOnce(() => response)
    vi.stubGlobal('fetch', opened)
    Element.prototype.scrollIntoView = vi.fn()
    preloadBook('w')
    return {
      bookGets: () =>
        opened.mock.calls
          .filter(([url]) => url === '/api/works/w/book')
          .map(([, init]) => init),
      progressGets: () =>
        opened.mock.calls.filter(
          ([url, init]) => url === '/api/works/w/progress' && !init,
        ),
    }
  }

  const conditionalBookGet = {
    cache: 'no-store',
    headers: { 'If-None-Match': '"book"' },
    signal: expect.any(AbortSignal),
  }

  it('validates once across StrictMode replay and restores fresh progress', async () => {
    const speculative = deferred<Response>()
    const { bookGets, progressGets } = withSpeculation(speculative.promise)
    function Reader() {
      const navigate = useNavigate()
      return <BookReader work="w" onLeave={() => navigate(-1)} />
    }
    const host = mount(
      <StrictMode>
        <MemoryRouter initialEntries={['/', '/book/w']} initialIndex={1}>
          <Routes>
            <Route path="/" element={<Link to="/book/w">Reopen</Link>} />
            <Route path="/book/w" element={<Reader />} />
          </Routes>
        </MemoryRouter>
      </StrictMode>,
    )
    await land()
    expect(bookGets()).toEqual([
      { priority: 'low', signal: expect.any(AbortSignal) },
    ])
    expect(progressGets().length).toBeGreaterThan(0)
    expect(host.querySelector('.book-text')).toBeNull()

    await flush(() =>
      speculative.resolve(Response.json(book, { headers: { etag: '"book"' } })),
    )
    expect(edition(host)).toBe('1장')
    expect(scrolledTo()).toEqual(['2'])
    expect(bookGets()).toEqual([
      { priority: 'low', signal: expect.any(AbortSignal) },
      conditionalBookGet,
    ])

    await flush(() => press('Escape'))
    const earlierProgressReads = progressGets().length
    const reopen = host.querySelector<HTMLAnchorElement>('a[href="/book/w"]')
    expect(reopen).not.toBeNull()
    await flush(() => reopen?.click())
    await land()
    expect(edition(host)).toBe('1장')
    expect(bookGets()).toEqual([
      { priority: 'low', signal: expect.any(AbortSignal) },
      conditionalBookGet,
      undefined,
    ])
    expect(progressGets().length).toBeGreaterThan(earlierProgressReads)
  })

  it('uses the normal GET if a live consumed body cannot parse', async () => {
    const speculative = deferred<Response>()
    const { bookGets } = withSpeculation(speculative.promise)
    const host = mount(<BookReader work="w" onLeave={vi.fn()} />)
    await land()
    expect(bookGets()).toHaveLength(1)
    await flush(() =>
      speculative.resolve(new Response('{', { headers: { etag: '"book"' } })),
    )
    expect(edition(host)).toBe('1장')
    expect(bookGets()).toEqual([
      { priority: 'low', signal: expect.any(AbortSignal) },
      conditionalBookGet,
      undefined,
    ])
  })

  it('does not fall back if a consumed body cannot parse after departure', async () => {
    const speculative = new Response('{', { headers: { etag: '"book"' } })
    const body = await speculative.blob()
    const decoded = deferred<string>()
    const text = vi.spyOn(body, 'text').mockReturnValue(decoded.promise)
    vi.spyOn(speculative, 'blob').mockResolvedValue(body)
    const { bookGets } = withSpeculation(Promise.resolve(speculative))
    mount(<BookReader work="w" onLeave={vi.fn()} />)
    await land()
    expect(bookGets()).toEqual([
      { priority: 'low', signal: expect.any(AbortSignal) },
      conditionalBookGet,
    ])
    expect(text).toHaveBeenCalledOnce()

    rerender(null)
    await flush(() => decoded.resolve('{'))
    expect(bookGets()).toHaveLength(2)
  })

  it('shows the bars on a tap: the title, the edition, and where the reader is', async () => {
    const { host } = await opened()
    tap(host)
    expect(host.querySelector('.reader-title-work')?.textContent).toBe(
      'The Book',
    )
    expect(host.querySelector('.reader-title-edition')?.textContent).toBe(
      'English',
    )
    expect(readout(host)).toBe(
      '0% · <1m read · CHAPTER ONE · 0% of the chapter',
    )
    const layouts = host.querySelectorAll('[aria-label="Layout"] button')
    expect(
      [...layouts].map((b) => [b.textContent, b.getAttribute('aria-pressed')]),
    ).toEqual([['Page turning', 'false']])
    expect(
      host.querySelector('.reader-top-bar [aria-haspopup="menu"]')?.textContent,
    ).toBe('Editions: One edition')
    tap(host)
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })

  it('takes a press that travels as a scroll, not a tap', async () => {
    const { host } = await opened()
    tap(host, 40)
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })

  it('takes a press that moves as far as the page reader allows on each axis as a tap', async () => {
    const { host } = await opened()
    touch(host, { travel: 10, sideways: 10 })
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    touch(host, { travel: 11 })
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    touch(host, { sideways: 11 })
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
  })

  /** The keyboard brought the bars up, so they are its to take away, focus in them or not (O419). */
  it('shows the bars on Tab, and hides them on Escape', async () => {
    const { host, onLeave } = await opened()
    press('Tab')
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    press('Escape')
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    expect(onLeave).not.toHaveBeenCalled()
  })

  /** A tap takes the bars from the keyboard: hidden by one and brought back by another, they are the tap's. */
  it('leaves the reader on Escape through bars a tap brought back after Tab showed them (O419)', async () => {
    const { host, onLeave } = await opened()
    press('Tab')
    tap(host)
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    tap(host)
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    press('Escape')
    expect(onLeave).toHaveBeenCalledOnce()
  })

  it('leaves the reader on Escape through bars a tap brought up (O419)', async () => {
    const { host, onLeave } = await opened()
    tap(host)
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    press('Escape')
    expect(onLeave).toHaveBeenCalledOnce()
  })

  it('shows its ? its name and its key as hover text, as the comic reader’s does', async () => {
    const { host } = await opened()
    tap(host)
    expect(
      [...host.querySelectorAll('.reader-help')].map((b) => [
        b.getAttribute('aria-label'),
        b.getAttribute('title'),
      ]),
    ).toEqual([['Help', 'Help (?)']])
  })

  /**
   * `styles/reader.css` lays the row out by these marks rather than by what
   * the row holds: `data-buttons` always, as Contents, Search and Look up
   * words are always there, and `data-help` with Help, which is always drawn.
   */
  it('marks its readout row as holding buttons and Help', async () => {
    const { host } = await opened()
    tap(host)
    const row = host.querySelector('.reader-readout') as HTMLElement
    expect([
      row.getAttribute('data-help'),
      row.querySelector('.reader-help') !== null,
      row.getAttribute('data-buttons'),
    ]).toEqual(['', true, ''])
  })

  it('opens settings on s and help on ?, and Escape closes the panel before the bars', async () => {
    const { host } = await opened()
    tap(host)
    press('s')
    expect(settingsOf(host)).not.toBeNull()
    press('?')
    const help = host.querySelector('[aria-label="Keyboard help"]')
    expect(help?.textContent).toContain(
      'switch to the next edition, at the same place',
    )
    expect(settingsOf(host)).toBeNull()
    press('Escape')
    expect(host.querySelector('[aria-label="Keyboard help"]')).toBeNull()
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
  })

  it('closes settings on Escape with focus on a slider or a radio in them, whose arrows stay their own', async () => {
    const { host } = await opened()
    for (const pick of [
      'input[type="range"]',
      'input[type="radio"]',
    ] as const) {
      press('s')
      const control = settingsOf(host)?.querySelector<HTMLInputElement>(pick)
      if (!control) throw new Error(`no ${pick} in the settings`)
      act(() => control.focus())
      const arrow = new KeyboardEvent('keydown', {
        key: 'ArrowRight',
        bubbles: true,
        cancelable: true,
      })
      act(() => {
        control.dispatchEvent(arrow)
      })
      expect(arrow.defaultPrevented).toBe(false)
      expect(settingsOf(host)).not.toBeNull()
      act(() => {
        control.dispatchEvent(
          new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }),
        )
      })
      expect(settingsOf(host)).toBeNull()
    }
  })

  it('opens and closes settings from the bar, where the text is set and reset', async () => {
    const { host } = await opened()
    tap(host)
    const button = (text: string) =>
      [...host.querySelectorAll('button')].find((b) => b.textContent === text)
    act(() => button('Settings')?.click())
    const settings = settingsOf(host)
    expect(settings).not.toBeNull()
    expect(
      [...(settings?.querySelectorAll('h2, h3, legend') ?? [])].map(
        (h) => h.textContent,
      ),
    ).not.toContain('Motion')
    const size = [...(settings?.querySelectorAll('label') ?? [])].find(
      (label) => label.textContent === 'Size',
    )
    const box = host.querySelector<HTMLInputElement>(
      `#${CSS.escape(size?.htmlFor ?? '')}`,
    ) as HTMLInputElement
    expect(box.type).toBe('range')
    await typeInto(box, '24')
    await laidOut()
    const style = () => host.querySelector<HTMLElement>('.book-text')?.style
    expect(style()?.getPropertyValue('--book-text-size')).toBe('24px')
    act(() => button('Reset to defaults')?.click())
    await laidOut()
    expect(style()?.getPropertyValue('--book-text-size')).toBe('18px')
    act(() => button('Account…')?.click())
    expect(host.querySelector('[data-testid="account"]')).not.toBeNull()
    expect(settingsOf(host)).toBeNull()
    press('s')
    act(() => button('Close')?.click())
    expect(settingsOf(host)).toBeNull()
  })

  it('closes the editions menu on Escape, leaving the bars and the reader as they were', async () => {
    const { host, onLeave } = await opened()
    tap(host)
    editionsOpened(host)
    act(() => {
      document.activeElement?.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        }),
      )
    })
    expect(host.querySelector('[role="menu"]')).toBeNull()
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    expect(onLeave).not.toHaveBeenCalled()
  })

  it('keeps the editions compared through a Reset in settings', async () => {
    saveBookLayout({ mode: 'compare', paged: false })
    const { host } = await opened()
    expect(host.querySelector('[data-compared]')).not.toBeNull()
    press('s')
    const button = (text: string) =>
      [...host.querySelectorAll('button')].find((b) => b.textContent === text)
    act(() => button('Reset to defaults')?.click())
    await laidOut()
    expect(host.querySelector('[data-compared]')).not.toBeNull()
    expect(
      JSON.parse(localStorage.getItem('taiyaku.prefs.book-layout') ?? '{}')
        .mode,
    ).toBe('compare')
  })

  describe('as a demo’s visitor starts', () => {
    const one = {
      ...book,
      editions: { en: book.editions.en },
      alignments: [],
    }
    /** The reader opened afresh, as a page load does, by such an account. */
    async function openedAs(visitor?: boolean, sent: unknown = book) {
      vi.stubGlobal('fetch', server(undefined, sent).fetch)
      Element.prototype.scrollIntoView = vi.fn()
      const who = { ...administrator.who, admin: false, visitor }
      const host = mount(
        <GateContext value={{ ...administrator, who }}>
          <BookReader work="w" onLeave={vi.fn()} />
        </GateContext>,
      )
      await land()
      return host
    }
    const stored = () =>
      JSON.parse(localStorage.getItem('taiyaku.prefs.book-layout') ?? '{}')
    const compared = (host: HTMLElement) =>
      host.querySelector('[data-compared]') !== null
    const menu = (host: HTMLElement) =>
      host.querySelector('.reader-top-bar [aria-haspopup="menu"]')?.textContent
    const reset = async (host: HTMLElement) => {
      press('s')
      const button = [...host.querySelectorAll('button')].find(
        (b) => b.textContent === 'Reset to defaults',
      )
      act(() => button?.click())
      await laidOut()
    }
    const inPages = (host: HTMLElement) =>
      host.querySelector('.book-text')?.hasAttribute('data-paged')

    beforeEach(() => {
      // Nothing of this reader's is stored, as in a browser new to it.
      localStorage.removeItem('taiyaku.prefs.book-layout')
      paging([0, 0, 1, 1, 2, 2])
    })

    it.each([
      ['a visitor', true, 'Editions: Compare editions'],
      [
        'an account the server says is no visitor',
        false,
        'Editions: One edition',
      ],
      [
        'an account of a server that says nothing',
        undefined,
        'Editions: One edition',
      ],
    ])('opens a book of two for %s', async (_, visitor, words) => {
      const host = await openedAs(visitor)
      expect(compared(host)).toBe(visitor === true)
      press('Tab')
      expect(menu(host)).toBe(words)
    })

    it('stores no edition view a visitor did not choose, whatever else they set, so the next account starts in its own', async () => {
      const first = await openedAs(true)
      expect(stored()).not.toHaveProperty('mode')
      press('Tab')
      act(() => layoutButton(first, 'Page turning').click())
      await laidOut()
      expect(stored().paged).toBe(false)
      expect(stored()).not.toHaveProperty('mode')
      unmount(first)
      const next = await openedAs(true)
      expect(compared(next)).toBe(true)
      unmount(next)
      expect(compared(await openedAs())).toBe(false)
      expect(stored().mode).toBe('scroll')
    })

    it('opens a book of one for a visitor as for anyone, and compares the next book', async () => {
      const host = await openedAs(true, one)
      expect(compared(host)).toBe(false)
      expect(inPages(host)).toBe(true)
      expect(host.querySelectorAll('.book-row')).toHaveLength(0)
      press('Tab')
      expect(host.querySelector('.reader-top-bar')).not.toBeNull()
      expect(menu(host)).toBeUndefined()
      expect(stored()).not.toHaveProperty('mode')
      unmount(host)
      expect(compared(await openedAs(true))).toBe(true)
    })

    it.each(['scroll', 'interlinear', 'compare'])(
      'opens for a visitor in the edition view the browser holds, and leaves it held: %s',
      async (mode) => {
        localStorage.setItem(
          'taiyaku.prefs.book-layout',
          JSON.stringify({ mode }),
        )
        const host = await openedAs(true)
        expect(compared(host)).toBe(mode === 'compare')
        expect(host.querySelector('.book-interlinear') !== null).toBe(
          mode === 'interlinear',
        )
        expect(stored().mode).toBe(mode)
      },
    )

    it.each([
      ['a visitor', true],
      ['an ordinary account', undefined],
    ])(
      'holds for %s to an edition view stored before books opened in pages, moving it to pages once (O853)',
      async (_, visitor) => {
        localStorage.setItem(
          'taiyaku.prefs.book-layout',
          JSON.stringify({ mode: 'scroll', paged: false }),
        )
        const first = await openedAs(visitor)
        expect([compared(first), inPages(first)]).toEqual([false, true])
        press('Tab')
        act(() => layoutButton(first, 'Page turning').click())
        await laidOut()
        unmount(first)
        const next = await openedAs(visitor)
        expect([compared(next), inPages(next)]).toEqual([false, false])
        expect(stored()).toMatchObject({ mode: 'scroll', paged: false })
      },
    )

    it('keeps what a visitor chooses for every book after it, Compare editions chosen again too', async () => {
      const first = await openedAs(true)
      press('Tab')
      await layoutTo(first, 'One edition')
      expect(stored().mode).toBe('scroll')
      unmount(first)
      const next = await openedAs(true)
      expect(compared(next)).toBe(false)
      press('Tab')
      await layoutTo(next, 'Compare editions')
      expect(stored().mode).toBe('compare')
    })

    it('leaves a visitor’s edition view as it is at a reset: the default, or the one they chose', async () => {
      const host = await openedAs(true)
      await reset(host)
      expect(compared(host)).toBe(true)
      expect(stored()).not.toHaveProperty('mode')
      press('Escape')
      press('Tab')
      await layoutTo(host, 'One edition')
      await reset(host)
      expect(compared(host)).toBe(false)
      expect(stored().mode).toBe('scroll')
    })
  })

  it('switches editions from the menu, which offers Hide translation only while interlinear', async () => {
    const { host } = await opened()
    tap(host)
    editionsOpened(host)
    const names = () =>
      [...host.querySelectorAll('[role="menu"] [role^="menuitem"]')].map(
        (i) => i.textContent,
      )
    expect(names()).not.toContain('Hide translation')
    await layoutTo(host, 'Interlinear')
    expect(host.querySelector('.book-interlinear')).not.toBeNull()
    await layoutTo(host, 'Hide translation')
    expect(
      JSON.parse(localStorage.getItem('taiyaku.prefs.book-layout') ?? '{}')
        .hideTranslation,
    ).toBe(true)
  })

  // O431: by the "Back from reading" value the route read as the book
  // opened; a book mounted with none is given the series page's.
  it.each([
    [{}, 'account: password, API keys, and what is signed in'],
    [{ visitor: true }, 'account: what is signed in, and signing out'],
    [{ shared_login: true }, 'account: API keys, and what is signed in'],
  ])(
    'names A in help by what the account panel has, for %o',
    async (kind, words) => {
      const { fetch } = server()
      vi.stubGlobal('fetch', fetch)
      Element.prototype.scrollIntoView = vi.fn()
      const who = { ...administrator.who, admin: false, ...kind }
      const host = mount(
        <GateContext value={{ ...administrator, who }}>
          <BookReader work="w" onLeave={vi.fn()} />
        </GateContext>,
      )
      await land()
      press('?')
      const row = [
        ...host.querySelectorAll('[aria-label="Keyboard help"] dl > div'),
      ].find((one) => one.querySelector('kbd')?.textContent === 'A')
      expect(row?.querySelector('dd')?.textContent).toBe(words)
    },
  )

  it.each([
    [{ putsSeriesUnder: true }, 'back to the series, else where you came from'],
    [{ putsSeriesUnder: false }, 'back where you came from, else the library'],
    [{}, 'back to the series, else where you came from'],
  ])(
    'names L in help by where the way back goes, opened with %o (O431)',
    async (props, words) => {
      vi.stubGlobal('fetch', server().fetch)
      Element.prototype.scrollIntoView = vi.fn()
      const host = mount(<BookReader work="w" onLeave={vi.fn()} {...props} />)
      await land()
      press('?')
      const row = [
        ...host.querySelectorAll('[aria-label="Keyboard help"] dl > div'),
      ].find((one) => one.querySelector('kbd')?.textContent === 'L')
      expect(row?.querySelector('dd')?.textContent).toBe(words)
    },
  )

  it('closes help from its own button', async () => {
    const { host } = await opened()
    press('?')
    const close = [...host.querySelectorAll('button')].find(
      (b) => b.textContent === 'Close',
    )
    act(() => close?.click())
    expect(host.querySelector('[aria-label="Keyboard help"]')).toBeNull()
  })

  it('opens the account panel on A', async () => {
    const { host } = await opened()
    press('A')
    expect(host.querySelector('[data-testid="account"]')).not.toBeNull()
  })

  it('sets the text as the book-text settings say', async () => {
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ textSize: 24, lineSpacing: 2, columnWidth: 30 }),
    )
    const { host } = await opened()
    const style = host.querySelector<HTMLElement>('.book-text')?.style
    expect(style?.getPropertyValue('--book-text-size')).toBe('24px')
    expect(style?.getPropertyValue('--book-line-spacing')).toBe('2')
    expect(style?.getPropertyValue('--book-column-width')).toBe('720px')
  })

  it('applies a stored text size above 40 as 40', async () => {
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ textSize: 60 }),
    )
    const { host } = await opened()
    const style = host.querySelector<HTMLElement>('.book-text')?.style
    expect(style?.getPropertyValue('--book-text-size')).toBe('40px')
    expect(style?.getPropertyValue('--book-column-width')).toBe(`${34 * 40}px`)
  })

  it('draws a stored column width below 8 em as 8', async () => {
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ textSize: 40, columnWidth: 2 }),
    )
    const { host } = await opened()
    const style = host.querySelector<HTMLElement>('.book-text')?.style
    expect(style?.getPropertyValue('--book-column-width')).toBe('320px')
  })

  it('steps a stored text size above 40 down from 40', async () => {
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ textSize: 60 }),
    )
    const { host } = await opened()
    press('-')
    expect(
      host
        .querySelector<HTMLElement>('.book-text')
        ?.style.getPropertyValue('--book-text-size'),
    ).toBe('38px')
  })

  it('sets the typeface, the page, justification and indents, and the language', async () => {
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({
        typeface: 'sans',
        page: 'paper',
        justify: false,
        indent: true,
      }),
    )
    const { host } = await opened()
    const text = host.querySelector<HTMLElement>('.book-text')
    expect(text?.lang).toBe('en')
    expect(text?.dataset).toMatchObject({
      typeface: 'inter',
      page: 'paper',
    })
    expect(text?.dataset.justify).toBeUndefined()
    expect(text?.dataset.indent).toBe('true')
    press(' ')
    expect(host.querySelector<HTMLElement>('.book-text')?.lang).toBe('ko')
  })

  it('justifies and spaces paragraphs by default', async () => {
    const { host } = await opened()
    const text = host.querySelector<HTMLElement>('.book-text')
    expect(text?.dataset).toMatchObject({
      typeface: 'lora',
      page: 'oledBlack',
      justify: 'true',
      indent: 'true',
    })
  })

  it('lists the contents on t, a run of headings as one entry, and goes to one, staying open', async () => {
    const { host, puts } = await opened()
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('t')
    const panel = host.querySelector('[aria-label="Contents"]')
    const entries = [...(panel?.querySelectorAll('li button') ?? [])]
    expect(entries.map((b) => b.textContent)).toEqual([
      'CHAPTER ONE',
      'CHAPTER TWO · The End',
    ])
    expect(entries.map((b) => b.getAttribute('aria-current'))).toEqual([
      'true',
      'false',
    ])
    act(() => (entries[1] as HTMLElement | null)?.click())
    expect(scrolledTo().at(-1)).toBe('3')
    const current = host.querySelector(
      '[aria-label="Contents"] [aria-current="true"]',
    )
    expect(current?.textContent).toBe('CHAPTER TWO · The End')
    scrolledPast(3)
    await savedProgress()
    expect(puts).toEqual([expect.objectContaining({ edition: 'en', slot: 3 })])
    press('t')
    expect(host.querySelector('[aria-label="Contents"]')).toBeNull()
    press('Tab')
    expect(readout(host)).toBe('60% · <1m read · The End · 0% of the chapter')
  })

  it('closes the open panel on a tap on the text, leaving the bars as they were', async () => {
    const { host } = await opened()
    press('t')
    tap(host, 40)
    expect(host.querySelector('[aria-label="Contents"]')).not.toBeNull()
    tap(host)
    expect(host.querySelector('[aria-label="Contents"]')).toBeNull()
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })

  it('says an edition with no headings has no contents', async () => {
    const plain = {
      label: 'Plain',
      language: null,
      blocks: [{ text: 'x', heading: false, sentences: [[0, 1]] }],
    }
    const { host } = await opened(undefined, {
      ...book,
      hub: 'p',
      editions: { p: plain },
      alignments: [],
    })
    press('t')
    expect(
      host.querySelector('[aria-label="Contents"]')?.textContent,
    ).toContain('no headings')
    expect(host.querySelector<HTMLElement>('.book-text')?.lang).toBe('')
    press('Tab')
    expect(readout(host)).toBe('0% · <1m read')
  })

  it('opens and closes the contents from the bar', async () => {
    const { host } = await opened()
    tap(host)
    const button = (text: string) =>
      [...host.querySelectorAll('button')].find((b) => b.textContent === text)
    act(() => button('Contents')?.click())
    expect(host.querySelector('[aria-label="Contents"]')).not.toBeNull()
    expect(button('Contents')?.getAttribute('aria-expanded')).toBe('true')
    act(() => button('Close')?.click())
    expect(host.querySelector('[aria-label="Contents"]')).toBeNull()
    act(() => button('Contents')?.click())
    act(() => button('Contents')?.click())
    expect(host.querySelector('[aria-label="Contents"]')).toBeNull()
  })

  it('marks where each chapter starts on the progress line', async () => {
    const { host } = await opened()
    tap(host)
    const ticks = [
      ...host.querySelectorAll<HTMLElement>('.book-progress-tick'),
    ].map((tick) => tick.style.left)
    expect(ticks).toEqual(['0%', `${(34 / 57) * 100}%`])
  })

  it('lights the blocks a swap lands on, then puts the light out', async () => {
    const { host } = await opened()
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    scrolledPast(1)
    press(' ')
    expect(lit(host)).toEqual(['1', '2'])
    act(() => vi.advanceTimersByTime(1499))
    expect(lit(host)).toEqual(['1', '2'])
    act(() => vi.advanceTimersByTime(1))
    expect(lit(host)).toEqual([])
    vi.useRealTimers()
  })

  it('lights nothing where the swap lands on no counterpart', async () => {
    const { host } = await opened({ edition: 'en', slot: 4 })
    scrolledPast(4)
    press(' ')
    expect(lit(host)).toEqual([])
  })

  it('fades the light as motion does, and not at all where the device asks for reduced motion', async () => {
    const fade = (host: HTMLElement) =>
      host
        .querySelector<HTMLElement>('.book-text')
        ?.style.getPropertyValue('--book-lit-fade')
    expect(fade((await opened()).host)).toBe('600ms')
    vi.stubGlobal('matchMedia', (query: string) => ({
      matches: query === '(prefers-reduced-motion: reduce)',
      media: query,
    }))
    try {
      expect(fade((await opened()).host)).toBe('0ms')
    } finally {
      vi.unstubAllGlobals()
    }
  })

  it('draws the Help button, and lists help’s own keys, though a stored help setting says it is off', async () => {
    localStorage.setItem(
      'taiyaku.prefs.help',
      JSON.stringify({ enabled: false }),
    )
    const { host } = await opened()
    tap(host)
    expect(host.querySelector('.reader-help')).not.toBeNull()
    press('?')
    const keys = [
      ...host.querySelectorAll('[aria-label="Keyboard help"] dt kbd'),
    ].flatMap((kbd) => kbd.textContent?.split(' / '))
    expect(keys).toContain('?')
  })

  it('puts no transition on the bars where the device asks for reduced motion', async () => {
    vi.stubGlobal('matchMedia', (query: string) => ({
      matches: query === '(prefers-reduced-motion: reduce)',
      media: query,
      addEventListener: () => {},
      removeEventListener: () => {},
    }))
    try {
      const { host } = await opened()
      tap(host)
      const bars = [
        ...host.querySelectorAll<HTMLElement>(
          '.reader-top-bar, .reader-readout',
        ),
      ]
      expect(bars.length).toBeGreaterThan(0)
      expect(bars.map((b) => b.style.transition)).toEqual(bars.map(() => ''))
    } finally {
      vi.unstubAllGlobals()
    }
  })

  it('peeks on p at the next edition under the block at the top, until p again', async () => {
    const { host } = await opened()
    scrolledPast(1)
    press('p')
    expect(peeked(host)).toEqual(['1', 'ko', '“누구?”그가 물었다.'])
    expect(host.querySelector('.book-peek')?.getAttribute('aria-label')).toBe(
      'Korean',
    )
    press('p')
    expect(peeked(host)).toBeNull()
  })

  it('says when the next edition has nothing for the block peeked at', async () => {
    const { host } = await opened()
    scrolledPast(4)
    press('p')
    expect(peeked(host)).toEqual(['4', 'ko', 'Korean has nothing here.'])
  })

  it('peeks on a double tap at the block tapped, the bars as they were, and a double tap there again closes it', async () => {
    const { host } = await opened()
    doubleTap(host, 0)
    expect(peeked(host)).toEqual(['0', 'ko', '1장'])
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    doubleTap(host, 0)
    expect(peeked(host)).toBeNull()
  })

  it('closes a peek on a second double tap straight after, though the third click selected the paragraph', async () => {
    const { host } = await opened()
    const block = host.querySelector('.book-text [data-block="1"]') as Element
    doubleTap(host, 1, 50_000)
    expect(peeked(host)?.[0]).toBe('1')
    window.getSelection()?.selectAllChildren(block)
    doubleTap(host, 1, 50_300)
    expect(peeked(host)).toBeNull()
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })

  it('acts immediately on a middle tap, and a second tap within the double-tap window undoes the bars and peeks', async () => {
    const { host } = await opened()
    const on = host.querySelector('.book-text [data-block="1"]')
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    touch(host, { on, at: 60_000 }, false)
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    touch(host, { on, at: 60_199 }, false)
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    act(() => vi.advanceTimersByTime(1000))
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    expect(peeked(host)?.[0]).toBe('1')
    touch(host, { on, at: 70_000 }, false)
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    vi.useRealTimers()
  })

  it('takes two taps further apart than a double tap as two taps', async () => {
    const { host } = await opened()
    const on = host.querySelector('.book-text [data-block="1"]')
    touch(host, { on, at: 80_000 })
    touch(host, { on, at: 80_300 })
    expect(peeked(host)).toBeNull()
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })

  it('takes a third quick tap as a tap of its own', async () => {
    const { host } = await opened()
    const on = host.querySelector('.book-text [data-block="1"]')
    for (const at of [90_000, 90_100, 90_200]) touch(host, { on, at })
    expect(peeked(host)?.[0]).toBe('1')
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
  })

  it('peeks on a double tap at a sentence at the next edition’s sentence for it alone, lit until it closes', async () => {
    const { host } = await opened(undefined, sentenced)
    const second = host.querySelector('[data-block="1"] [data-sentence="2"]')
    touch(host, { on: second, at: 60_000 })
    touch(host, { on: second, at: 60_150 })
    expect(peeked(host)).toEqual(['1', 'ko', '아무도 몰랐다.'])
    expect(second?.hasAttribute('data-lit')).toBe(true)
    expect(
      host.querySelector('[data-sentence="1"]')?.hasAttribute('data-lit'),
    ).toBe(false)
    press('Escape')
    expect(peeked(host)).toBeNull()
    expect(second?.hasAttribute('data-lit')).toBe(false)
  })

  it('sets a sentence’s peek straight after it, the rest of the paragraph after the peek', async () => {
    const { host } = await opened(undefined, sentenced)
    const first = host.querySelector('[data-block="1"] [data-sentence="1"]')
    touch(host, { on: first, at: 62_000 })
    touch(host, { on: first, at: 62_150 })
    const peek = host.querySelector('.book-peek')
    expect(peek?.textContent).toBe('누가 물었다.')
    expect(peek?.previousElementSibling).toBe(first)
    expect(peek?.nextElementSibling?.getAttribute('data-sentence')).toBe('2')
    expect(host.querySelectorAll('.book-peek')).toHaveLength(1)
  })

  it('counts a highlight made with a peek open in the block’s own words alone', async () => {
    const { host, written } = await opened(undefined, sentenced)
    const first = host.querySelector('[data-block="1"] [data-sentence="1"]')
    touch(host, { on: first, at: 64_000 })
    touch(host, { on: first, at: 64_150 })
    expect(host.querySelector('.book-peek')).not.toBeNull()
    select(host, 1, 11, 17)
    touch(host, { travel: 40, at: 65_000 })
    const bar = host.querySelector('[role="toolbar"][aria-label="Selection"]')
    act(() =>
      (
        bar?.querySelector('[aria-label="rose"]') as HTMLElement | null
      )?.click(),
    )
    await saved()
    expect(written.at(-1)?.notes).toMatchObject([
      { edition: 'en', slot: 1, text: { start: 11, end: 17 } },
    ])
  })

  it('sets each sentence’s translation straight after it, interlinear', async () => {
    saveBookLayout({ mode: 'interlinear' })
    const { host } = await opened(undefined, sentenced)
    const lines = [...host.querySelectorAll<HTMLElement>('.book-interlinear')]
    expect(
      lines.map((l) => [
        l.previousElementSibling?.getAttribute('data-sentence'),
        l.textContent,
        l.lang,
      ]),
    ).toEqual([
      ['0', '1장', 'ko'],
      ['1', '누가 물었다.', 'ko'],
      ['2', '아무도 몰랐다.', 'ko'],
    ])
    press('Tab')
    expect(host.querySelector('.reader-title-edition')?.textContent).toBe(
      'English · Korean',
    )
  })

  it('shows a translation two sentences share once, after the second', async () => {
    saveBookLayout({ mode: 'interlinear' })
    const joined = {
      ...sentenced,
      alignments: [
        {
          ...sentenced.alignments[0],
          sentences: [
            [0, 1, 0, 1],
            [1, 3, 1, 3],
          ],
        },
      ],
    }
    const { host } = await opened(undefined, joined)
    const lines = [...host.querySelectorAll<HTMLElement>('.book-interlinear')]
    expect(lines.map((l) => [l.dataset.interlinear, l.textContent])).toEqual([
      ['0', '1장'],
      ['2', '누가 물었다. 아무도 몰랐다.'],
    ])
  })

  it('hides each translation until tapped, a tap there leaving the bars alone', async () => {
    saveBookLayout({ mode: 'interlinear', hideTranslation: true })
    const { host } = await opened(undefined, sentenced)
    const line = () =>
      host.querySelector<HTMLElement>('[data-interlinear="2"]') as HTMLElement
    expect(line().hasAttribute('data-hidden')).toBe(true)
    touch(host, { on: line(), at: 90_000 })
    expect(line().hasAttribute('data-hidden')).toBe(false)
    expect(
      host.querySelector('[data-interlinear="1"]')?.hasAttribute('data-hidden'),
    ).toBe(true)
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    touch(host, { on: line(), at: 91_000 })
    expect(line().hasAttribute('data-hidden')).toBe(true)
    // A second tap straight after one that revealed a line peeks; the bars
    // it never showed stay as they were.
    touch(host, { on: line(), at: 92_000 })
    touch(host, { on: line(), at: 92_250 })
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })

  it('reads aloud on r from the sentence at the top, lighting each as it is read, until r again', async () => {
    const speech = voices([{ lang: 'en-GB', name: 'Daniel' }])
    const { host } = await opened(undefined, sentenced)
    scrolledPast(1)
    press('r')
    expect(speech.spoken.map((u) => [u.text, u.lang, u.rate])).toEqual([
      ['Who asked.', 'en', 1],
    ])
    speech.starts()
    expect(litSentences(host)).toEqual(['Who asked.'])
    speech.ends()
    speech.starts()
    expect(litSentences(host)).toEqual(['Nobody knew.'])
    press('r')
    expect(speech.cancel).toHaveBeenCalledTimes(1)
    expect(litSentences(host)).toEqual([])
  })

  describe('the Read aloud panel', () => {
    const words = [
      'One',
      'Two',
      'Three',
      'Four',
      'Five',
      'Six',
      'Seven',
      'Eight',
      'Nine',
    ]
    const said = words.map((w) => `${w}.`)
    const starts = said.map(
      (_, i) => said.slice(0, i).join(' ').length + (i && 1),
    )
    // Sentence 0 the heading, so sentence 7 is the block's seventh, "Seven."
    const nine = {
      ...sentenced,
      editions: {
        en: {
          ...sentenced.editions.en,
          blocks: [
            sentenced.editions.en.blocks[0],
            {
              text: said.join(' '),
              heading: false,
              sentences: said.map((s, i) => [starts[i], starts[i] + s.length]),
            },
          ],
        },
      },
      alignments: [],
    }
    const topButton = (host: HTMLElement, name: string) => {
      const found = [
        ...host.querySelectorAll<HTMLElement>('.reader-top-bar button'),
      ].find((b) => b.textContent === name)
      if (!found) throw new Error(`no top bar button named ${name}`)
      return found
    }
    const panelOf = (host: HTMLElement) =>
      host.querySelector<HTMLElement>(
        '[role="dialog"][aria-label="Read aloud"]',
      )
    const inPanel = (host: HTMLElement, name: string) => {
      const found = [...(panelOf(host)?.querySelectorAll('button') ?? [])].find(
        (b) => b.textContent === name,
      )
      if (!found) throw new Error(`no Read aloud panel button named ${name}`)
      return found
    }
    const opening = async () => {
      const speech = voices([{ lang: 'en-GB', name: 'Daniel' }])
      const { host } = await opened(undefined, nine)
      scrolledPast(1)
      press('Tab')
      const button = topButton(host, 'Read aloud')
      expect(button.title).toBe('Read aloud (r)')
      expect(button.getAttribute('aria-expanded')).toBe('false')
      act(() => button.click())
      expect(panelOf(host)).not.toBeNull()
      expect(button.getAttribute('aria-expanded')).toBe('true')
      return { host, speech }
    }

    it('opens from the top bar, and Play reads from the sentence at the top as r does', async () => {
      const { host, speech } = await opening()
      act(() => inPanel(host, 'Play').click())
      expect(speech.spoken.map((u) => [u.text, u.rate])).toEqual([['One.', 1]])
      speech.starts()
      expect(litSentences(host)).toEqual(['One.'])
      act(() => inPanel(host, 'Stop').click())
      expect(speech.cancel).toHaveBeenCalledTimes(1)
      expect(litSentences(host)).toEqual([])
      expect(inPanel(host, 'Play')).toBeTruthy()
    })

    it('reads on from the sentence being spoken at a speed changed while reading, and keeps it', async () => {
      const { host, speech } = await opening()
      act(() => inPanel(host, 'Play').click())
      speech.starts()
      for (let i = 1; i < 7; i++) {
        speech.ends()
        speech.starts()
      }
      expect(litSentences(host)).toEqual(['Seven.'])
      const slider = panelOf(host)?.querySelector<HTMLInputElement>(
        'input[type="range"]',
      )
      if (!slider) throw new Error('no speed slider')
      await typeInto(slider, '1.5')
      expect(speech.cancel).toHaveBeenCalledTimes(1)
      expect(speech.spoken.at(-1)?.text).toBe('Seven.')
      expect(speech.spoken.at(-1)?.rate).toBe(1.5)
      expect(
        JSON.parse(localStorage.getItem('taiyaku.prefs.read-aloud') ?? '{}'),
      ).toEqual({ rate: 1.5 })
      expect(panelOf(host)?.querySelector('output')?.textContent).toBe('1.5×')
      speech.starts()
      expect(litSentences(host)).toEqual(['Seven.'])
    })

    it('changes only the speed while nothing is read', async () => {
      const { host, speech } = await opening()
      const slider = panelOf(host)?.querySelector<HTMLInputElement>(
        'input[type="range"]',
      )
      if (!slider) throw new Error('no speed slider')
      await typeInto(slider, '0.75')
      expect(speech.spoken).toEqual([])
      press('r')
      expect(speech.spoken.at(-1)?.rate).toBe(0.75)
    })

    it('takes Escape on the speed slider as anywhere else in it: a reading stopped first, then the panel closed', async () => {
      const { host, speech } = await opening()
      const slider = () => {
        const found = panelOf(host)?.querySelector<HTMLInputElement>(
          'input[type="range"]',
        )
        if (!found) throw new Error('no speed slider')
        return found
      }
      const escapeOn = (target: HTMLElement) =>
        act(() => {
          target.dispatchEvent(
            new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }),
          )
        })
      act(() => inPanel(host, 'Play').click())
      speech.starts()
      act(() => slider().focus())
      escapeOn(slider())
      expect(speech.cancel).toHaveBeenCalledTimes(1)
      expect(panelOf(host)).not.toBeNull()
      escapeOn(slider())
      expect(panelOf(host)).toBeNull()
    })

    it('goes on reading once closed', async () => {
      const { host, speech } = await opening()
      act(() => inPanel(host, 'Play').click())
      speech.starts()
      act(() => inPanel(host, 'Close').click())
      expect(panelOf(host)).toBeNull()
      expect(speech.cancel).not.toHaveBeenCalled()
      expect(litSentences(host)).toEqual(['One.'])
    })
  })

  it('moves nothing while reading aloud, compared or not, every sentence read being on the screen', async () => {
    for (const mode of ['scroll', 'compare']) {
      saveBookLayout({ mode })
      const speech = voices([{ lang: 'en-GB', name: 'Daniel' }])
      const { host } = await opened(undefined, sentenced)
      // The whole book on one screen, every character of it measured there.
      vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(
        function (this: Element) {
          return {
            top: 0,
            bottom: this.classList.contains('book-text') ? 800 : 100,
            left: 0,
            right: 600,
          } as DOMRect
        },
      )
      Object.defineProperty(Range.prototype, 'getClientRects', {
        configurable: true,
        value: () => [{ top: 50, bottom: 70, left: 10, right: 20 }],
      })
      onTestFinished(() => {
        Reflect.deleteProperty(Range.prototype, 'getClientRects')
      })
      const text = host.querySelector('.book-text') as HTMLElement
      text.scrollTo = vi.fn() as HTMLElement['scrollTo']
      vi.mocked(Element.prototype.scrollIntoView).mockClear()
      press('r')
      speech.starts()
      for (let i = 0; i < 2; i++) {
        speech.ends()
        speech.starts()
      }
      expect(speech.spoken.map((u) => u.text)).toEqual([
        'CHAPTER ONE',
        'Who asked.',
        'Nobody knew.',
      ])
      expect(vi.mocked(text.scrollTo)).not.toHaveBeenCalled()
      expect(Element.prototype.scrollIntoView).not.toHaveBeenCalled()
      press('r')
      rerender(<div />)
    }
  })

  it('moves the text, compared, to each sentence read aloud that is off the screen', async () => {
    saveBookLayout({ mode: 'compare' })
    const speech = voices([{ lang: 'en-GB', name: 'Daniel' }])
    const { host } = await opened(undefined, sentenced)
    // Every character measured below the screen, which ends at 800.
    vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(
      function (this: Element) {
        return {
          top: 0,
          bottom: this.classList.contains('book-text') ? 800 : 100,
          left: 0,
          right: 600,
        } as DOMRect
      },
    )
    Object.defineProperty(Range.prototype, 'getClientRects', {
      configurable: true,
      value: () => [{ top: 900, bottom: 920, left: 10, right: 20 }],
    })
    onTestFinished(() => {
      Reflect.deleteProperty(Range.prototype, 'getClientRects')
    })
    const text = host.querySelector('.book-text') as HTMLElement
    text.scrollTo = vi.fn() as HTMLElement['scrollTo']
    vi.mocked(Element.prototype.scrollIntoView).mockClear()
    press('r')
    speech.starts()
    // A block's first sentence is placed by the row holding the block.
    expect(speech.spoken.at(-1)?.text).toBe('CHAPTER ONE')
    expect(scrolledTo()).toEqual(['0'])
    speech.ends()
    speech.starts()
    expect(speech.spoken.at(-1)?.text).toBe('Who asked.')
    expect(scrolledTo()).toEqual(['0', '1'])
    // A later one, by its first character, measured at 900.
    expect(vi.mocked(text.scrollTo)).not.toHaveBeenCalled()
    speech.ends()
    speech.starts()
    expect(speech.spoken.at(-1)?.text).toBe('Nobody knew.')
    expect(vi.mocked(text.scrollTo).mock.calls).toEqual([[{ top: 900 }]])
    press('r')
  })

  it('stops reading aloud on Escape before anything else Escape closes', async () => {
    const speech = voices()
    const { host } = await opened(undefined, sentenced)
    press('Tab')
    press('r')
    speech.starts()
    press('Escape')
    expect(speech.cancel).toHaveBeenCalledTimes(1)
    expect(litSentences(host)).toEqual([])
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
  })

  it('stops reading aloud on a swap, and on leaving the book', async () => {
    const speech = voices()
    await opened(undefined, sentenced)
    press('r')
    press(' ')
    expect(speech.cancel).toHaveBeenCalledTimes(1)
    press('r')
    rerender(<div />)
    expect(speech.cancel).toHaveBeenCalledTimes(2)
  })

  it('says a device has no voice for the book’s language rather than reading it in another', async () => {
    const speech = voices([{ lang: 'ja-JP', name: 'Kyoko' }])
    const { host } = await opened(undefined, sentenced)
    press('r')
    expect(speech.spoken).toEqual([])
    expect(host.querySelector('.book-notice')?.textContent).toBe(
      'This device has no voice for en.',
    )
  })

  it('says when the device could not read the book aloud', async () => {
    const speech = voices()
    const { host } = await opened(undefined, sentenced)
    press('r')
    const failed = new Event('error') as SpeechSynthesisErrorEvent
    Object.defineProperty(failed, 'error', { value: 'synthesis-failed' })
    act(() => speech.spoken[0]?.onerror?.(failed))
    expect(host.querySelector('.book-notice')?.textContent).toBe(
      'This device could not read en aloud.',
    )
    expect(litSentences(host)).toEqual([])
  })

  it('clears a read-aloud notice automatically after a few seconds and lets the reader dismiss it early', async () => {
    const speech = voices()
    const { host } = await opened(undefined, sentenced)
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('r')
    const failed = new Event('error') as SpeechSynthesisErrorEvent
    Object.defineProperty(failed, 'error', { value: 'synthesis-failed' })
    act(() => speech.spoken[0]?.onerror?.(failed))
    expect(host.querySelector('.book-notice')?.textContent).toBe(
      'This device could not read en aloud.',
    )
    act(() => vi.advanceTimersByTime(4000))
    expect(host.querySelector('.book-notice')).toBeNull()

    press('r')
    act(() => speech.spoken[1]?.onerror?.(failed))
    expect(host.querySelector('.book-notice')).not.toBeNull()
    const dismiss = host.querySelector<HTMLButtonElement>(
      'button[aria-label="Dismiss notice"]',
    )
    expect(dismiss).not.toBeNull()
    act(() => dismiss?.click())
    expect(host.querySelector('.book-notice')).toBeNull()
    vi.useRealTimers()
  })

  it('says a browser with no speech at all has no voice, and Escape still closes a panel', async () => {
    vi.stubGlobal('speechSynthesis', undefined)
    const { host } = await opened(undefined, sentenced)
    const notice = () => host.querySelector('.book-notice')?.textContent
    press('r')
    expect(notice()).toBe('This device has no voice for en.')
    press('s')
    expect(settingsOf(host)).not.toBeNull()
    press('Escape')
    expect(settingsOf(host)).toBeNull()
    press('r')
    expect(notice()).toBe('This device has no voice for en.')
  })

  it('keeps no stop for a reading that ended before it began, so Escape and r carry on', async () => {
    voices()
    const spoken: SpeechSynthesisUtterance[] = []
    const failed = new Event('error') as SpeechSynthesisErrorEvent
    Object.defineProperty(failed, 'error', { value: 'synthesis-failed' })
    vi.stubGlobal('speechSynthesis', {
      getVoices: () => [],
      speak: (u: SpeechSynthesisUtterance) => {
        spoken.push(u)
        u.onerror?.(failed)
      },
      cancel: vi.fn(),
    })
    const { host } = await opened(undefined, sentenced)
    press('r')
    expect(spoken).toHaveLength(1)
    expect(host.querySelector('.book-notice')?.textContent).toBe(
      'This device could not read en aloud.',
    )
    press('s')
    press('Escape')
    expect(settingsOf(host)).toBeNull()
    press('r')
    expect(spoken).toHaveLength(2)
  })

  it('reads at the pace set, kept between half and twice the voice’s own', async () => {
    localStorage.setItem(
      'taiyaku.prefs.read-aloud',
      JSON.stringify({ rate: 5 }),
    )
    const speech = voices()
    await opened(undefined, sentenced)
    press('r')
    expect(speech.spoken[0]?.rate).toBe(2)
  })

  it('sets a verse line’s printed number in the margin, and reads out the line at the top', async () => {
    const lines = [
      'Arms and the man I sing,',
      'who first from Troy,',
      'came to Italy.',
    ]
    const verse = {
      ...sentenced,
      editions: {
        ...sentenced.editions,
        en: {
          ...sentenced.editions.en,
          blocks: [
            { text: 'BOOK ONE', heading: true, sentences: [[0, 8]] },
            ...lines.map((text, i) => ({
              text,
              heading: false,
              sentences: [[0, text.length]],
              line: i === 0 ? 5 : null,
            })),
          ],
        },
      },
    }
    const { host } = await opened(undefined, verse)
    expect(
      [...host.querySelectorAll<HTMLElement>('[data-line]')].map(
        (p) => p.dataset.line,
      ),
    ).toEqual(['5'])
    scrolledPast(2)
    act(() => {
      host.querySelector('.book-text')?.dispatchEvent(new Event('scroll'))
    })
    press('Tab')
    expect(readout(host)).toContain('· line 6 ·')
  })

  it('peeks on p at every sentence of the block at the top, as before', async () => {
    const { host } = await opened(undefined, sentenced)
    scrolledPast(1)
    press('p')
    expect(peeked(host)).toEqual(['1', 'ko', '누가 물었다.아무도 몰랐다.'])
  })

  it('lights, compared, a sentence double-tapped and what the other side has for it, until Escape', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host } = await opened(undefined, sentenced)
    const lit = () =>
      [...host.querySelectorAll('[data-sentence][data-lit]')].map(
        (el) => el.textContent,
      )
    const second = host.querySelector(
      '[data-pick="left:1"] [data-sentence="2"]',
    )
    touch(host, { on: second, at: 70_000 })
    touch(host, { on: second, at: 70_150 })
    expect(lit()).toEqual(['Nobody knew.', '아무도 몰랐다.'])
    const right = host.querySelector(
      '[data-pick="right:1"] [data-sentence="1"]',
    )
    touch(host, { on: right, at: 71_000 })
    touch(host, { on: right, at: 71_150 })
    expect(lit()).toEqual(['Who asked.', '누가 물었다.'])
    press('Escape')
    expect(lit()).toEqual([])
  })

  it('finds, compared, what another column has for a sentence lit once a column, not once a block', async () => {
    saveBookLayout({ mode: 'compare' })
    localStorage.setItem('taiyaku.book-columns.w', '["ko","fr"]')
    const { host } = await opened(undefined, three)
    expect(
      host.querySelectorAll('.book-row:first-child > [data-column]'),
    ).toHaveLength(3)
    const spans = vi.spyOn(bookLinks, 'sentenceSpan')
    const second = host.querySelector(
      '[data-pick="left:1"] [data-sentence="2"]',
    )
    touch(host, { on: second, at: 70_000 })
    touch(host, { on: second, at: 70_150 })
    expect(
      [...host.querySelectorAll('[data-sentence][data-lit]')].map(
        (el) => el.textContent,
      ),
    ).toEqual(['Nobody knew.', '아무도 몰랐다.', 'Personne.'])
    // Korean's three blocks and French's two are each lit from one answer.
    expect(spans.mock.calls.map(([, from, to, n]) => [from, to, n])).toEqual([
      ['en', 'ko', 2],
      ['en', 'fr', 2],
    ])
  })

  it('peeks on a double tap with a panel open, closing the panel and leaving the bars', async () => {
    const { host } = await opened()
    press('t')
    doubleTap(host, 1)
    expect(host.querySelector('[aria-label="Contents"]')).toBeNull()
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    expect(peeked(host)?.[0]).toBe('1')
  })

  it('takes back the word a double-click selects', async () => {
    const { host } = await opened()
    const on = host.querySelector('.book-text [data-block="1"]') as Element
    touch(host, { on, at: 70_000 })
    window.getSelection()?.selectAllChildren(on)
    touch(host, { on, at: 70_150 })
    expect(window.getSelection()?.isCollapsed).toBe(true)
    expect(peeked(host)?.[0]).toBe('1')
  })

  it('takes a long press or a sideways drag as selecting, not a tap', async () => {
    const { host } = await opened()
    touch(host, { held: 600 })
    touch(host, { sideways: 40 })
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    touch(host, { held: 400 })
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
  })

  it('peeks at nothing on p compared, which draws no peek, so Escape closes the panel, and lets go of a peek as compare starts', async () => {
    const { host } = await opened()
    press('p')
    expect(host.querySelector('.book-peek')).not.toBeNull()
    press('Tab')
    await layoutTo(host, 'Compare editions')
    press('s')
    expect(settingsOf(host)).not.toBeNull()
    press('p')
    press('Escape')
    expect(settingsOf(host)).toBeNull()
    await layoutTo(host, 'One edition')
    expect(host.querySelector('.book-peek')).toBeNull()
  })

  it('closes a peek on Escape before the panel, and on a swap', async () => {
    const { host } = await opened()
    scrolledPast(1)
    press('s')
    press('p')
    press('Escape')
    expect(peeked(host)).toBeNull()
    expect(settingsOf(host)).not.toBeNull()
    press('p')
    expect(peeked(host)?.[0]).toBe('1')
    press(' ')
    expect(edition(host)).toBe('1장')
    expect(peeked(host)).toBeNull()
  })

  it('compares the edition read with the next, a row to each passage, each set in its language', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host } = await opened()
    const rowsDrawn = [...host.querySelectorAll<HTMLElement>('.book-row')]
    expect(
      rowsDrawn.map((row) => [
        row.dataset.block,
        ...[...row.children].map((cell) => cell.textContent),
      ]),
    ).toEqual([
      ['0', 'CHAPTER ONE', '1장'],
      ['1', '“Who?” he asked.', '“누구?”그가 물었다.'],
      ['2', 'Nobody.', '아무도.'],
      ['3', 'CHAPTER TWOThe EndDone.', ''],
    ])
    expect(
      [...rowsDrawn[0].children].map((cell) => (cell as HTMLElement).lang),
    ).toEqual(['en', 'ko'])
    expect(rowsDrawn[0].querySelector('h2')?.textContent).toBe('CHAPTER ONE')
    tap(host)
    expect(host.querySelector('.reader-title-edition')?.textContent).toBe(
      'English · Korean',
    )
    press(' ')
    expect(host.querySelector('.book-row')?.textContent).toBe('1장CHAPTER ONE')
  })

  it('switches layout from the bar, keeping the block at the top', async () => {
    const { host } = await opened()
    tap(host)
    scrolledPast(2)
    await layoutTo(host, 'Compare editions')
    expect(host.querySelectorAll('.book-row')).toHaveLength(4)
    expect(scrolledTo().at(-1)).toBe('2')
    expect(localStorage.getItem('taiyaku.prefs.book-layout')).toContain(
      'compare',
    )
    await layoutTo(host, 'One edition')
    expect(host.querySelectorAll('.book-row')).toHaveLength(0)
    expect(edition(host)).toBe('CHAPTER ONE')
    expect(scrolledTo().at(-1)).toBe('2')
  })

  it('reads the block at the top off the row it is in, and goes back to a block inside a row', async () => {
    saveBookLayout({ mode: 'compare' })
    const [link] = book.alignments
    const ending = [3, 6, 4, 5]
    const longer = {
      ...book,
      editions: {
        ...book.editions,
        ko: {
          ...book.editions.ko,
          blocks: [
            ...book.editions.ko.blocks,
            { text: '끝.', heading: false, sentences: [[0, 2]] },
          ],
        },
      },
      alignments: [
        {
          ...link,
          links: [...link.links.slice(0, 3), ending],
          sentences: [...link.sentences.slice(0, 3), ending],
        },
      ],
    }
    const { host, puts } = await opened({ edition: 'ko', slot: 2 }, longer)
    expect(
      [...host.querySelectorAll<HTMLElement>('.book-row')].map(
        (row) => row.dataset.block,
      ),
    ).toEqual(['0', '1', '3', '4'])
    expect(scrolledTo().at(-1)).toBe('1')
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    scrolledPast(3)
    const text = host.querySelector<HTMLElement>('.book-text') as HTMLElement
    act(() => {
      text.scrollTop = 100
      text.dispatchEvent(new Event('scroll'))
    })
    await savedProgress()
    expect(puts).toEqual([expect.objectContaining({ edition: 'ko', slot: 3 })])
  })

  it('keeps the block at the top when a setting redraws the text', async () => {
    const { host } = await opened()
    press('s')
    scrolledPast(3)
    const size = [...host.querySelectorAll('label')].find(
      (label) => label.textContent === 'Size',
    )
    await typeInto(
      host.querySelector(
        `#${CSS.escape(size?.htmlFor ?? '')}`,
      ) as HTMLInputElement,
      '24',
    )
    await laidOut()
    expect(scrolledTo().at(-1)).toBe('3')
  })

  it('offers a book of one edition only the paged switch, and scrolls it though compare was chosen', async () => {
    saveBookLayout({ mode: 'compare' })
    const plain = {
      label: 'Plain',
      language: null,
      blocks: [{ text: 'x', heading: false, sentences: [[0, 1]] }],
    }
    const { host } = await opened(undefined, {
      ...book,
      hub: 'p',
      editions: { p: plain },
      alignments: [],
    })
    expect(host.querySelectorAll('.book-row')).toHaveLength(0)
    tap(host)
    expect(host.querySelector('.reader-title-edition')?.textContent).toBe(
      'Plain',
    )
    expect(
      [...host.querySelectorAll('[aria-label="Layout"] button')].map(
        (b) => b.textContent,
      ),
    ).toEqual(['Page turning'])
    expect(host.querySelector('[aria-haspopup="menu"]')).toBeNull()
  })

  it('lays a paged book out in pages, and opens on the page its saved block is on', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened({ edition: 'en', slot: 3 })
    expect(host.querySelector<HTMLElement>('.book-text')?.dataset.paged).toBe(
      'true',
    )
    expect(page()).toBe(1)
  })

  it('opens on the page a saved block starts on, though it runs onto the next', async () => {
    paged()
    const page = paging([0, 0, [1, 2], 3, 3, 3])
    await opened({ edition: 'en', slot: 2 })
    expect(page()).toBe(1)
  })

  it('turns a page on the arrows and Page Up and Down, saving the block it opens on', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host, puts } = await opened()
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    expect(press('ArrowRight').defaultPrevented).toBe(true)
    expect(page()).toBe(1)
    press('PageDown')
    expect(page()).toBe(2)
    press('ArrowLeft')
    press('PageUp')
    press('PageDown')
    expect(page()).toBe(1)
    await savedProgress()
    expect(puts).toEqual([expect.objectContaining({ edition: 'en', slot: 2 })])
    touch(host, { x: 300 })
    expect(readout(host)).toBe(
      'page 2 of 3 · <1m read · CHAPTER ONE · page 2 of 2',
    )
  })

  it('turns a page on a tap on either outer third, and shows the bars on one between', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened()
    touch(host, { x: 500 })
    expect(page()).toBe(1)
    touch(host, { x: 100 })
    expect(page()).toBe(0)
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    touch(host, { x: 300 })
    expect(page()).toBe(0)
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
  })

  it('turns a paged book’s page at once on a tap on an outer third, not waiting for a second', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened()
    touch(host, { x: 500 }, false)
    expect(page()).toBe(1)
    touch(host, { x: 100 }, false)
    expect(page()).toBe(0)
  })

  it('turns two pages on a double tap on a paged book’s outer third, and peeks on one in its middle third', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened()
    const on = host.querySelector('.book-text [data-block="1"]')
    touch(host, { on, x: 500, at: 95_000 }, false)
    touch(host, { on, x: 500, at: 95_150 })
    expect(page()).toBe(2)
    expect(peeked(host)).toBeNull()
    touch(host, { on, x: 300, at: 96_000 }, false)
    touch(host, { on, x: 300, at: 96_150 })
    expect(page()).toBe(2)
    expect(peeked(host)?.[0]).toBe('1')
  })

  it('takes the click of a tap that turns a paged book’s page, so it presses nothing the new page draws under the finger', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened({ edition: 'en', slot: 2 }, linked)
    expect(page()).toBe(1)
    touch(host, { x: 100 }, false)
    expect(page()).toBe(0)
    // A touch screen's click comes after the turn, on the web link the page
    // turned to has drawn where the finger was.
    const click = new MouseEvent('click', {
      bubbles: true,
      cancelable: true,
      detail: 1,
    })
    act(() => {
      linkIn(host, 0)?.dispatchEvent(click)
    })
    expect(click.defaultPrevented).toBe(true)
  })

  it('takes back the word a double-click on a paged book’s outer third selects, turning two pages', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened()
    const on = host.querySelector('.book-text [data-block="1"]') as Element
    touch(host, { on, x: 500, at: 97_000 }, false)
    window.getSelection()?.selectAllChildren(on)
    touch(host, { on, x: 500, at: 97_150 })
    expect(page()).toBe(2)
    expect(window.getSelection()?.isCollapsed).toBe(true)
  })

  it('lights, compared and paged, the sentence a double tap on an outer third is on, turning nothing', async () => {
    saveBookLayout({ mode: 'compare', paged: true })
    const page = paging([0, 0, 0])
    const { host } = await opened(undefined, sentenced)
    const lit = () =>
      [...host.querySelectorAll('[data-sentence][data-lit]')].map(
        (el) => el.textContent,
      )
    const second = host.querySelector(
      '[data-pick="left:1"] [data-sentence="2"]',
    )
    touch(host, { on: second, x: 500, at: 70_000 }, false)
    touch(host, { on: second, x: 500, at: 70_150 })
    expect(page()).toBe(0)
    expect(lit()).toEqual(['Nobody knew.', '아무도 몰랐다.'])
  })

  it('turns a compared, paged book’s page when a tap’s wait on an outer third runs out, and a second tap then lights its sentence, the bars left down', async () => {
    saveBookLayout({ mode: 'compare', paged: true })
    const page = paging([0, 0, 1])
    const { host } = await opened(undefined, sentenced)
    const lit = () =>
      [...host.querySelectorAll('[data-sentence][data-lit]')].map(
        (el) => el.textContent,
      )
    const second = () =>
      host.querySelector('[data-pick="left:1"] [data-sentence="2"]')
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    touch(host, { on: second(), x: 500, at: 75_000 }, false)
    expect(page()).toBe(0)
    act(() => vi.advanceTimersByTime(200))
    expect(page()).toBe(1)
    touch(host, { on: second(), x: 500, at: 75_250 }, false)
    act(() => vi.advanceTimersByTime(1000))
    expect(page()).toBe(1)
    expect(lit()).toEqual(['Nobody knew.', '아무도 몰랐다.'])
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    vi.useRealTimers()
  })

  it('waits, paged, on a tap on an outer third with a panel open, closing the panel and turning nothing', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened()
    press('t')
    expect(host.querySelector('[aria-label="Contents"]')).not.toBeNull()
    touch(host, { x: 500 })
    expect(page()).toBe(0)
    expect(host.querySelector('[aria-label="Contents"]')).toBeNull()
  })

  it('opens a note, paged, on a tap on its mark in an outer third, turning nothing', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened(undefined, book, [highlightOn('en', 1, 0, 3)])
    touch(host, { on: host.querySelector('mark'), x: 500 })
    expect(page()).toBe(0)
    expect(
      host.querySelector('[role="dialog"][aria-label="Note"]'),
    ).not.toBeNull()
  })

  it('shows a hidden translation, paged, on a tap on it in an outer third, turning nothing', async () => {
    saveBookLayout({
      mode: 'interlinear',
      hideTranslation: true,
      paged: true,
    })
    const page = paging([0, 0, 0])
    const { host } = await opened(undefined, sentenced)
    const line = () =>
      host.querySelector('[data-interlinear="2"]') as HTMLElement
    expect(line().hasAttribute('data-hidden')).toBe(true)
    touch(host, { on: line(), x: 500 })
    expect(page()).toBe(0)
    expect(line().hasAttribute('data-hidden')).toBe(false)
  })

  it('goes back to the block at the top when the window is resized', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    await opened()
    press('ArrowRight')
    expect(page()).toBe(1)
    act(() => {
      ;(
        Element.prototype.scrollTo as unknown as { mockClear(): void }
      ).mockClear()
      window.dispatchEvent(new Event('resize'))
    })
    expect(Element.prototype.scrollTo).toHaveBeenCalledWith({ left: 600 })
  })

  it('pages on the switch in the bar, and back, keeping the block at the top', async () => {
    const page = paging([0, 0, 1, 1, 2, 2], 3)
    const { host } = await opened({ edition: 'en', slot: 3 })
    touch(host, { x: 300 })
    const switched = () =>
      [...host.querySelectorAll('[aria-label="Layout"] button')].find(
        (b) => b.textContent === 'Page turning',
      ) as HTMLElement
    expect(switched().getAttribute('aria-pressed')).toBe('false')
    expect(readout(host)).toMatch(/^\d+% · /)
    act(() => switched().click())
    await laidOut()
    expect(readout(host)).toMatch(/^page 2 of 3 · /)
    expect(host.querySelector<HTMLElement>('.book-text')?.dataset.paged).toBe(
      'true',
    )
    expect(switched().getAttribute('aria-pressed')).toBe('true')
    expect(page()).toBe(1)
    expect(localStorage.getItem('taiyaku.prefs.book-layout')).toBe(
      JSON.stringify({
        mode: 'scroll',
        paged: true,
        twoPages: false,
        chapterBreaks: true,
        hideTranslation: false,
        pageTransition: 'instant',
        movedToPages: true,
      }),
    )
    act(() => switched().click())
    await laidOut()
    expect(
      host.querySelector<HTMLElement>('.book-text')?.dataset.paged,
    ).toBeUndefined()
  })

  describe('two pages', () => {
    /** The stored layout slice. */
    const savedLayout = () =>
      JSON.parse(localStorage.getItem('taiyaku.prefs.book-layout') ?? '{}')
    const spreadIn = (host: HTMLElement) =>
      host.querySelector<HTMLElement>('.book-text')?.dataset.spread

    it('draws Two pages beside Page turning while paged, and turns two pages on and off from it', async () => {
      paged()
      paging([0, 0, 1, 1, 2, 2])
      const { host } = await opened()
      touch(host, { x: 300 })
      const switches = () =>
        [...host.querySelectorAll('[aria-label="Layout"] button')]
          .slice(-2)
          .map((b) => [b.textContent, b.getAttribute('aria-pressed')])
      expect(switches()).toEqual([
        ['Page turning', 'true'],
        ['Two pages', 'false'],
      ])
      expect(spreadIn(host)).toBeUndefined()
      act(() => layoutButton(host, 'Two pages').click())
      await laidOut()
      expect(savedLayout()).toEqual({
        mode: 'scroll',
        paged: true,
        twoPages: true,
        chapterBreaks: true,
        hideTranslation: false,
        pageTransition: 'instant',
        movedToPages: true,
      })
      expect(spreadIn(host)).toBe('true')
      expect(switches()).toEqual([
        ['Page turning', 'true'],
        ['Two pages', 'true'],
      ])
      act(() => layoutButton(host, 'Two pages').click())
      await laidOut()
      expect(savedLayout()).toEqual({
        mode: 'scroll',
        paged: true,
        twoPages: false,
        chapterBreaks: true,
        hideTranslation: false,
        pageTransition: 'instant',
        movedToPages: true,
      })
      expect(spreadIn(host)).toBeUndefined()
    })

    it('sets no two pages scrolled, compared, or vertical where neither engine setting exists, and sets it vertical where one does', async () => {
      // jsdom has no `scrollTo`, which placing a paged text calls, and no
      // `CSS.supports`, which says which engine setting a browser has.
      Element.prototype.scrollTo = vi.fn()
      const supports = vi.fn((_property: string, _value: string) => false)
      vi.stubGlobal('CSS', { supports })
      const japanese = twoEditions(japaneseMarks)
      /** The reader opened on `edition` of `sent` with two pages on and `layout` and `typeset` as its prefs: its text's `data-spread`, and the two-page switch's hover text, or null where none is drawn. */
      const spreadWith = async (
        layout: object,
        typeset: object = {},
        edition = 'en',
        sent: unknown = book,
      ) => {
        saveBookLayout({ ...layout, twoPages: true })
        localStorage.setItem('taiyaku.prefs.book-text', JSON.stringify(typeset))
        const { host } = await opened({ edition, slot: 0 }, sent)
        press('Tab')
        const button = [
          ...host.querySelectorAll('[aria-label="Layout"] button'),
        ].find((b) => b.textContent === 'Two pages')
        return [spreadIn(host), button?.getAttribute('title') ?? null]
      }
      const vertical = () =>
        spreadWith(
          { paged: true },
          { writingDirection: 'vertical' },
          'ja',
          japanese,
        )
      expect(await spreadWith({ paged: false })).toEqual([undefined, null])
      expect(await spreadWith({ paged: true, mode: 'compare' })).toEqual([
        undefined,
        'Two pages: on, not while editions are compared (F)',
      ])
      expect(await vertical()).toEqual([
        undefined,
        'Two pages: on, not for vertical text in this browser (F)',
      ])
      // Chromium's setting needs both properties: wrapped columns of no
      // set height are not pages.
      supports.mockImplementation((property) => property === 'column-wrap')
      expect(await vertical()).toEqual([
        undefined,
        'Two pages: on, not for vertical text in this browser (F)',
      ])
      supports.mockImplementation(
        (property, value) =>
          property === '-webkit-column-axis' && value === 'horizontal',
      )
      expect(await vertical()).toEqual(['true', 'Two pages: on (F)'])
      supports.mockImplementation(
        (property, value) =>
          (property === 'column-wrap' && value === 'wrap') ||
          (property === 'column-height' && value === '1px'),
      )
      expect(await vertical()).toEqual(['true', 'Two pages: on (F)'])
    })

    it('turns two pages on and off with F while paged, and leaves it with F while scrolled', async () => {
      paged()
      paging([0, 0, 1, 1, 2, 2])
      const { host } = await opened({ edition: 'en', slot: 3 })
      vi.mocked(Element.prototype.scrollTo).mockClear()
      press('F')
      await laidOut()
      expect(savedLayout().twoPages).toBe(true)
      expect(spreadIn(host)).toBe('true')
      // The key sets no place of its own, so the layout's switch puts the
      // reader back on the page its anchor is on.
      expect(Element.prototype.scrollTo).toHaveBeenCalledWith({ left: 600 })
      press('F')
      await laidOut()
      expect(savedLayout().twoPages).toBe(false)
      expect(spreadIn(host)).toBeUndefined()
      press('Tab')
      act(() => layoutButton(host, 'Page turning').click())
      await laidOut()
      press('F')
      await laidOut()
      expect(savedLayout()).toEqual({
        mode: 'scroll',
        paged: false,
        twoPages: false,
        chapterBreaks: true,
        hideTranslation: false,
        pageTransition: 'instant',
        movedToPages: true,
      })
    })

    it('holds Two pages in the bar and ignores F while comparing editions', async () => {
      saveBookLayout({ mode: 'compare', paged: true, twoPages: false })
      paging([0, 0, 1, 1, 2, 2])
      const { host } = await opened()
      press('Tab')
      const two = layoutButton(host, 'Two pages')
      expect(two.getAttribute('aria-disabled')).toBe('true')
      act(() => two.click())
      await laidOut()
      expect(savedLayout().twoPages).toBe(false)
      press('F')
      await laidOut()
      expect(savedLayout().twoPages).toBe(false)
    })

    it('closes Help when ? or h is pressed while focus is inside Help', async () => {
      const { host } = await opened()
      const helpDialog = () =>
        host.querySelector('[role="dialog"][aria-label="Keyboard help"]')
      press('?')
      expect(helpDialog()).not.toBeNull()
      // Focus moves inside the dialog; pressing ? again still closes Help.
      const inside = helpDialog() as HTMLElement
      inside.focus()
      act(() => {
        inside.dispatchEvent(
          new KeyboardEvent('keydown', { key: '?', bubbles: true }),
        )
      })
      expect(helpDialog()).toBeNull()
      press('h')
      expect(helpDialog()).not.toBeNull()
      const insideAgain = helpDialog() as HTMLElement
      insideAgain.focus()
      act(() => {
        insideAgain.dispatchEvent(
          new KeyboardEvent('keydown', { key: 'h', bubbles: true }),
        )
      })
      expect(helpDialog()).toBeNull()
    })

    it('uses the chosen page transition when turning pages', async () => {
      paged()
      paging([0, 0, 1, 1, 2, 2])
      const { host } = await opened()
      const scrollTo = vi.mocked(Element.prototype.scrollTo)
      const flow = host.querySelector('.book-flow') as HTMLElement
      const animate = vi.fn(() => ({ cancel: vi.fn() }) as unknown as Animation)
      flow.animate = animate
      scrollTo.mockClear()
      // Default is instant: omits smooth scroll and animation.
      press('ArrowRight')
      expect(scrollTo).toHaveBeenLastCalledWith({ left: 600 })
      expect(animate).not.toHaveBeenCalled()
      // Switch to Slide in Settings: does not re-scroll, and passes behavior: 'smooth'.
      scrollTo.mockClear()
      press('s')
      act(() => {
        host
          .querySelector<HTMLInputElement>(
            '.book-settings input[type="radio"][value="slide"]',
          )
          ?.click()
      })
      expect(scrollTo).not.toHaveBeenCalled()
      act(() => {
        settingsOf(host)?.dispatchEvent(
          new KeyboardEvent('keydown', { key: 's', bubbles: true }),
        )
      })
      expect(settingsOf(host)).toBeNull()
      press('ArrowRight')
      expect(scrollTo).toHaveBeenLastCalledWith({
        left: 1200,
        behavior: 'smooth',
      })
      // Switch to Fade in Settings: does not re-scroll, jumps and animates each flow's opacity.
      scrollTo.mockClear()
      press('s')
      act(() => {
        host
          .querySelector<HTMLInputElement>(
            '.book-settings input[type="radio"][value="fade"]',
          )
          ?.click()
      })
      expect(scrollTo).not.toHaveBeenCalled()
      press('Escape')
      press('ArrowLeft')
      expect(scrollTo).toHaveBeenLastCalledWith({ left: 600 })
      expect(animate).toHaveBeenCalledWith(
        [{ opacity: 0 }, { opacity: 1 }],
        expect.objectContaining({ duration: 160, easing: 'ease-out' }),
      )
      // Switch back to Instant in Settings: cancels prior fade, does not re-scroll, and turns instantly.
      animate.mockClear()
      scrollTo.mockClear()
      press('s')
      act(() => {
        host
          .querySelector<HTMLInputElement>(
            '.book-settings input[type="radio"][value="instant"]',
          )
          ?.click()
      })
      expect(scrollTo).not.toHaveBeenCalled()
      act(() => {
        settingsOf(host)?.dispatchEvent(
          new KeyboardEvent('keydown', { key: 's', bubbles: true }),
        )
      })
      expect(settingsOf(host)).toBeNull()
      press('ArrowRight')
      expect(scrollTo).toHaveBeenLastCalledWith({ left: 1200 })
      expect(animate).not.toHaveBeenCalled()
    })

    it('applies the chosen page colour to the entire book reader background without re-scrolling', async () => {
      paged()
      paging([0, 0, 1, 1, 2, 2])
      const { host } = await opened()
      const reader = host.querySelector('.book-reader') as HTMLElement
      const text = host.querySelector('.book-text') as HTMLElement
      const scrollTo = vi.mocked(Element.prototype.scrollTo)
      expect(reader.dataset.page).toBe('oledBlack')
      expect(text.dataset.page).toBe('oledBlack')
      scrollTo.mockClear()
      press('s')
      act(() => {
        host
          .querySelector<HTMLInputElement>(
            '.book-settings input[type="radio"][value="sepia"]',
          )
          ?.click()
      })
      expect(reader.dataset.page).toBe('sepia')
      expect(text.dataset.page).toBe('sepia')
      expect(scrollTo).not.toHaveBeenCalled()
    })

    it('turns immediately on an outer-third click right after closing Settings or toggling bars', async () => {
      paged()
      const page = paging([0, 0, 1, 1, 2, 2])
      const { host } = await opened()
      // Open Settings, close it by clicking the page, then click right third within DOUBLE_TAP_MS.
      press('s')
      expect(host.querySelector('.book-settings')).not.toBeNull()
      touch(host, { x: 100, at: 100 })
      expect(host.querySelector('.book-settings')).toBeNull()
      touch(host, { x: 500, at: 200 })
      expect(page()).toBe(1)
      // Toggle bars in the middle third, then click right third within DOUBLE_TAP_MS.
      touch(host, { x: 300, at: 1000 })
      expect(host.querySelector('.reader-top-bar')).not.toBeNull()
      touch(host, { x: 500, at: 1100 })
      expect(page()).toBe(2)
      expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    })

    it('marks a cover only where the edition opens on a page image', async () => {
      // jsdom has no `scrollTo`, which opening the book at its cover calls.
      Element.prototype.scrollTo = vi.fn()
      /** `covered` with only its title graphic, an image that is no page of its own, before block 0. */
      const titled = {
        ...covered,
        editions: {
          ...covered.editions,
          en: {
            ...covered.editions.en,
            figures: [{ before: 0, image: 4, alt: 'the title' }],
          },
        },
      }
      /**
       * `covered` with its title graphic before its cover, both before block
       * 0: its first figure there is no page image, so it opens on no cover.
       */
      const titleFirst = {
        ...covered,
        editions: {
          ...covered.editions,
          en: {
            ...covered.editions.en,
            figures: [
              { before: 0, image: 4, alt: 'the title' },
              { before: 0, image: 3, alt: 'the cover', page: true },
            ],
          },
        },
      }
      const coverOf = async (sent: unknown, twoPages = true) => {
        saveBookLayout({ paged: true, twoPages })
        const { host } = await opened(undefined, sent)
        return host.querySelector<HTMLElement>('.book-text')?.dataset.cover
      }
      expect([
        await coverOf(covered),
        await coverOf(titled),
        await coverOf(titleFirst),
        await coverOf(plated(true)),
        await coverOf(covered, false),
      ]).toEqual(['true', undefined, undefined, undefined, undefined])
    })

    it("lists F in the book's help under Layout", async () => {
      const { host } = await opened()
      press('?')
      const layout = [
        ...host.querySelectorAll('[aria-label="Keyboard help"] section'),
      ].find((section) => section.querySelector('h3')?.textContent === 'Layout')
      expect(
        [...(layout?.querySelectorAll('dl > div') ?? [])].map((row) => [
          row.querySelector('kbd')?.textContent,
          row.querySelector('dd')?.textContent,
        ]),
      ).toEqual([['F', 'two pages side by side, while page turning is on']])
    })
  })

  it('pages two editions compared, a page turning both', async () => {
    paged('compare')
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened()
    const text = host.querySelector<HTMLElement>('.book-text')
    expect(text?.dataset).toMatchObject({ paged: 'true', compared: 'true' })
    expect(host.querySelectorAll('.book-row')).toHaveLength(4)
    press('ArrowRight')
    expect(page()).toBe(1)
  })

  it('counts pages in the bar when paged, in the book and in its chapter', async () => {
    paged()
    // Chapter one's last block runs from page 2 onto page 3; chapter two
    // starts on page 4.
    paging([0, 0, [1, 2], 3, 3, 3])
    const { host } = await opened()
    touch(host, { x: 300 })
    expect(readout(host)).toBe(
      'page 1 of 4 · <1m read · CHAPTER ONE · page 1 of 3',
    )
    press('ArrowRight')
    expect(readout(host)).toBe(
      'page 2 of 4 · <1m read · CHAPTER ONE · page 2 of 3',
    )
    press('ArrowRight')
    expect(readout(host)).toBe(
      'page 3 of 4 · <1m read · CHAPTER ONE · page 3 of 3',
    )
    press('ArrowRight')
    expect(readout(host)).toBe('page 4 of 4 · <1m read · The End · page 1 of 1')
  })

  it('sets the text larger on = and +, smaller on -, and back on 0, keeping the block at the top', async () => {
    const { host } = await opened()
    const size = () =>
      host
        .querySelector<HTMLElement>('.book-text')
        ?.style.getPropertyValue('--book-text-size')
    scrolledPast(3)
    press('=')
    expect(size()).toBe('20px')
    press('+')
    expect(size()).toBe('22px')
    press('-')
    expect(size()).toBe('20px')
    expect(scrolledTo().at(-1)).toBe('3')
    press('0')
    expect(size()).toBe('18px')
  })

  /** Animation frames run only when `frame` is called, and none cancelled before then. */
  function frames() {
    const waiting = new Map<number, FrameRequestCallback>()
    // From 1, as a browser's are: the reader keeps 0 for no frame awaited.
    let made = 0
    vi.stubGlobal('requestAnimationFrame', (run: FrameRequestCallback) => {
      waiting.set(++made, run)
      return made
    })
    vi.stubGlobal('cancelAnimationFrame', (frame: number) => {
      waiting.delete(frame)
    })
    return () =>
      act(() => {
        const due = [...waiting.values()]
        waiting.clear()
        for (const run of due) run(0)
      })
  }

  /** A notch's worth or part of one, `deltaY` pixels, turned on `text`. */
  function wheelOn(text: HTMLElement, deltaY: number) {
    const event = new WheelEvent('wheel', {
      deltaY,
      deltaMode: 0,
      cancelable: true,
    })
    act(() => {
      text.dispatchEvent(event)
    })
    return event
  }

  it('sets a paged book’s text larger on the wheel up and smaller down, a step a notch, adding up a smooth wheel', async () => {
    const frame = frames()
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened()
    const text = host.querySelector('.book-text') as HTMLElement
    const size = () => text.style.getPropertyValue('--book-text-size')
    const wheel = (deltaY: number) => wheelOn(text, deltaY)
    expect(wheel(-100).defaultPrevented).toBe(true)
    expect(size()).toBe('20px')
    // The frame after a step ends the wait, so the part notch below is taken
    // up at once: turned while a frame is awaited, it would wait for the notch
    // that completes it, and a part notch that steps alone would go unseen.
    frame()
    wheel(-60)
    expect(size()).toBe('20px')
    wheel(-40)
    expect(size()).toBe('22px')
    frame()
    wheel(200)
    expect(size()).toBe('18px')
    // A part notch left over after a step is kept for the notches after it.
    frame()
    wheel(150)
    expect(size()).toBe('16px')
    frame()
    wheel(50)
    expect(size()).toBe('14px')
  })

  it('steps a paged book’s text at once on a lone notch, and the notches turned before the next frame together when it comes', async () => {
    const frame = frames()
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened()
    const text = host.querySelector('.book-text') as HTMLElement
    const size = () => text.style.getPropertyValue('--book-text-size')
    wheelOn(text, -100)
    expect(size()).toBe('20px')
    wheelOn(text, -100)
    wheelOn(text, -100)
    wheelOn(text, -100)
    expect(size()).toBe('20px')
    frame()
    expect(size()).toBe('26px')
    // A frame with no notch waiting ends the wait: the next notch steps at once.
    frame()
    wheelOn(text, 100)
    expect(size()).toBe('24px')
  })

  it('steps no notch still waiting for its frame, and takes no wheel, once the book is no longer paged', async () => {
    const frame = frames()
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened()
    touch(host, { x: 300 })
    const text = () => host.querySelector('.book-text') as HTMLElement
    const size = () => text().style.getPropertyValue('--book-text-size')
    wheelOn(text(), -100)
    wheelOn(text(), -100)
    expect(size()).toBe('20px')
    act(() => layoutButton(host, 'Page turning').click())
    // Any key has the text laid out before the frame the notch waits for.
    press('Shift')
    expect(text().dataset.paged).toBeUndefined()
    frame()
    expect(size()).toBe('20px')
    // Scrolled, the wheel scrolls the text: the paged wheel's listener has gone.
    expect(wheelOn(text(), -100).defaultPrevented).toBe(false)
  })

  describe('a layout asked for', () => {
    const text = (host: HTMLElement) =>
      host.querySelector('.book-text') as HTMLElement
    const pressedOn = (host: HTMLElement, name: string) =>
      layoutButton(host, name).getAttribute('aria-pressed')
    const fading = (host: HTMLElement) =>
      host.querySelector('.book-area')?.hasAttribute('data-laying-out')
    const timers = () => act(() => new Promise((done) => setTimeout(done, 20)))

    it('is shown on its button, and drawn, before the text is laid out for it', async () => {
      const frame = frames()
      paging([0, 0, 1, 1, 2, 2], 3)
      const { host } = await opened({ edition: 'en', slot: 3 })
      press('Tab')
      act(() => layoutButton(host, 'Page turning').click())
      expect(pressedOn(host, 'Page turning')).toBe('true')
      expect(fading(host)).toBe(true)
      // No wait lays the text out while the frame that shows the press is due.
      await timers()
      expect(text(host).dataset.paged).toBeUndefined()
      frame()
      expect(text(host).dataset.paged).toBeUndefined()
      await timers()
      expect(text(host).dataset.paged).toBe('true')
      expect(pressedOn(host, 'Page turning')).toBe('true')
      expect(fading(host)).toBe(false)
    })

    it('is laid out before the next press is heard, so each counts', async () => {
      paging([0, 0, 1, 1, 2, 2], 3)
      const { host } = await opened({ edition: 'en', slot: 3 })
      press('Tab')
      act(() => layoutButton(host, 'Page turning').click())
      press('F')
      expect(text(host).dataset.paged).toBe('true')
      expect(pressedOn(host, 'Two pages')).toBe('true')
      await laidOut()
      expect(text(host).dataset.spread).toBe('true')
    })

    it('is taken back by the same press again', async () => {
      paged()
      paging([0, 0, 1, 1, 2, 2])
      const { host } = await opened({ edition: 'en', slot: 3 })
      press('Tab')
      act(() => layoutButton(host, 'Page turning').click())
      act(() => layoutButton(host, 'Page turning').click())
      await laidOut()
      expect(text(host).dataset.paged).toBe('true')
      expect(pressedOn(host, 'Page turning')).toBe('true')
      expect(fading(host)).toBe(false)
    })

    it('is laid out before a size step after a Reset, which steps from the size reset to', async () => {
      localStorage.setItem(
        'taiyaku.prefs.book-text',
        JSON.stringify({ textSize: 26 }),
      )
      const { host } = await opened()
      const size = () => text(host).style.getPropertyValue('--book-text-size')
      press('s')
      const reset = [...host.querySelectorAll('button')].find(
        (b) => b.textContent === 'Reset to defaults',
      )
      act(() => reset?.click())
      expect(size()).toBe('26px')
      press('=')
      expect(size()).toBe('20px')
      await laidOut()
      expect(size()).toBe('20px')
    })

    it('is laid out with the last place a slider was drawn to, back where it began too', async () => {
      const { host } = await opened()
      const size = () => text(host).style.getPropertyValue('--book-text-size')
      press('s')
      const label = [...host.querySelectorAll('label')].find(
        (l) => l.textContent === 'Size',
      )
      const slider = host.querySelector(
        `#${CSS.escape(label?.htmlFor ?? '')}`,
      ) as HTMLInputElement
      await typeInto(slider, '24')
      await typeInto(slider, '18')
      await laidOut()
      expect(size()).toBe('18px')
      expect(slider.value).toBe('18')
    })

    it('is shown in the editions menu before the text is laid out for it', async () => {
      const { host } = await opened()
      press('Tab')
      const item = (name: string) => {
        editionsOpened(host)
        return [
          ...host.querySelectorAll<HTMLElement>(
            '[role="menu"] [role^="menuitem"]',
          ),
        ].find((i) => i.textContent === name) as HTMLElement
      }
      const button = () =>
        host.querySelector('.reader-top-bar [aria-haspopup="menu"]')
      const interlinear = item('Interlinear')
      act(() => interlinear.click())
      expect(button()?.textContent).toBe('Editions: Interlinear')
      expect(host.querySelector('.book-interlinear')).toBeNull()
      await laidOut()
      expect(host.querySelector('.book-interlinear')).not.toBeNull()
      const hide = item('Hide translation')
      act(() => hide.click())
      expect(fading(host)).toBe(true)
      expect(item('Hide translation').getAttribute('aria-checked')).toBe('true')
      expect(fading(host)).toBe(true)
    })

    it('is laid out with what clicks alone choose before then', async () => {
      const { host } = await opened()
      press('s')
      const control = (name: string) =>
        [...(settingsOf(host)?.querySelectorAll('input') ?? [])].find((input) =>
          [...(input.labels ?? [])].some((l) => l.textContent?.trim() === name),
        ) as HTMLInputElement
      const stored = () =>
        JSON.parse(localStorage.getItem('taiyaku.prefs.book-text') ?? '{}')
      const justified = control('Justify text').checked
      act(() => control('Justify text').click())
      act(() =>
        settingsOf(host)
          ?.querySelector<HTMLInputElement>('input[value="sepia"]')
          ?.click(),
      )
      await laidOut()
      expect(control('Justify text').checked).toBe(!justified)
      expect(text(host).hasAttribute('data-justify')).toBe(!justified)
      expect(text(host).dataset.page).toBe('sepia')
      expect(stored()).toMatchObject({ justify: !justified, page: 'sepia' })
    })

    it('is put back by a Reset clicked before then', async () => {
      const { host } = await opened()
      press('s')
      const reset = [...host.querySelectorAll('button')].find(
        (b) => b.textContent === 'Reset to defaults',
      )
      act(() => reset?.click())
      await laidOut()
      const justify = [...host.querySelectorAll('label')]
        .find((l) => l.textContent?.trim() === 'Justify text')
        ?.querySelector('input') as HTMLInputElement
      const justified = justify.checked
      act(() => justify.click())
      act(() => reset?.click())
      await laidOut()
      expect(justify.checked).toBe(justified)
      expect(text(host).hasAttribute('data-justify')).toBe(justified)
    })

    it.each(['pointerdown', 'wheel'])('is laid out on a %s', async (input) => {
      paging([0, 0, 1, 1, 2, 2], 3)
      const { host } = await opened({ edition: 'en', slot: 3 })
      press('Tab')
      act(() => layoutButton(host, 'Page turning').click())
      expect(text(host).dataset.paged).toBeUndefined()
      act(() => {
        text(host).dispatchEvent(new Event(input, { bubbles: true }))
      })
      expect(text(host).dataset.paged).toBe('true')
    })

    it('is shown in the settings panel before the text is laid out for it', async () => {
      const { host } = await opened()
      press('s')
      const pages = [
        ...(settingsOf(host)?.querySelectorAll('input') ?? []),
      ].find((input) =>
        [...(input.labels ?? [])].some(
          (l) => l.textContent?.trim() === 'Pages',
        ),
      ) as HTMLInputElement
      act(() => pages.click())
      expect(pages.checked).toBe(true)
      expect(text(host).dataset.paged).toBeUndefined()
      await laidOut()
      expect(pages.checked).toBe(true)
      expect(text(host).dataset.paged).toBe('true')
    })
  })

  it('leaves a compared, paged reader on its page when + is pressed at the largest size', async () => {
    paged('compare')
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ textSize: 40 }),
    )
    // The second row, block 1 beside ko 1-2, runs from page 0 to page 2.
    const page = paging([0, [0, 2], 2, 2])
    const { host } = await opened()
    const text = host.querySelector('.book-text') as HTMLElement
    press('ArrowRight')
    expect(page()).toBe(1)
    press('+')
    expect(text.style.getPropertyValue('--book-text-size')).toBe('40px')
    expect(page()).toBe(1)
  })

  it('leaves a compared, paged reader on its page when - is pressed at the smallest size', async () => {
    paged('compare')
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ textSize: 12 }),
    )
    const page = paging([0, [0, 2], 2, 2])
    await opened()
    press('ArrowRight')
    expect(page()).toBe(1)
    press('-')
    expect(page()).toBe(1)
  })

  it('leaves a compared, paged reader on its page when 0 is pressed at the usual size', async () => {
    paged('compare')
    const page = paging([0, [0, 2], 2, 2])
    const { host } = await opened()
    const text = host.querySelector('.book-text') as HTMLElement
    press('ArrowRight')
    expect(page()).toBe(1)
    press('0')
    expect(text.style.getPropertyValue('--book-text-size')).toBe('18px')
    expect(page()).toBe(1)
  })

  it('leaves a compared, paged reader on its page when the wheel turns up at the largest size', async () => {
    paged('compare')
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ textSize: 40 }),
    )
    const page = paging([0, [0, 2], 2, 2])
    const { host } = await opened()
    const text = host.querySelector('.book-text') as HTMLElement
    press('ArrowRight')
    expect(page()).toBe(1)
    wheelOn(text, -100)
    expect(text.style.getPropertyValue('--book-text-size')).toBe('40px')
    expect(page()).toBe(1)
  })

  it('leaves a compared, paged reader on its page when the wheel turns down at the smallest size', async () => {
    paged('compare')
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ textSize: 12 }),
    )
    const page = paging([0, [0, 2], 2, 2])
    const { host } = await opened()
    const text = host.querySelector('.book-text') as HTMLElement
    press('ArrowRight')
    expect(page()).toBe(1)
    wheelOn(text, 100)
    expect(text.style.getPropertyValue('--book-text-size')).toBe('12px')
    expect(page()).toBe(1)
  })

  it('leaves the wheel to scroll a book that is not paged', async () => {
    const { host } = await opened()
    const text = host.querySelector('.book-text') as HTMLElement
    const event = new WheelEvent('wheel', { deltaY: -100, cancelable: true })
    act(() => {
      text.dispatchEvent(event)
    })
    expect(event.defaultPrevented).toBe(false)
    expect(text.style.getPropertyValue('--book-text-size')).toBe('18px')
  })

  it('moves a screen less a line on the arrows when the book scrolls', async () => {
    const { host } = await opened()
    const text = host.querySelector('.book-text') as HTMLElement
    vi.spyOn(Element.prototype, 'clientHeight', 'get').mockReturnValue(500)
    vi.spyOn(Element.prototype, 'scrollHeight', 'get').mockReturnValue(1500)
    text.scrollTop = 500
    text.scrollBy = vi.fn()
    press('ArrowRight')
    press('PageUp')
    expect(vi.mocked(text.scrollBy).mock.calls).toEqual([
      [{ top: 450 }],
      [{ top: -450 }],
    ])
  })

  it('writes a note on the paragraph at the top on n, kept a moment after the last word', async () => {
    const { host, written } = await opened()
    scrolledPast(1)
    press('n')
    const box = host.querySelector<HTMLTextAreaElement>(
      '[role="dialog"][aria-label="Note"] textarea',
    )
    expect(box).not.toBeNull()
    act(() => box?.focus())
    await typeInto(box as HTMLTextAreaElement, 'who asks?')
    act(() => box?.blur())
    await saved()
    expect(written.at(-1)?.notes).toMatchObject([
      { edition: 'en', slot: 1, body: 'who asks?', color: 'amber' },
    ])
    expect(written.at(-1)?.notes[0]).not.toHaveProperty('text')
    expect(
      host
        .querySelector('[data-block="1"] .book-note-mark')
        ?.getAttribute('title'),
    ).toBe('who asks?')
  })

  it('has the words in a note’s box, and a deletion, after the page is left at once and the book opened again (O1048)', async () => {
    const wire = server()
    vi.stubGlobal('fetch', (url: string, init?: RequestInit) =>
      url === '/api/me'
        ? Promise.resolve(Response.json(administrator.who))
        : wire.fetch(url, init),
    )
    Element.prototype.scrollIntoView = vi.fn()
    const kept = () =>
      Array.from({ length: localStorage.length }, (_, i) => localStorage.key(i))
        .filter((k) => k?.startsWith('taiyaku.unsaved-notes.'))
        .map((k) => [String(k), localStorage.getItem(String(k)) ?? ''] as const)
    const box = (host: HTMLElement) =>
      host.querySelector(
        '[role="dialog"][aria-label="Note"] textarea',
      ) as HTMLTextAreaElement
    const open = async () => {
      const host = mount(
        <GateContext value={administrator}>
          <BookReader work="w" onLeave={vi.fn()} />
        </GateContext>,
      )
      await land()
      return host
    }
    /** What was kept laid back and sent, once the open tabs' time to answer is over. */
    const laidBack = async (bodies: string[]) => {
      await act(() =>
        vi.waitFor(
          () =>
            expect(wire.written.at(-1)?.notes.map((n) => n.body)).toEqual(
              bodies,
            ),
          { timeout: 4000 },
        ),
      )
      await land()
    }
    /** The tab gone, with no last event: nothing more is sent, nor kept by an unmount. */
    const gone = (host: HTMLElement) => {
      const held = kept()
      forgetNotesWrites()
      unmount(host)
      for (const [k] of kept()) localStorage.removeItem(k)
      for (const [k, v] of held) localStorage.setItem(k, v)
    }
    const first = await open()
    press('n')
    await typeInto(box(first), 'who asks?')
    gone(first)
    expect(wire.written).toHaveLength(0)
    const second = await open()
    await laidBack(['who asks?'])
    expect(kept()).toEqual([])
    touch(second, { on: second.querySelector('.book-note-mark') })
    await typeInto(box(second), 'who asks? nobody')
    const remove = [...second.querySelectorAll('button')].find(
      (b) => b.textContent === 'Delete',
    )
    act(() => remove?.click())
    gone(second)
    await open()
    await laidBack([])
  })

  it('offers a selection’s words as a highlight, and marks them in its colour', async () => {
    const { host, written } = await opened()
    select(host, 1, 1, 6)
    touch(host, { travel: 40 })
    const bar = host.querySelector('[role="toolbar"][aria-label="Selection"]')
    act(() =>
      (
        bar?.querySelector('[aria-label="rose"]') as HTMLElement | null
      )?.click(),
    )
    expect(host.querySelector('[role="toolbar"]')).toBeNull()
    expect(host.querySelector('[data-block="1"] mark')?.textContent).toBe(
      'Who?”',
    )
    await saved()
    expect(written.at(-1)?.notes).toMatchObject([
      { edition: 'en', slot: 1, text: { start: 1, end: 6 }, color: 'rose' },
    ])
  })

  it('lets go of a selection on Escape, its words and its bar both', async () => {
    const { host } = await opened()
    select(host, 1, 1, 6)
    touch(host, { travel: 40 })
    expect(host.querySelector('[role="toolbar"]')).not.toBeNull()
    press('Escape')
    expect(host.querySelector('[role="toolbar"]')).toBeNull()
    expect(window.getSelection()?.isCollapsed).toBe(true)
  })

  it('writes a note on a selection from the bar, and keeps a selection to its first paragraph', async () => {
    const { host, written } = await opened()
    const from = host.querySelector(
      '[data-block="1"] [data-sentence]',
    )?.firstChild
    const to = host.querySelector(
      '[data-block="2"] [data-sentence]',
    )?.firstChild
    const range = document.createRange()
    range.setStart(from as Node, 7)
    range.setEnd(to as Node, 3)
    window.getSelection()?.removeAllRanges()
    window.getSelection()?.addRange(range)
    touch(host, { travel: 40 })
    const bar = host.querySelector('[role="toolbar"]')
    const note = [...(bar?.querySelectorAll('button') ?? [])].find(
      (b) => b.textContent === 'Note',
    )
    act(() => note?.click())
    expect(
      host.querySelector('[role="dialog"][aria-label="Note"] .book-note-quote')
        ?.textContent,
    ).toBe('he asked.')
    await saved()
    expect(written.at(-1)?.notes[0].text).toEqual({ start: 7, end: 16 })
  })

  it('opens a note from its highlight or its mark, edits its colour, and deletes it', async () => {
    const { host, written } = await opened(undefined, book, [
      highlightOn('en', 1, 0, 3),
      note({ id: 'p', edition: 'en', slot: 2, body: 'gone' }),
    ])
    touch(host, { on: host.querySelector('mark') })
    const dialog = () =>
      host.querySelector('[role="dialog"][aria-label="Note"]')
    expect(dialog()?.querySelector('.book-note-quote')?.textContent).toBe('“Wh')
    act(() =>
      (
        dialog()?.querySelector('[aria-label="sky"]') as HTMLElement | null
      )?.click(),
    )
    await saved()
    expect(written.at(-1)?.notes[0].color).toBe('sky')
    touch(host, { on: host.querySelector('[data-block="2"] .book-note-mark') })
    expect(dialog()?.querySelector('textarea')?.value).toBe('gone')
    const remove = [...(dialog()?.querySelectorAll('button') ?? [])].find(
      (b) => b.textContent === 'Delete',
    )
    act(() => remove?.click())
    expect(dialog()).toBeNull()
    await saved()
    expect(written.at(-1)?.notes.map((n) => n.id)).toEqual(['h'])
  })

  it('marks another edition’s note on the paragraph a swap from it lands on, not as a highlight', async () => {
    const { host } = await opened(undefined, book, [highlightOn('ko', 2, 0, 2)])
    expect(host.querySelector('mark')).toBeNull()
    expect(
      host.querySelector('[data-block="1"] .book-note-mark'),
    ).not.toBeNull()
  })

  it('lists every note on a, and goes to one in its own edition', async () => {
    const { host } = await opened(undefined, book, [
      highlightOn('ko', 0, 0, 1),
      note({ id: 'p', edition: 'en', slot: 2, body: 'end' }),
    ])
    press('a')
    const list = host.querySelector('[role="dialog"][aria-label="Notes"]')
    const entries = [...(list?.querySelectorAll('li button') ?? [])]
    expect(entries.map((b) => b.textContent)).toEqual(['Nobody.end', '1'])
    act(() => (entries[1] as HTMLElement | null)?.click())
    expect(edition(host)).toBe('1장')
    expect(scrolledTo().at(-1)).toBe('0')
    expect(
      host.querySelector('[role="dialog"][aria-label="Note"]'),
    ).not.toBeNull()
  })

  it('opens no note made on an edition the book does not hold, compared, interlinear or neither', async () => {
    for (const mode of ['scroll', 'compare', 'interlinear']) {
      saveBookLayout({ mode })
      const { host } = await opened(undefined, book, [
        note({ id: 'c', edition: 'scan', slot: 3, body: 'a page' }),
        note({ id: 'p', edition: 'en', slot: 2, body: 'end' }),
      ])
      press('a')
      const list = host.querySelector('[role="dialog"][aria-label="Notes"]')
      const entries = [...(list?.querySelectorAll('li button') ?? [])]
      expect(entries.map((b) => b.textContent)).toEqual([
        'Nobody.end',
        'scan slot 4 · not in this booka page',
      ])
      act(() => (entries[1] as HTMLElement | null)?.click())
      expect(list?.isConnected).toBe(true)
      expect(host.querySelector('[aria-label="Note"]')).toBeNull()
      act(() => (entries[0] as HTMLElement | null)?.click())
      expect(edition(host)).toContain('CHAPTER ONE')
      expect(
        host.querySelector('[role="dialog"][aria-label="Note"] textarea'),
      ).toHaveProperty('value', 'end')
      unmount(host)
    }
  })

  it('closes a peek as a note in another edition is gone to, as a swap does', async () => {
    const { host } = await opened(undefined, book, [
      note({ id: 'k', edition: 'ko', slot: 3, body: 'nobody' }),
    ])
    scrolledPast(1)
    press('p')
    expect(peeked(host)?.[0]).toBe('1')
    press('a')
    const list = host.querySelector('[role="dialog"][aria-label="Notes"]')
    act(() => list?.querySelector<HTMLElement>('li button')?.click())
    expect(edition(host)).toBe('1장')
    expect(scrolledTo().at(-1)).toBe('3')
    expect(peeked(host)).toBeNull()
    expect(
      host.querySelector('[role="dialog"][aria-label="Note"] textarea'),
    ).toHaveProperty('value', 'nobody')
  })

  it('says there are no notes yet in an empty list', async () => {
    const { host } = await opened()
    press('a')
    expect(
      host.querySelector('[role="dialog"][aria-label="Notes"]')?.textContent,
    ).toContain('No notes yet')
  })

  it('undoes the last note edit on z, and redoes it on Z', async () => {
    const { host, written } = await opened()
    // The block a dot is drawn in is the one marked as its containing block,
    // and no block stays marked once its dot is gone.
    const dotted = (count: number) => {
      const dots = [...host.querySelectorAll('.book-note-mark')]
      expect(dots).toHaveLength(count)
      expect(host.querySelectorAll('[data-note-mark]')).toHaveLength(count)
      for (const dot of dots) {
        expect(
          dot.closest('[data-block]')?.hasAttribute('data-note-mark'),
        ).toBe(true)
      }
    }
    press('n')
    press('Escape')
    dotted(1)
    press('z')
    dotted(0)
    press('Z')
    dotted(1)
    await saved()
    expect(written.at(-1)?.notes).toHaveLength(1)
  })

  it.each([
    ['Close', 'amber', false],
    ['sky', 'sky', true],
    ['Delete', undefined, false],
  ] as const)(
    'keeps a note’s panel as its box is left, so the click on %s that left it lands',
    async (name, colour, open) => {
      const { host, written } = await opened()
      press('n')
      const dialog = () =>
        host.querySelector('[role="dialog"][aria-label="Note"]')
      const box = dialog()?.querySelector('textarea') as HTMLTextAreaElement
      const pressed = [...(dialog()?.querySelectorAll('button') ?? [])].find(
        (b) => b.textContent === name || b.getAttribute('aria-label') === name,
      ) as HTMLElement
      act(() => box.focus())
      await typeInto(box, 'who asks?')
      // A press on a button leaves the box before its click, and the click is
      // the button's only while the button pressed is still the one drawn.
      act(() => box.blur())
      expect(dialog()?.querySelector('textarea')).toBe(box)
      act(() => pressed.click())
      expect(dialog() !== null).toBe(open)
      await saved()
      expect(written.at(-1)?.notes).toMatchObject(
        colour ? [{ body: 'who asks?', color: colour }] : [],
      )
    },
  )

  it('deletes a note by a press that does not leave its box, the words typed there with it', async () => {
    const { host, written } = await opened()
    press('n')
    const dialog = host.querySelector('[role="dialog"][aria-label="Note"]')
    const box = dialog?.querySelector('textarea') as HTMLTextAreaElement
    act(() => box.focus())
    await typeInto(box, 'who asks?')
    const button = [...(dialog?.querySelectorAll('button') ?? [])].find(
      (b) => b.textContent === 'Delete',
    )
    act(() => button?.click())
    expect(host.querySelector('[role="dialog"]')).toBeNull()
    await saved()
    expect(written.at(-1)?.notes).toEqual([])
  })

  it('shows a note’s words in its box as an undo and a redo change them', async () => {
    const { host, written } = await opened()
    press('n')
    const box = host.querySelector(
      '[role="dialog"][aria-label="Note"] textarea',
    ) as HTMLTextAreaElement
    act(() => box.focus())
    await typeInto(box, 'who asks?')
    act(() => box.blur())
    press('z')
    expect(box.isConnected).toBe(true)
    expect(box.value).toBe('')
    press('Z')
    expect(box.value).toBe('who asks?')
    await saved()
    expect(written.at(-1)?.notes).toMatchObject([{ body: 'who asks?' }])
  })

  it('writes the words in a note’s box with a colour pressed without leaving it', async () => {
    const { host, written } = await opened()
    press('n')
    const dialog = host.querySelector('[role="dialog"][aria-label="Note"]')
    const box = dialog?.querySelector('textarea') as HTMLTextAreaElement
    act(() => box.focus())
    await typeInto(box, 'who asks?')
    act(() =>
      dialog?.querySelector<HTMLElement>('button[aria-label="sky"]')?.click(),
    )
    expect(document.activeElement).toBe(box)
    await saved()
    expect(written.at(-1)?.notes).toMatchObject([
      { body: 'who asks?', color: 'sky' },
    ])
  })

  it('marks no block for a highlight, which draws no dot', async () => {
    const { host } = await opened(undefined, book, [
      highlightOn('en', 1, 0, 3),
      note({ id: 'p', edition: 'en', slot: 2, body: 'kept' }),
    ])
    expect(host.querySelector('[data-block="1"] mark')).not.toBeNull()
    expect(
      [...host.querySelectorAll('[data-note-mark]')].map((block) =>
        block.getAttribute('data-block'),
      ),
    ).toEqual(['2'])
  })

  it('says a note cannot be kept where the notes came with no tag to write against', async () => {
    const { fetch } = server()
    const answer = fetch.getMockImplementation()
    fetch.mockImplementation(async (url: string, init?: RequestInit) =>
      url === '/api/works/w/notes'
        ? Response.json({ work: 'w', notes: [] })
        : (answer?.(url, init) as Promise<Response>),
    )
    vi.stubGlobal('fetch', fetch)
    Element.prototype.scrollIntoView = vi.fn()
    const host = mount(<BookReader work="w" onLeave={vi.fn()} />)
    await land()
    press('n')
    await saved()
    expect(host.querySelector('.book-notice')?.textContent).toContain(
      'not being saved',
    )
    expect(
      fetch.mock.calls.some(
        ([url, init]) => url === '/api/works/w/notes' && init?.method === 'PUT',
      ),
    ).toBe(false)
  })

  /** The reader on `sentenced`, its server answering `/api/dictionary/` with `dictionary`. */
  async function withDictionary(
    dictionary: (lang: string, word: string) => Response,
  ) {
    const { fetch, written } = server(undefined, sentenced)
    const answer = fetch.getMockImplementation()
    const asked: string[] = []
    fetch.mockImplementation((url: string, init?: RequestInit) => {
      const found = url.match(/^\/api\/dictionary\/([^/]+)\/(.+)$/)
      if (!found) return answer?.(url, init) as Promise<Response>
      const [lang, word] = [found[1], decodeURIComponent(found[2])]
      asked.push(`${lang}:${word}`)
      return Promise.resolve(dictionary(lang, word))
    })
    vi.stubGlobal('fetch', fetch)
    Element.prototype.scrollIntoView = vi.fn()
    const host = mount(<BookReader work="w" onLeave={vi.fn()} />)
    await land()
    return { host, written, asked }
  }

  const lookUp = async (host: HTMLElement) => {
    select(host, 1, 0, 3)
    touch(host, { travel: 40 })
    const bar = host.querySelector('[role="toolbar"][aria-label="Selection"]')
    const button = [...(bar?.querySelectorAll('button') ?? [])].find(
      (b) => b.textContent === 'Look up',
    )
    await act(async () => {
      button?.click()
      await new Promise((resolve) => setTimeout(resolve, 0))
    })
  }

  it('looks a selected word up in its language’s dictionary, and keeps its meaning on it', async () => {
    const { host, written, asked } = await withDictionary(() =>
      Response.json([
        { word: 'who', pos: 'pron', glosses: ['what person'], via: null },
      ]),
    )
    await lookUp(host)
    expect(asked).toEqual(['en:Who'])
    const panel = host.querySelector('[role="dialog"][aria-label="Look up"]')
    expect(panel?.querySelector('.reader-panel-title')?.textContent).toBe('Who')
    expect(panel?.querySelector('ol')?.textContent).toBe('what person')
    const keep = [...(panel?.querySelectorAll('button') ?? [])].find(
      (b) => b.textContent === 'Save word',
    )
    act(() => keep?.click())
    expect(host.querySelector('[aria-label="Look up"]')).toBeNull()
    await saved()
    expect(written.at(-1)?.notes).toMatchObject([
      {
        edition: 'en',
        slot: 1,
        text: { start: 0, end: 3 },
        body: 'who [pron]: what person',
      },
    ])
  })

  it('says when the server has no dictionary for the book’s language', async () => {
    const { host } = await withDictionary(
      () => new Response('no dictionary', { status: 404 }),
    )
    await lookUp(host)
    expect(host.querySelector('[aria-label="Look up"] p')?.textContent).toBe(
      'This server has no dictionary for en.',
    )
  })

  describe('the look-up mode', () => {
    /** One Japanese edition, its second block two sentences. */
    const japanese = {
      title: '猫',
      hub: 'ja',
      editions: {
        ja: {
          label: '日本語',
          language: 'ja',
          blocks: [
            { text: '一', heading: true, sentences: [[0, 1]] },
            {
              text: '吾輩は猫である。名前はまだ無い。',
              heading: false,
              sentences: [
                [0, 8],
                [8, 16],
              ],
            },
          ],
        },
      },
      alignments: [],
    }

    /** `japanese` with `text` as its second block, its edition tagged `language`. */
    const japaneseOf = (text: string, language: string | null = 'ja') => ({
      ...japanese,
      editions: {
        ja: {
          ...japanese.editions.ja,
          language,
          blocks: [
            japanese.editions.ja.blocks[0],
            { text, heading: false, sentences: [[0, text.length]] },
          ],
        },
      },
    })

    /** `japanese` with an English edition to swap to, block for block. */
    const bilingual = {
      ...japanese,
      editions: {
        ...japanese.editions,
        en: {
          label: 'English',
          language: 'en',
          blocks: [
            { text: 'One', heading: true, sentences: [[0, 3]] },
            {
              text: 'I am a cat. No name yet.',
              heading: false,
              sentences: [
                [0, 11],
                [12, 24],
              ],
            },
          ],
        },
      },
      alignments: [
        {
          to: 'en',
          pins: [],
          links: [
            [0, 1, 0, 1],
            [1, 2, 1, 2],
          ],
          sentences: [
            [0, 1, 0, 1],
            [1, 2, 1, 2],
            [2, 3, 2, 3],
          ],
        },
      ],
    }

    const on = () =>
      localStorage.setItem('taiyaku.prefs.lookup', JSON.stringify({ on: true }))

    afterEach(() => {
      Reflect.deleteProperty(document, 'caretPositionFromPoint')
    })

    /**
     * Has the browser's caret-from-point answer character `at` of block
     * `block`'s own words, wherever the press is.
     */
    function caretOn(host: HTMLElement, block: number, at: number) {
      const [offsetNode, offset] = pointIn(host, block, at)
      Object.defineProperty(document, 'caretPositionFromPoint', {
        configurable: true,
        value: () => ({ offsetNode, offset }),
      })
    }

    /**
     * Lays block `block`'s own words out on one line as Chromium answers for
     * them: each code point 20 px wide from x = 0, the line from y = 90 to 110.
     * The caret at a point is at the nearer edge of the character under it, in
     * that character's own text node, so the far half of a node's last
     * character puts it at the end of that node. Answered by `api`, the call
     * a browser has.
     */
    function layOutLine(
      host: HTMLElement,
      block: number,
      api:
        | 'caretPositionFromPoint'
        | 'caretRangeFromPoint' = 'caretPositionFromPoint',
    ) {
      const words = host.querySelector(
        `[data-block="${block}"] [data-text]`,
      ) as Node
      const walker = document.createTreeWalker(words, NodeFilter.SHOW_TEXT, {
        acceptNode: (node) =>
          node.parentElement?.closest('[data-aside]')
            ? NodeFilter.FILTER_REJECT
            : NodeFilter.FILTER_ACCEPT,
      })
      const nodes: Text[] = []
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        nodes.push(node as Text)
      }
      const whole = nodes.map((node) => node.data).join('')
      const points = [...whole]
      const startOf = (node: Text) =>
        nodes
          .slice(0, nodes.indexOf(node))
          .reduce((n, word) => n + word.length, 0)
      const drawnAt = (at: number) => [...whole.slice(0, at)].length * 20
      const caret = (x: number) => {
        const index = Math.max(
          0,
          Math.min(points.length - 1, Math.floor(x / 20)),
        )
        const from = points.slice(0, index).join('').length
        const at = x - index * 20 < 10 ? from : from + points[index].length
        const node = nodes.find(
          (word) => from < startOf(word) + word.length,
        ) as Text
        return { node, offset: at - startOf(node) }
      }
      Object.defineProperty(document, api, {
        configurable: true,
        value: (x: number) => {
          const { node, offset } = caret(x)
          return api === 'caretPositionFromPoint'
            ? { offsetNode: node, offset }
            : { startContainer: node, startOffset: offset }
        },
      })
      Object.defineProperty(Range.prototype, 'getClientRects', {
        configurable: true,
        value(this: Range) {
          if (!nodes.includes(this.startContainer as Text)) return []
          const from = startOf(this.startContainer as Text) + this.startOffset
          const to = startOf(this.endContainer as Text) + this.endOffset
          return [
            { left: drawnAt(from), right: drawnAt(to), top: 90, bottom: 110 },
          ]
        },
      })
      onTestFinished(() => {
        Reflect.deleteProperty(document, api)
        Reflect.deleteProperty(Range.prototype, 'getClientRects')
      })
    }

    /**
     * The reader on `sent`, its server answering a word's look-up and a
     * text's longest word with `dictionary`, and `asked` each, as
     * `lang:word` or `lang:at:text`.
     */
    async function reader(
      sent: unknown,
      dictionary: (asked: string) => Response | Promise<Response> = () =>
        Response.json([]),
      notes: Note[] = [],
    ) {
      const { fetch, written } = server(undefined, sent, notes)
      const answer = fetch.getMockImplementation()
      const asked: string[] = []
      fetch.mockImplementation((url: string, init?: RequestInit) => {
        const found = url.match(/^\/api\/dictionary\/([^/]+)\/(at\/)?(.+)$/)
        if (!found) return answer?.(url, init) as Promise<Response>
        const what = `${found[1]}:${found[2] ? 'at:' : ''}${decodeURIComponent(found[3])}`
        asked.push(what)
        return Promise.resolve(dictionary(what))
      })
      vi.stubGlobal('fetch', fetch)
      Element.prototype.scrollIntoView = vi.fn()
      const host = mount(<BookReader work="w" onLeave={vi.fn()} />)
      await land()
      return { host, written, asked, fetch }
    }

    /** A tap on block `block`'s own words at character `at`, and its answer let land. */
    async function tapOn(
      host: HTMLElement,
      block: number,
      at: number,
      x = 100,
    ) {
      caretOn(host, block, at)
      touch(host, {
        on: host.querySelector(`[data-block="${block}"] [data-sentence]`),
        x,
      })
      await land()
    }

    const panel = () =>
      document.querySelector('[role="dialog"][aria-label="Look up"]')
    const bars = (host: HTMLElement) =>
      host.querySelector('.reader-top-bar') !== null
    const selectedText = () => window.getSelection()?.toString()
    const who = { word: 'who', pos: 'pron', glosses: ['a person'], via: null }
    const lookUpTitle = () =>
      panel()?.querySelector('.reader-panel-title')?.textContent
    const saveWord = () =>
      [...(panel()?.querySelectorAll('button') ?? [])].find(
        (b) => b.textContent === 'Save word',
      )

    /** Block `block`'s characters `start` up to `end` selected by a drag, and looked up from the bar. */
    async function lookUpFromBar(
      host: HTMLElement,
      block: number,
      start: number,
      end: number,
    ) {
      select(host, block, start, end)
      touch(host, { travel: 40 })
      const button = [
        ...host.querySelectorAll(
          '[role="toolbar"][aria-label="Selection"] button',
        ),
      ].find((b) => b.textContent === 'Look up') as HTMLElement
      act(() => button.click())
      await land()
    }

    it('leaves a tap to show the bars when the mode is off, looking nothing up', async () => {
      const { host, asked } = await reader(sentenced)
      await tapOn(host, 1, 13)
      expect(bars(host)).toBe(true)
      expect(asked).toEqual([])
      expect(panel()).toBeNull()
    })

    it('turns on and off on l and from its button in the bars, remembered', async () => {
      const { host } = await reader(sentenced)
      press('l')
      press('Tab')
      const button = () =>
        [...host.querySelectorAll('button')].find(
          (b) => b.textContent === 'Look up words',
        )
      expect(button()?.getAttribute('aria-pressed')).toBe('true')
      expect(
        JSON.parse(localStorage.getItem('taiyaku.prefs.lookup') ?? '{}'),
      ).toEqual({ on: true, includeEarlierBooks: true })
      act(() => button()?.click())
      expect(button()?.getAttribute('aria-pressed')).toBe('false')
      act(() => button()?.click())
      const again = mount(<BookReader work="w" onLeave={vi.fn()} />)
      await land()
      press('Tab')
      const kept = [...again.querySelectorAll('button')].find(
        (b) => b.textContent === 'Look up words',
      )
      expect(kept?.getAttribute('aria-pressed')).toBe('true')
    })

    it('looks up the word tapped, selected, the bars left as they were', async () => {
      on()
      const { host, asked } = await reader(sentenced, () =>
        Response.json([who]),
      )
      await tapOn(host, 1, 13)
      expect(asked).toEqual(['en:Nobody'])
      expect(panel()?.querySelector('.reader-panel-title')?.textContent).toBe(
        'Nobody',
      )
      expect(selectedText()).toBe('Nobody')
      expect(bars(host)).toBe(false)
    })

    it('offers Save word only once the notes are read, keeping a word saved then and another device’s notes', async () => {
      on()
      const { fetch, written } = server(undefined, sentenced, [
        note({ id: 'theirs', slot: 0, body: 'theirs' }),
      ])
      const answer = fetch.getMockImplementation()
      let read = () => {}
      const notesRead = new Promise<void>((resolve) => {
        read = resolve
      })
      fetch.mockImplementation(async (url: string, init?: RequestInit) => {
        if (url === '/api/works/w/notes' && init?.method !== 'PUT') {
          await notesRead
        }
        if (url.startsWith('/api/dictionary/')) return Response.json([who])
        return answer?.(url, init) as Promise<Response>
      })
      vi.stubGlobal('fetch', fetch)
      Element.prototype.scrollIntoView = vi.fn()
      const host = mount(<BookReader work="w" onLeave={vi.fn()} />)
      await land()
      await tapOn(host, 1, 2)
      expect(lookUpTitle()).toBe('Who')
      expect(saveWord()?.hasAttribute('disabled')).toBe(true)
      read()
      await land()
      expect(saveWord()?.hasAttribute('disabled')).toBe(false)
      act(() => saveWord()?.click())
      await saved()
      expect(written.at(-1)?.notes).toMatchObject([
        { id: 'theirs' },
        { edition: 'en', slot: 1, text: { start: 0, end: 3 } },
      ])
    })

    it('looks up a Japanese text’s longest word from the character tapped, and saves that word', async () => {
      on()
      const { host, asked, written } = await reader(japanese, () =>
        Response.json({ length: 5, entries: [who] }),
      )
      await tapOn(host, 1, 3)
      expect(asked).toEqual(['ja:at:猫である。名前はまだ無い。'])
      expect(selectedText()).toBe('猫である。')
      expect(panel()?.querySelector('.reader-panel-title')?.textContent).toBe(
        '猫である。',
      )
      const save = [...(panel()?.querySelectorAll('button') ?? [])].find(
        (b) => b.textContent === 'Save word',
      )
      act(() => save?.click())
      await saved()
      expect(written.at(-1)?.notes).toMatchObject([
        { edition: 'ja', slot: 1, text: { start: 3, end: 8 } },
      ])
    })

    it('says so when the server has no Japanese dictionary', async () => {
      on()
      const { host } = await reader(
        japanese,
        () => new Response('none', { status: 404 }),
      )
      await tapOn(host, 1, 3)
      expect(panel()?.querySelector('p')?.textContent).toBe(
        'This server has no dictionary for ja.',
      )
      expect(window.getSelection()?.isCollapsed).toBe(true)
    })

    it.each([
      ['one page', {}, undefined],
      ['two pages', { twoPages: true }, 'true'],
    ])(
      'looks a word up from either outer third and the middle of a paged text on %s, turning no page',
      async (_, extra, spread) => {
        on()
        saveBookLayout({ mode: 'scroll', paged: true, ...extra })
        // The words run onto a second page, so a spread has one to turn to.
        const page = paging([0, [0, 1]])
        const { host, asked } = await reader(sentenced, () =>
          Response.json([who]),
        )
        expect(
          host.querySelector<HTMLElement>('.book-text')?.dataset.spread,
        ).toBe(spread)
        await tapOn(host, 1, 13, 500)
        expect(page()).toBe(0)
        expect(asked).toEqual(['en:Nobody'])
        expect(lookUpTitle()).toBe('Nobody')
        expect(selectedText()).toBe('Nobody')
        expect(bars(host)).toBe(false)
        press('Escape')
        await tapOn(host, 1, 0, 100)
        expect(page()).toBe(0)
        expect(asked).toEqual(['en:Nobody', 'en:Who'])
        expect(lookUpTitle()).toBe('Who')
        press('Escape')
        await tapOn(host, 1, 13, 300)
        expect(asked).toHaveLength(3)
        expect(page()).toBe(0)
      },
    )

    it('turns the page at once from a tap on no word in either outer third with the mode on, and shows the bars from the middle', async () => {
      on()
      paged()
      const page = paging([0, 0, 1])
      const { host, asked } = await reader(sentenced)
      const sentence = host.querySelector('[data-block="1"] [data-sentence]')
      caretOn(host, 1, 10)
      touch(host, { on: sentence, x: 500 }, false)
      expect(page()).toBe(1)
      touch(host, { on: sentence, x: 100 }, false)
      expect(page()).toBe(0)
      expect(bars(host)).toBe(false)
      touch(host, { on: sentence, x: 300 })
      expect(bars(host)).toBe(true)
      expect(page()).toBe(0)
      await land()
      expect(asked).toEqual([])
    })

    it('turns the page at once from a tap beside a paged column in either outer third with the mode on, looking up nothing under it', async () => {
      on()
      paged()
      const page = paging([0, 0, 1])
      const { host, asked } = await reader(sentenced, () =>
        Response.json([who]),
      )
      const beside = host.querySelector('.book-area')
      expect(beside).toBe(host.querySelector('.book-text')?.parentElement)
      // A word under the point, as the next page's, clipped, lies there.
      caretOn(host, 1, 13)
      touch(host, { on: beside, x: 500 }, false)
      expect(page()).toBe(1)
      touch(host, { on: beside, x: 100 }, false)
      expect(page()).toBe(0)
      await land()
      expect(asked).toEqual([])
      expect(panel()).toBeNull()
    })

    it('shows the bars from a tap beside a paged column in the middle third with the mode on, looking up nothing under it', async () => {
      on()
      paged()
      const page = paging([0, 0, 1])
      const { host, asked } = await reader(sentenced, () =>
        Response.json([who]),
      )
      const beside = host.querySelector('.book-area')
      expect(beside).toBe(host.querySelector('.book-text')?.parentElement)
      caretOn(host, 1, 13)
      touch(host, { on: beside, x: 300 })
      expect(bars(host)).toBe(true)
      expect(page()).toBe(0)
      await land()
      expect(asked).toEqual([])
      expect(panel()).toBeNull()
    })

    it('looks a word up from either outer third of a paged vertical text, turning no page, and turns on from a tap on no word in its left third', async () => {
      on()
      localStorage.setItem(
        'taiyaku.prefs.book-text',
        JSON.stringify({ writingDirection: 'vertical' }),
      )
      paged()
      paging([0, [0, 1]])
      // Paged vertical text's pages run down, each the text's height, which
      // `paging` leaves at 0: the pages turned to are the `top`s scrolled to.
      vi.spyOn(Element.prototype, 'clientHeight', 'get').mockImplementation(
        function (this: Element) {
          return this.classList.contains('book-text') ? 800 : 0
        },
      )
      const turns = () =>
        vi
          .mocked(Element.prototype.scrollTo)
          .mock.calls.map(([to]) => (to as ScrollToOptions).top)
          .filter((top) => top)
      const { host, asked } = await reader(japanese, () =>
        Response.json({ length: 2, entries: [who] }),
      )
      expect(
        host.querySelector<HTMLElement>('.book-text')?.dataset.vertical,
      ).toBe('true')
      await tapOn(host, 1, 3, 100)
      expect(asked).toEqual(['ja:at:猫である。名前はまだ無い。'])
      expect(lookUpTitle()).toBe('猫で')
      expect(turns()).toEqual([])
      press('Escape')
      await tapOn(host, 1, 0, 500)
      expect(asked.at(-1)).toBe('ja:at:吾輩は猫である。名前はまだ無い。')
      expect(lookUpTitle()).toBe('吾輩')
      expect(turns()).toEqual([])
      press('Escape')
      caretOn(host, 1, 7)
      const sentence = host.querySelector('[data-block="1"] [data-sentence]')
      touch(host, { on: sentence, x: 100 }, false)
      expect(turns()).toEqual([800])
      await land()
      expect(asked).toHaveLength(2)
    })

    it('looks up a word tapped in an outer third with a look-up open, replacing it, and closes it from a tap on no word there, turning no page', async () => {
      on()
      paged()
      const page = paging([0, 0, 1])
      const { host, asked } = await reader(sentenced, () =>
        Response.json([who]),
      )
      await tapOn(host, 1, 13, 300)
      const sentence = host.querySelector('[data-block="1"] [data-sentence]')
      // Below the look-up's box, which `paging` lays over the first line.
      caretOn(host, 1, 0)
      touch(host, { on: sentence, x: 500, y: 200 })
      await land()
      expect(asked).toEqual(['en:Nobody', 'en:Who'])
      expect(lookUpTitle()).toBe('Who')
      expect(selectedText()).toBe('Who')
      expect(page()).toBe(0)
      caretOn(host, 1, 10)
      touch(host, { on: sentence, x: 500, y: 200 })
      expect(panel()).toBeNull()
      expect(page()).toBe(0)
      await land()
      expect(asked).toHaveLength(2)
    })

    it('closes the look-up and peeks on a double tap on a word in an outer third of a paged text, turning no page', async () => {
      on()
      paged()
      const page = paging([0, 0, 1])
      const { host } = await reader(sentenced, () => Response.json([who]))
      caretOn(host, 1, 13)
      const at = later()
      const sentence = host.querySelector('[data-block="1"] [data-sentence]')
      touch(host, { on: sentence, x: 500, at }, false)
      await land()
      expect(panel()).not.toBeNull()
      expect(page()).toBe(0)
      touch(host, { on: sentence, x: 500, at: at + 150 })
      await land()
      expect(panel()).toBeNull()
      expect(window.getSelection()?.isCollapsed).toBe(true)
      expect(peeked(host)?.[0]).toBe('1')
      expect(bars(host)).toBe(false)
      expect(page()).toBe(0)
    })

    it('looks up a highlighted word in an outer third of a paged text, and opens its note from the mark beside it', async () => {
      on()
      paged()
      const page = paging([0, 0, 1])
      const { host, asked } = await reader(sentenced, () => Response.json([]), [
        highlightOn('en', 1, 0, 3),
        note({ id: 'p', edition: 'en', slot: 1, body: 'a mark' }),
      ])
      caretOn(host, 1, 1)
      touch(
        host,
        { on: host.querySelector('[data-block="1"] mark'), x: 500 },
        false,
      )
      await land()
      expect(asked).toEqual(['en:Who'])
      expect(page()).toBe(0)
      // Below the look-up's box, which `paging` lays over the first line.
      touch(host, {
        on: host.querySelector('.book-note-mark'),
        x: 500,
        y: 200,
      })
      expect(
        host.querySelector('[role="dialog"][aria-label="Note"]'),
      ).not.toBeNull()
      await land()
      expect(asked).toEqual(['en:Who'])
      expect(page()).toBe(0)
    })

    it('turns the page from a tap on a word in an outer third with the mode off, looking nothing up', async () => {
      paged()
      const page = paging([0, 0, 1])
      const { host, asked } = await reader(sentenced, () =>
        Response.json([who]),
      )
      caretOn(host, 1, 13)
      const sentence = host.querySelector('[data-block="1"] [data-sentence]')
      touch(host, { on: sentence, x: 500 }, false)
      expect(page()).toBe(1)
      await land()
      expect(asked).toEqual([])
      expect(panel()).toBeNull()
    })

    it('still waits on a tap on an outer third compared and paged with the mode on, turning after the wait and looking nothing up', async () => {
      on()
      saveBookLayout({ mode: 'compare', paged: true })
      const page = paging([0, 0, 1])
      const { host, asked } = await reader(sentenced)
      const second = host.querySelector(
        '[data-pick="left:1"] [data-sentence="2"]',
      )
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      touch(host, { on: second, x: 500 }, false)
      expect(page()).toBe(0)
      act(() => vi.advanceTimersByTime(200))
      expect(page()).toBe(1)
      vi.useRealTimers()
      await land()
      expect(asked).toEqual([])
    })

    it('looks a word up from any third of a scrolled text', async () => {
      on()
      const { host, asked } = await reader(sentenced, () =>
        Response.json([who]),
      )
      await tapOn(host, 1, 13, 500)
      expect(asked).toEqual(['en:Nobody'])
    })

    it('saves a word on the edition it was looked up in, after a swap to another', async () => {
      on()
      const { host, written } = await reader(sentenced, () =>
        Response.json([who]),
      )
      await tapOn(host, 1, 13)
      press(' ')
      await land()
      const save = [...(panel()?.querySelectorAll('button') ?? [])].find(
        (b) => b.textContent === 'Save word',
      )
      act(() => save?.click())
      await saved()
      expect(written.at(-1)?.notes).toMatchObject([
        { edition: 'en', slot: 1, text: { start: 11, end: 17 } },
      ])
    })

    it('takes a tap on a space as a tap, looking nothing up', async () => {
      on()
      const { host, asked } = await reader(sentenced)
      await tapOn(host, 1, 10)
      expect(bars(host)).toBe(true)
      expect(asked).toEqual([])
    })

    it('takes a tap on Japanese punctuation as a tap, looking nothing up', async () => {
      on()
      const { host, asked } = await reader(japanese)
      await tapOn(host, 1, 7)
      expect(bars(host)).toBe(true)
      expect(asked).toEqual([])
    })

    it('shows the last word tapped, though the first one’s answer comes last', async () => {
      on()
      const first = deferred<Response>()
      const { host } = await reader(japanese, (asked) =>
        asked.startsWith('ja:at:猫')
          ? first.promise
          : Response.json({ length: 2, entries: [who] }),
      )
      await tapOn(host, 1, 3)
      await tapOn(host, 1, 8)
      await flush(() =>
        first.resolve(Response.json({ length: 5, entries: [] })),
      )
      await land()
      expect(panel()?.querySelector('.reader-panel-title')?.textContent).toBe(
        '名前',
      )
      expect(selectedText()).toBe('名前')
    })

    it('shows the last English word tapped, though the first one’s answer comes last', async () => {
      on()
      const first = deferred<Response>()
      const { host } = await reader(sentenced, (asked) =>
        asked === 'en:Who' ? first.promise : Response.json([who]),
      )
      await tapOn(host, 1, 1)
      await tapOn(host, 1, 13)
      await flush(() => first.resolve(Response.json([])))
      await land()
      expect(panel()?.querySelector('.reader-panel-title')?.textContent).toBe(
        'Nobody',
      )
      expect(panel()?.querySelector('ol')?.textContent).toBe('a person')
      expect(selectedText()).toBe('Nobody')
    })

    it('looks up a highlighted word, and opens a note from its mark', async () => {
      on()
      const { host, asked } = await reader(sentenced, () => Response.json([]), [
        highlightOn('en', 1, 0, 3),
        note({ id: 'p', edition: 'en', slot: 1, body: 'a mark' }),
      ])
      caretOn(host, 1, 1)
      touch(host, { on: host.querySelector('[data-block="1"] mark') })
      await land()
      expect(asked).toEqual(['en:Who'])
      expect(panel()).not.toBeNull()
      touch(host, { on: host.querySelector('.book-note-mark') })
      expect(
        host.querySelector('[role="dialog"][aria-label="Note"]'),
      ).not.toBeNull()
      expect(asked).toEqual(['en:Who'])
    })

    it('leaves a selection made since alone when the look-up closes', async () => {
      on()
      const { host } = await reader(sentenced, () => Response.json([who]))
      await tapOn(host, 1, 13)
      expect(selectedText()).toBe('Nobody')
      select(host, 1, 0, 3)
      const close = [...(panel()?.querySelectorAll('button') ?? [])].find(
        (b) => b.textContent === 'Close',
      )
      act(() => close?.click())
      expect(panel()).toBeNull()
      expect(selectedText()).toBe('Who')
    })

    it('lets go of its own selection when the look-up closes', async () => {
      on()
      const { host } = await reader(sentenced, () => Response.json([who]))
      await tapOn(host, 1, 13)
      expect(selectedText()).toBe('Nobody')
      press('Escape')
      expect(panel()).toBeNull()
      expect(window.getSelection()?.isCollapsed).toBe(true)
    })

    it('closes the look-up and its selection on a double tap, and peeks', async () => {
      on()
      const { host } = await reader(sentenced, () => Response.json([who]))
      caretOn(host, 1, 13)
      const at = later()
      const sentence = host.querySelector('[data-block="1"] [data-sentence]')
      touch(host, { on: sentence, at })
      await land()
      expect(panel()).not.toBeNull()
      touch(host, { on: sentence, at: at + 150 })
      await land()
      expect(panel()).toBeNull()
      expect(window.getSelection()?.isCollapsed).toBe(true)
      expect(peeked(host)?.[0]).toBe('1')
      expect(bars(host)).toBe(false)
    })

    it('still selects on a drag or a long press, closing an open look-up', async () => {
      on()
      const { host, asked } = await reader(sentenced, () =>
        Response.json([who]),
      )
      await tapOn(host, 1, 13)
      expect(asked).toEqual(['en:Nobody'])
      select(host, 1, 0, 3)
      touch(host, { travel: 40 })
      expect(
        host.querySelector('[role="toolbar"][aria-label="Selection"]'),
      ).not.toBeNull()
      expect(panel()).toBeNull()
      expect(selectedText()).toBe('Who')
      select(host, 1, 11, 17)
      touch(host, { held: 600 })
      expect(
        host.querySelector('[role="toolbar"][aria-label="Selection"]'),
      ).not.toBeNull()
      expect(asked).toEqual(['en:Nobody'])
    })

    it('reveals a hidden interlinear line on a tap, and takes one on a peek as a tap', async () => {
      on()
      saveBookLayout({ mode: 'interlinear', hideTranslation: true })
      const { host, asked } = await reader(sentenced)
      const line = () =>
        host.querySelector<HTMLElement>('[data-interlinear="2"]') as HTMLElement
      const caret = line().firstChild as Node
      Object.defineProperty(document, 'caretPositionFromPoint', {
        configurable: true,
        value: () => ({ offsetNode: caret, offset: 1 }),
      })
      touch(host, { on: line() })
      await land()
      expect(line().hasAttribute('data-hidden')).toBe(false)
      expect(bars(host)).toBe(false)
      expect(asked).toEqual([])
    })

    it('takes a tap on a peek as a tap, looking nothing up', async () => {
      on()
      const { host, asked } = await reader(sentenced)
      press('p')
      const peek = host.querySelector('.book-peek') as HTMLElement
      const caret = peek.querySelector('span')?.firstChild ?? peek
      Object.defineProperty(document, 'caretPositionFromPoint', {
        configurable: true,
        value: () => ({ offsetNode: caret, offset: 1 }),
      })
      touch(host, { on: peek })
      await land()
      expect(bars(host)).toBe(true)
      expect(asked).toEqual([])
    })

    it('takes a tap on a character’s far half as one on that character, and one on the next character’s near half as one on that', async () => {
      on()
      const { host, asked } = await reader(japanese, () =>
        Response.json({ length: 1, entries: [who] }),
      )
      layOutLine(host, 1)
      const sentence = host.querySelector('[data-block="1"] [data-sentence]')
      // 猫 is drawn from 60 to 80, で from 80 to 100.
      touch(host, { on: sentence, x: 75 })
      await land()
      touch(host, { on: sentence, x: 85 })
      await land()
      expect(asked).toEqual([
        'ja:at:猫である。名前はまだ無い。',
        'ja:at:である。名前はまだ無い。',
      ])
    })

    it('takes a tap on a glossed kanji’s far half, which puts the caret at the end of its own node, as one on the kanji, and one on the next character’s near half as one on that', async () => {
      on()
      const glossed = {
        ...japanese,
        editions: {
          ja: {
            ...japanese.editions.ja,
            blocks: [
              japanese.editions.ja.blocks[0],
              {
                ...japanese.editions.ja.blocks[1],
                marks: [{ kind: 'ruby', start: 3, end: 4, reading: 'ねこ' }],
              },
            ],
          },
        },
      }
      const { host, asked } = await reader(glossed, () =>
        Response.json({ length: 1, entries: [who] }),
      )
      layOutLine(host, 1)
      const ruby = host.querySelector('[data-block="1"] ruby')
      touch(host, { on: ruby, x: 75 })
      await land()
      touch(host, { on: ruby, x: 85 })
      await land()
      expect(asked).toEqual([
        'ja:at:猫である。名前はまだ無い。',
        'ja:at:である。名前はまだ無い。',
      ])
    })

    it('takes a tap on the far half of a kanji outside the BMP as one on the whole kanji', async () => {
      on()
      const paired = {
        ...japanese,
        editions: {
          ja: {
            ...japanese.editions.ja,
            blocks: [
              japanese.editions.ja.blocks[0],
              {
                text: '\u{20BB7}野家の牛丼。',
                heading: false,
                sentences: [[0, 8]],
              },
            ],
          },
        },
      }
      const { host, asked } = await reader(paired, () =>
        Response.json({ length: 1, entries: [who] }),
      )
      layOutLine(host, 1)
      const sentence = host.querySelector('[data-block="1"] [data-sentence]')
      touch(host, { on: sentence, x: 15 })
      await land()
      touch(host, { on: sentence, x: 25 })
      await land()
      expect(asked).toEqual([
        'ja:at:\u{20BB7}野家の牛丼。',
        'ja:at:野家の牛丼。',
      ])
    })

    it('takes a tap on the far half of a spacing voicing mark as one on the mark, which begins no word, and not on its kana', async () => {
      on()
      // ゛ is drawn as a glyph of its own, so a press on it is on the mark,
      // though a clip keeps it with its kana (O654).
      const { host, asked } = await reader(japaneseOf('か゛きの家。'), () =>
        Response.json({ length: 1, entries: [who] }),
      )
      layOutLine(host, 1)
      const sentence = host.querySelector('[data-block="1"] [data-sentence]')
      // か is drawn from 0 to 20, ゛ from 20 to 40, き from 40 to 60.
      touch(host, { on: sentence, x: 15 })
      await land()
      touch(host, { on: sentence, x: 35 })
      await land()
      touch(host, { on: sentence, x: 45 })
      await land()
      expect(asked).toEqual(['ja:at:か゛きの家。', 'ja:at:きの家。'])
    })

    it('finds the character by the older caret call where a browser has only that', async () => {
      on()
      const { host, asked } = await reader(japanese, () =>
        Response.json({ length: 1, entries: [who] }),
      )
      layOutLine(host, 1, 'caretRangeFromPoint')
      touch(host, {
        on: host.querySelector('[data-block="1"] [data-sentence]'),
        x: 85,
      })
      await land()
      expect(asked).toEqual(['ja:at:である。名前はまだ無い。'])
    })

    it.each([
      ['off the line, across it', { x: 75, y: 130 }],
      ['past the end of the line', { x: 200, y: 100 }],
    ])(
      'leaves a tap on no character, %s, to show the bars, looking nothing up',
      async (_where, point) => {
        on()
        // Ending on a kanji, which a tap taken for the last character would ask for.
        const ending = {
          ...japanese,
          editions: {
            ja: {
              ...japanese.editions.ja,
              blocks: [
                japanese.editions.ja.blocks[0],
                { text: '吾輩は猫', heading: false, sentences: [[0, 4]] },
              ],
            },
          },
        }
        const { host, asked } = await reader(ending)
        layOutLine(host, 1)
        touch(host, {
          on: host.querySelector('[data-block="1"] [data-sentence]'),
          ...point,
        })
        await land()
        expect(asked).toEqual([])
        expect(panel()).toBeNull()
        expect(bars(host)).toBe(true)
      },
    )

    it('keeps the light on the word a hold after a tap selects again, for the selection bar', async () => {
      on()
      const { host } = await reader(sentenced, () => Response.json([who]))
      await tapOn(host, 1, 13)
      expect(selectedText()).toBe('Nobody')
      touch(host, { held: 600 })
      expect(
        host.querySelector('[role="toolbar"][aria-label="Selection"]'),
      ).not.toBeNull()
      expect(panel()).toBeNull()
      expect(selectedText()).toBe('Nobody')
    })

    it('counts a tap on a ruby’s reading as one on the start of its base', async () => {
      on()
      const ruby = {
        ...japanese,
        editions: {
          ja: {
            ...japanese.editions.ja,
            blocks: [
              japanese.editions.ja.blocks[0],
              {
                ...japanese.editions.ja.blocks[1],
                marks: [{ kind: 'ruby', start: 3, end: 4, reading: 'ねこ' }],
              },
            ],
          },
        },
      }
      const { host, asked } = await reader(ruby, () =>
        Response.json({ length: 1, entries: [who] }),
      )
      const rt = host.querySelector('[data-block="1"] rt') as HTMLElement
      Object.defineProperty(document, 'caretPositionFromPoint', {
        configurable: true,
        value: () => ({ offsetNode: rt.firstChild, offset: 1 }),
      })
      touch(host, { on: rt })
      await land()
      expect(asked).toEqual(['ja:at:猫である。名前はまだ無い。'])
      expect(selectedText()).toBe('猫')
    })

    it('lights nothing in the edition swapped to when the answer lands there, and saves on the edition asked in', async () => {
      on()
      const answer = deferred<Response>()
      const { host, written } = await reader(bilingual, () => answer.promise)
      await tapOn(host, 1, 3)
      press(' ')
      await land()
      expect(
        host.querySelector('[data-block="1"] [data-text]')?.textContent,
      ).toBe('I am a cat. No name yet.')
      await flush(() =>
        answer.resolve(Response.json({ length: 3, entries: [who] })),
      )
      await land()
      expect(lookUpTitle()).toBe('猫であ')
      expect(selectedText()).toBe('')
      act(() => saveWord()?.click())
      await saved()
      expect(written.at(-1)?.notes).toMatchObject([
        { edition: 'ja', slot: 1, text: { start: 3, end: 6 } },
      ])
    })

    it('reads a stored mode that is not true as off, and turns it on at the first press', async () => {
      localStorage.setItem(
        'taiyaku.prefs.lookup',
        JSON.stringify({ on: 'yes' }),
      )
      const { host, asked } = await reader(sentenced, () =>
        Response.json([who]),
      )
      await tapOn(host, 1, 13)
      expect(asked).toEqual([])
      expect(panel()).toBeNull()
      const button = [...host.querySelectorAll('button')].find(
        (b) => b.textContent === 'Look up words',
      ) as HTMLElement
      expect(button.getAttribute('aria-pressed')).toBe('false')
      act(() => button.click())
      expect(button.getAttribute('aria-pressed')).toBe('true')
    })

    it('asks only the sixteen code points from the character tapped of a block that runs on past them', async () => {
      on()
      const { host, asked } = await reader(
        japaneseOf(
          '吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。',
        ),
        () => Response.json({ length: 1, entries: [who] }),
      )
      await tapOn(host, 1, 3)
      expect(asked).toEqual(['ja:at:猫である。名前はまだ無い。どこで'])
    })

    it('selects nothing when the answer lands after the look-up closed', async () => {
      on()
      const answer = deferred<Response>()
      const { host } = await reader(japanese, () => answer.promise)
      await tapOn(host, 1, 3)
      press('Escape')
      expect(panel()).toBeNull()
      await flush(() =>
        answer.resolve(Response.json({ length: 5, entries: [who] })),
      )
      await land()
      expect(panel()).toBeNull()
      expect(selectedText()).toBe('')
    })

    it('keeps a later tap’s entries when an earlier tap’s look-up fails last', async () => {
      on()
      const first = deferred<Response>()
      const { host } = await reader(japanese, (asked) =>
        asked.startsWith('ja:at:猫')
          ? first.promise
          : Response.json({ length: 2, entries: [who] }),
      )
      await tapOn(host, 1, 3)
      await tapOn(host, 1, 8)
      await flush(() => first.resolve(new Response('gone', { status: 500 })))
      await land()
      expect(lookUpTitle()).toBe('名前')
      expect(panel()?.querySelector('ol')?.textContent).toBe('a person')
    })

    it('says the look-up failed when the server refuses it, whatever the refusal holds', async () => {
      on()
      const { host } = await reader(japanese, () =>
        Response.json({ length: 1, entries: [who] }, { status: 500 }),
      )
      await tapOn(host, 1, 3)
      expect(panel()?.querySelector('p')?.textContent).toContain(': 500 ')
      expect(panel()?.querySelector('ol')).toBeNull()
    })

    it('escapes the text in the address it asks', async () => {
      on()
      const { host, fetch } = await reader(japaneseOf('何だ?本当か'), () =>
        Response.json({ length: 1, entries: [who] }),
      )
      await tapOn(host, 1, 0)
      expect(
        fetch.mock.calls
          .map(([url]) => url)
          .filter((url) => url.startsWith('/api/dictionary/')),
      ).toEqual([
        '/api/dictionary/ja/at/%E4%BD%95%E3%81%A0%3F%E6%9C%AC%E5%BD%93%E3%81%8B',
      ])
    })

    it('escapes the language in the address of a longest-word search', async () => {
      const { fetch } = await reader(japanese, () =>
        Response.json({ length: 1, entries: [who] }),
      )
      await lookUpAt('ja/JP', '何')
      expect(fetch.mock.calls.at(-1)?.[0]).toBe(
        '/api/dictionary/ja%2FJP/at/%E4%BD%95',
      )
    })

    it('escapes an edition’s language in the address of a word it asks', async () => {
      on()
      const { host, fetch } = await reader(japaneseOf('cat', 'ja/JP'))
      await tapOn(host, 1, 0)
      expect(fetch.mock.calls.at(-1)?.[0]).toBe('/api/dictionary/ja%2FJP/cat')
    })

    it('titles the look-up with the character tapped until an answer names a word, and after one that names none', async () => {
      on()
      const answer = deferred<Response>()
      const { host } = await reader(japanese, () => answer.promise)
      await tapOn(host, 1, 3)
      expect(lookUpTitle()).toBe('猫')
      expect(panel()?.querySelector('p')?.textContent).toBe('Looking it up…')
      await flush(() =>
        answer.resolve(Response.json({ length: 0, entries: [] })),
      )
      await land()
      expect(lookUpTitle()).toBe('猫')
      expect(selectedText()).toBe('')
      expect(panel()?.querySelector('p')?.textContent).toBe(
        'Not in the dictionary.',
      )
    })

    it('drops a tap’s answer once the look-up has moved to a selection from the bar', async () => {
      on()
      const answer = deferred<Response>()
      const { host } = await reader(japanese, (asked) =>
        asked.startsWith('ja:at:') ? answer.promise : Response.json([who]),
      )
      await tapOn(host, 1, 3)
      // With the mode off, the drag below leaves the look-up open.
      press('l')
      await lookUpFromBar(host, 1, 8, 10)
      expect(lookUpTitle()).toBe('名前')
      await flush(() =>
        answer.resolve(Response.json({ length: 5, entries: [] })),
      )
      await land()
      expect(lookUpTitle()).toBe('名前')
      expect(panel()?.querySelector('ol')?.textContent).toBe('a person')
    })

    it('drops a Japanese tap’s answer once a word is tapped in the edition swapped to', async () => {
      on()
      const answer = deferred<Response>()
      const { host } = await reader(bilingual, (asked) =>
        asked.startsWith('ja:at:') ? answer.promise : Response.json([who]),
      )
      await tapOn(host, 1, 3)
      press(' ')
      await land()
      await tapOn(host, 1, 7)
      expect(lookUpTitle()).toBe('cat')
      await flush(() =>
        answer.resolve(Response.json({ length: 5, entries: [] })),
      )
      await land()
      expect(lookUpTitle()).toBe('cat')
      expect(selectedText()).toBe('cat')
    })

    it('leaves a look-up opened from the selection bar open through a new hold, with the mode off', async () => {
      const { host } = await reader(sentenced, () => Response.json([who]))
      await lookUpFromBar(host, 1, 0, 3)
      expect(panel()).not.toBeNull()
      select(host, 1, 11, 17)
      touch(host, { held: 600 })
      expect(panel()).not.toBeNull()
    })

    describe('the route a tap takes', () => {
      const KANA = '吾輩は猫である。名前はまだ無い。'
      const HANZI = '我是一只猫。名字还没有。'
      const JAPANESE: [string, string | null][] = [
        ['ja', 'ja'],
        ['ja-JP', 'ja-JP'],
        ['jpn', 'jpn'],
        ['no tag, its text with kana', null],
      ]

      it.each(JAPANESE)(
        'asks the Japanese dictionary for the longest word from the character tapped: %s',
        async (_, language) => {
          on()
          const { host, asked } = await reader(japaneseOf(KANA, language), () =>
            Response.json({ length: 2, entries: [who] }),
          )
          await tapOn(host, 1, 3)
          expect(asked).toEqual(['ja:at:猫である。名前はまだ無い。'])
          expect(lookUpTitle()).toBe('猫で')
        },
      )

      it.each(JAPANESE)(
        'names the Japanese dictionary when the server has none: %s',
        async (_, language) => {
          on()
          const { host } = await reader(
            japaneseOf(KANA, language),
            () => new Response('none', { status: 404 }),
          )
          await tapOn(host, 1, 3)
          expect(panel()?.querySelector('p')?.textContent).toBe(
            'This server has no dictionary for ja.',
          )
        },
      )

      // `isJapanese` reads an `und` tag's text, as it does a missing tag's.
      const SELECTED: [string, string | null][] = [
        ...JAPANESE,
        ['und, its text with kana', 'und'],
      ]

      it.each(SELECTED)(
        'asks the Japanese dictionary for a word looked up from the selection bar, as a tap does: %s',
        async (_, language) => {
          const { host, asked } = await reader(japaneseOf(KANA, language), () =>
            Response.json([who]),
          )
          await lookUpFromBar(host, 1, 3, 4)
          expect(asked).toEqual(['ja:猫'])
          expect(lookUpTitle()).toBe('猫')
        },
      )

      it.each(SELECTED)(
        'names the Japanese dictionary from the selection bar when the server has none: %s',
        async (_, language) => {
          const { host } = await reader(
            japaneseOf(KANA, language),
            () => new Response('none', { status: 404 }),
          )
          await lookUpFromBar(host, 1, 3, 4)
          expect(panel()?.querySelector('p')?.textContent).toBe(
            'This server has no dictionary for ja.',
          )
        },
      )

      it.each<[string, string, number]>([
        ['jav', KANA, 3],
        ['zh', HANZI, 4],
        ['und', HANZI, 4],
      ])(
        'looks a word up from the selection bar in its own language: %s',
        async (language, text, at) => {
          const { host, asked } = await reader(japaneseOf(text, language), () =>
            Response.json([who]),
          )
          await lookUpFromBar(host, 1, at, at + 1)
          expect(asked).toEqual([`${language}:猫`])
          expect(lookUpTitle()).toBe('猫')
        },
      )

      it('asks nothing from the selection bar for an untagged edition all in kanji, which names no language', async () => {
        const { host, asked } = await reader(japaneseOf(HANZI, null))
        await lookUpFromBar(host, 1, 4, 5)
        expect(asked).toEqual([])
        expect(panel()?.querySelector('p')?.textContent).toBe(
          'This server has no dictionary for a book that names no language.',
        )
      })

      it('asks the English dictionary from the selection bar in a Japanese book swapped to its English edition', async () => {
        const { host, asked } = await reader(bilingual, () =>
          Response.json([who]),
        )
        press(' ')
        await land()
        expect(
          host.querySelector('.book-text [data-block="1"]')?.textContent,
        ).toBe('I am a cat. No name yet.')
        await lookUpFromBar(host, 1, 7, 10)
        expect(asked).toEqual(['en:cat'])
        expect(lookUpTitle()).toBe('cat')
      })

      it('saves the longest word of an edition tagged jpn on that edition', async () => {
        on()
        const { host, written } = await reader(japaneseOf(KANA, 'jpn'), () =>
          Response.json({ length: 2, entries: [who] }),
        )
        await tapOn(host, 1, 3)
        act(() => saveWord()?.click())
        await saved()
        expect(written.at(-1)?.notes).toMatchObject([
          { edition: 'ja', slot: 1, text: { start: 3, end: 5 } },
        ])
      })

      it.each([
        ['jav', KANA, '吾輩は猫である'],
        ['zh', HANZI, '我是一只猫'],
      ])(
        'looks up the run of letters tapped in its own language: %s',
        async (language, text, run) => {
          on()
          const { host, asked } = await reader(japaneseOf(text, language), () =>
            Response.json([who]),
          )
          await tapOn(host, 1, 3)
          expect(asked).toEqual([`${language}:${run}`])
          expect(lookUpTitle()).toBe(run)
        },
      )

      it('asks nothing for an untagged edition all in kanji, which names no language', async () => {
        on()
        const { host, asked } = await reader(japaneseOf(HANZI, null))
        await tapOn(host, 1, 3)
        expect(asked).toEqual([])
        expect(panel()?.querySelector('p')?.textContent).toBe(
          'This server has no dictionary for a book that names no language.',
        )
      })
    })

    it('leaves the mode off for an l typed into the search box, and turns it on for one outside it', async () => {
      const { host } = await reader(japanese)
      const mode = () => localStorage.getItem('taiyaku.prefs.lookup')
      press('/')
      const box = host.querySelector('input[type="search"]') as HTMLInputElement
      act(() => {
        box.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'l',
            bubbles: true,
            cancelable: true,
          }),
        )
      })
      expect(JSON.parse(mode() ?? '{}').on).not.toBe(true)
      press('Escape')
      press('l')
      expect(JSON.parse(mode() ?? '{}')).toEqual({
        on: true,
        includeEarlierBooks: true,
      })
    })

    it('lists the keys of finding and looking up once each in Help', async () => {
      const { host } = await reader(japanese)
      press('?')
      const keys = [
        ...host.querySelectorAll('[aria-label="Keyboard help"] kbd'),
      ].map((key) => key.textContent)
      for (const key of ['/', ']', '[', 'l']) {
        expect(keys.filter((listed) => listed === key)).toEqual([key])
      }
    })

    describe('in a Korean book', () => {
      /** The second block's text: 10년 at 3, 4번지에 at 7, 11월이 at 12, 2000 at 17. */
      const KOREAN = '그는 10년 4번지에 11월이 2000 살았다.'

      it.each([
        ['the digit of 10년', 3, '10년'],
        ['the letter of 10년', 5, '10년'],
        ['the digit of 4번지에', 7, '4번지에'],
        ['the particle of 4번지에', 10, '4번지에'],
        ['the digit of 11월이', 12, '11월이'],
        ['the particle of 11월이', 15, '11월이'],
      ])(
        'looks up and lights the whole run from %s',
        async (_name, at, run) => {
          on()
          const { host, asked } = await reader(japaneseOf(KOREAN, 'ko'))
          await tapOn(host, 1, at)
          expect(asked).toEqual([`ko:${run}`])
          expect(lookUpTitle()).toBe(run)
          expect(selectedText()).toBe(run)
        },
      )

      it.each(['ko', 'KO', 'ko-KR', 'ko_KR'])(
        'takes digits in for an edition tagged %s',
        async (tag) => {
          on()
          const { host, asked } = await reader(japaneseOf(KOREAN, tag))
          await tapOn(host, 1, 3)
          expect(asked).toEqual([`${tag}:10년`])
        },
      )

      it('takes a tap on a bare number as a tap, looking nothing up', async () => {
        on()
        const { host, asked } = await reader(japaneseOf(KOREAN, 'ko'))
        await tapOn(host, 1, 18)
        expect(asked).toEqual([])
        expect(bars(host)).toBe(true)
      })

      it.each([
        ['Spanish', 'es'],
        ['English', 'en'],
        ['a language whose tag only begins as Korean’s does', 'kok'],
      ])('leaves digits out of a word in %s', async (_name, tag) => {
        on()
        const { host, asked } = await reader(japaneseOf('Pasó 10años.', tag))
        await tapOn(host, 1, 5)
        expect(asked).toEqual([])
        expect(bars(host)).toBe(true)
        await tapOn(host, 1, 8)
        expect(asked).toEqual([`${tag}:años`])
        expect(selectedText()).toBe('años')
      })
    })

    it('saves a word looked up from the selection bar on its own edition after a swap, with the mode off', async () => {
      const { host, written } = await reader(sentenced, () =>
        Response.json([who]),
      )
      await lookUpFromBar(host, 1, 0, 3)
      press(' ')
      await land()
      act(() => saveWord()?.click())
      await saved()
      expect(written.at(-1)?.notes).toMatchObject([
        { edition: 'en', slot: 1, text: { start: 0, end: 3 } },
      ])
    })

    describe('a selection as the edition read changes', () => {
      const bar = (host: HTMLElement) =>
        host.querySelector('[role="toolbar"][aria-label="Selection"]')

      /** The bar up over characters `start` to `end` of the second block. */
      async function selecting(start: number, end: number, notes?: Note[]) {
        const opened = await reader(bilingual, undefined, notes)
        select(opened.host, 1, start, end)
        touch(opened.host, { travel: 40 })
        expect(edition(opened.host)).toBe('一')
        expect(bar(opened.host)).not.toBeNull()
        return opened
      }

      /** Go to the one note in the Notes list. */
      const goToNote = (host: HTMLElement) => {
        press('a')
        const entry = host.querySelector<HTMLElement>(
          '[role="dialog"][aria-label="Notes"] li button',
        )
        if (!entry) throw new Error('no note in the list')
        act(() => entry.click())
      }

      /** The reader's own scroll, which drops the bar and leaves the selection. */
      const scrollAway = (host: HTMLElement) => {
        const text = host.querySelector('.book-text') as HTMLElement
        act(() => {
          text.scrollTop = 40
          text.dispatchEvent(new Event('scroll'))
        })
        expect(bar(host)).toBeNull()
      }

      /** A release held in place, with nothing newly selected. */
      const release = (host: HTMLElement) => touch(host, { held: 600 })

      it('goes at a swap, and its bar with it', async () => {
        const { host } = await selecting(3, 4)
        press(' ')
        await land()
        expect(edition(host)).toBe('One')
        expect(bar(host)).toBeNull()
      })

      it.each([
        ['off', () => {}],
        ['on', on],
      ])(
        'goes from the page too at a swap when it runs across two sentences, with the mode %s',
        async (_, set) => {
          set()
          const { host } = await selecting(3, 12)
          press(' ')
          await land()
          expect(edition(host)).toBe('One')
          expect(bar(host)).toBeNull()
          expect(window.getSelection()?.isCollapsed).toBe(true)
          release(host)
          expect(bar(host)).toBeNull()
        },
      )

      it.each([
        ['off', () => {}],
        ['on', on],
      ])(
        'goes from the page at a swap after a scroll has dropped its bar, with the mode %s',
        async (_, set) => {
          set()
          const { host } = await selecting(3, 12)
          scrollAway(host)
          expect(window.getSelection()?.isCollapsed).toBe(false)
          press(' ')
          await land()
          expect(edition(host)).toBe('One')
          expect(window.getSelection()?.isCollapsed).toBe(true)
          release(host)
          expect(bar(host)).toBeNull()
        },
      )

      it('stays at a swap after a scroll when it was made since outside the text', async () => {
        const outside = document.createElement('p')
        outside.textContent = 'Outside the reader.'
        document.body.append(outside)
        onTestFinished(() => outside.remove())
        const { host } = await selecting(3, 12)
        scrollAway(host)
        window.getSelection()?.selectAllChildren(outside)
        press(' ')
        await land()
        expect(edition(host)).toBe('One')
        expect(window.getSelection()?.toString()).toBe('Outside the reader.')
      })

      it('goes from the page at a swap when it was drawn up into the text from below it', async () => {
        const below = document.createElement('p')
        below.textContent = 'Below the text.'
        onTestFinished(() => below.remove())
        const { host } = await reader(bilingual)
        document.body.append(below)
        const selection = window.getSelection()
        selection?.setBaseAndExtent(
          below.firstChild as Node,
          5,
          ...pointIn(host, 1, 3),
        )
        expect(selection?.anchorNode).toBe(below.firstChild)
        touch(host, { travel: 40 })
        expect(bar(host)).not.toBeNull()
        press(' ')
        await land()
        expect(edition(host)).toBe('One')
        release(host)
        expect(bar(host)).toBeNull()
      })

      it('goes when a note in another edition is opened from the list', async () => {
        const { host } = await selecting(3, 4, [highlightOn('en', 1, 0, 1)])
        goToNote(host)
        expect(edition(host)).toBe('One')
        expect(bar(host)).toBeNull()
      })

      it('stays when a note in the same edition is opened from the list', async () => {
        const { host } = await selecting(3, 4, [highlightOn('ja', 1, 0, 1)])
        goToNote(host)
        expect(edition(host)).toBe('一')
        expect(bar(host)).not.toBeNull()
      })

      it('goes at a swap without clearing a selection made since outside the text', async () => {
        const outside = document.createElement('p')
        outside.textContent = 'Outside the reader.'
        document.body.append(outside)
        onTestFinished(() => outside.remove())
        const { host } = await selecting(3, 12)
        window.getSelection()?.selectAllChildren(outside)
        press(' ')
        await land()
        expect(edition(host)).toBe('One')
        expect(bar(host)).toBeNull()
        expect(window.getSelection()?.toString()).toBe('Outside the reader.')
      })
    })

    describe('the characters a look-up asks for', () => {
      const para = (text: string) => ({
        text,
        heading: false,
        sentences: [[0, text.length]],
      })
      /** Its second word, `Ned`, starts at 5 and runs on 183 units, the 128th a letter. */
      const RUN = `Then Ned Reed kept the lamp${' and kept it burning'.repeat(8)}.`
      /** Its second word, `Ned`, starts at 5, the 128th unit from there the first half of 😀. */
      const PAIR = `Then ${'Ned Reed waited'.padEnd(127, '.')}😀 and left.`
      /** `ko` the hub and `en` beside it, block for block, `en` alone with character data. */
      const cast = {
        title: 'The Lamp',
        hub: 'ko',
        editions: {
          ko: {
            label: 'Korean',
            language: 'ko',
            blocks: [
              { text: '하나', heading: true, sentences: [[0, 2]] },
              para('에이다가 등불을 켰다.'),
              para('그때 네드 리드가 등불을 지켰다.'),
              para('에이다는 네드 리드를 보았다.'),
              para('그는 기다리다 떠났다.'),
              para('마라 벨이 돌아왔다.'),
              para('느-느-네드 리드가 들어왔다.'),
            ],
          },
          en: {
            label: 'English',
            language: 'en',
            characters: true,
            blocks: [
              { text: 'One', heading: true, sentences: [[0, 3]] },
              para('Ada lit the lamp.'),
              para(RUN),
              para('Ada saw Ned Reed go.'),
              para(PAIR),
              para('Mara Vell came back.'),
              para('N-N-Ned Reed came in.'),
            ],
          },
        },
        alignments: [
          {
            to: 'en',
            pins: [],
            links: [0, 1, 2, 3, 4, 5, 6].map((b) => [b, b + 1, b, b + 1]),
            sentences: [0, 1, 2, 3, 4, 5, 6].map((b) => [b, b + 1, b, b + 1]),
          },
        ],
      }
      const inEnglish = { edition: 'en', slot: 0 }
      /** The address a tap in `edition`'s block `block`, the words `before` it, asks the characters route at. */
      const asksFor = (
        edition: string,
        block: number,
        text: string,
        earlier: 0 | 1,
        before: string,
      ) =>
        `/api/works/w/${edition}/book/characters?block=${block}&text=${encodeURIComponent(text)}&earlier=${earlier}&before=${encodeURIComponent(before)}`
      /** `RUN` from `Ned` on, cut to 128 units. */
      const fromNed = RUN.slice(5, 5 + 128)

      /**
       * The reader on `sent`, at `saved` where given, its server answering a
       * word with `answers.dictionary` or else `who`, a longest word with two
       * characters, and the characters route with `answers.characters` for
       * the text asked or else a book haiyaku holds that names no one.
       * `asked` lists the dictionary's requests as `reader`'s does, and
       * `characters` the characters route's addresses.
       */
      async function withCharacters(
        sent: unknown,
        saved?: { edition: string; slot: number },
        answers: {
          characters?: (text: string) => Response | Promise<Response>
          dictionary?: () => Response | Promise<Response>
        } = {},
      ) {
        const { fetch } = server(saved, sent)
        const answer = fetch.getMockImplementation()
        const asked: string[] = []
        fetch.mockImplementation((url: string, init?: RequestInit) => {
          if (url.includes('/book/characters?')) {
            const text = new URL(url, 'http://reader').searchParams.get('text')
            return Promise.resolve(
              answers.characters?.(text ?? '') ?? Response.json(naming()),
            )
          }
          const found = url.match(/^\/api\/dictionary\/([^/]+)\/(at\/)?(.+)$/)
          if (!found) return answer?.(url, init) as Promise<Response>
          asked.push(
            `${found[1]}:${found[2] ? 'at:' : ''}${decodeURIComponent(found[3])}`,
          )
          return Promise.resolve(
            found[2]
              ? Response.json({ length: 2, entries: [who] })
              : (answers.dictionary?.() ?? Response.json([who])),
          )
        })
        vi.stubGlobal('fetch', fetch)
        Element.prototype.scrollIntoView = vi.fn()
        const host = mount(<BookReader work="w" onLeave={vi.fn()} />)
        await land()
        const characters = () =>
          fetch.mock.calls
            .map(([url]) => url)
            .filter((url) => url.includes('/book/characters'))
        return { host, asked, characters }
      }

      it('asks for the characters a tapped word names, from the word on, with the words before it and the earlier books', async () => {
        on()
        const { host, characters } = await withCharacters(cast, inEnglish)
        await tapOn(host, 2, 6)
        expect(characters()).toEqual([asksFor('en', 2, fromNed, 1, 'Then ')])
      })

      it('sends no words before a tap on a block’s first word', async () => {
        on()
        const { host, characters } = await withCharacters(cast, inEnglish)
        await tapOn(host, 1, 1)
        expect(characters()).toEqual([
          '/api/works/w/en/book/characters?block=1&text=Ada%20lit%20the%20lamp.&earlier=1',
        ])
      })

      it('sends the words before a tap far into a block from a word’s start, 64 units at most', async () => {
        on()
        const { host, characters } = await withCharacters(cast, inEnglish)
        const last = RUN.lastIndexOf('burning')
        await tapOn(host, 2, last + 1)
        expect(characters()).toEqual([
          asksFor(
            'en',
            2,
            'burning.',
            1,
            `it burning${' and kept it burning'.repeat(2)} and kept it `,
          ),
        ])
      })

      it('cuts the text at 128 units without splitting a character outside the BMP', async () => {
        on()
        const { host, characters } = await withCharacters(cast, inEnglish)
        await tapOn(host, 4, 6)
        expect(characters()).toEqual([
          asksFor('en', 4, PAIR.slice(5, 5 + 127), 1, 'Then '),
        ])
      })

      it('asks with the selection bar’s text and the block it starts in, and no words before it', async () => {
        const { host, characters } = await withCharacters(cast, inEnglish)
        await lookUpFromBar(host, 3, 8, 16)
        expect(characters()).toEqual([
          '/api/works/w/en/book/characters?block=3&text=Ned%20Reed&earlier=1',
        ])
      })

      it('asks nothing of a book edition without character data', async () => {
        on()
        const { host, asked, characters } = await withCharacters(cast)
        await tapOn(host, 2, 4)
        expect(asked).toEqual(['ko:네드'])
        expect(characters()).toEqual([])
      })

      it('draws neither the cards nor the widened light of a look-up before it in a book edition without character data', async () => {
        on()
        const { host, characters } = await withCharacters(cast, inEnglish, {
          characters: () => Response.json({ ...naming(NED), length: 8 }),
        })
        await tapOn(host, 2, 6)
        expect(cardsDrawn()).toEqual(['Ned Reed'])
        expect(selectedText()).toBe('Ned Reed')
        press(' ')
        await land()
        expect(edition(host)).toBe('하나')
        await tapOn(host, 2, 4)
        expect(lookUpTitle()).toBe('네드')
        expect(cardsDrawn()).toEqual([])
        expect(selectedText()).toBe('네드')
        expect(characters()).toHaveLength(1)
      })

      it('asks once for a Japanese tap, after its longest word too', async () => {
        on()
        const { host, characters } = await withCharacters({
          ...japanese,
          editions: { ja: { ...japanese.editions.ja, characters: true } },
        })
        await tapOn(host, 1, 3)
        expect(lookUpTitle()).toBe('猫で')
        expect(characters()).toEqual([
          asksFor('ja', 1, '猫である。名前はまだ無い。', 1, '吾輩は'),
        ])
      })

      it('includes the earlier books by default and asks without them once the setting is off', async () => {
        expect(lookupModule.defaults.includeEarlierBooks).toBe(true)
        localStorage.setItem(
          'taiyaku.prefs.lookup',
          JSON.stringify({ on: true, includeEarlierBooks: false }),
        )
        const off = await withCharacters(cast, inEnglish)
        await tapOn(off.host, 2, 6)
        expect(off.characters()).toEqual([
          asksFor('en', 2, fromNed, 0, 'Then '),
        ])
        // A slice stored by a build without the setting.
        localStorage.setItem(
          'taiyaku.prefs.lookup',
          JSON.stringify({ on: true }),
        )
        const before = await withCharacters(cast, inEnglish)
        await tapOn(before.host, 2, 6)
        expect(before.characters()).toEqual([
          asksFor('en', 2, fromNed, 1, 'Then '),
        ])
      })

      it('asks without the earlier books on the next tap once the setting is turned off in the session', async () => {
        on()
        const { host, characters } = await withCharacters(cast, inEnglish)
        await tapOn(host, 2, 6)
        expect(characters()).toEqual([asksFor('en', 2, fromNed, 1, 'Then ')])
        const box = [...host.querySelectorAll('[aria-label="Look up"] label')]
          .find((label) => label.textContent === 'Include earlier books')
          ?.querySelector<HTMLInputElement>('input[type="checkbox"]')
        expect(box?.checked).toBe(true)
        act(() => box?.click())
        await land()
        // The open word's characters are asked again at once, so the
        // switch's change shows.
        expect(characters()).toEqual([
          asksFor('en', 2, fromNed, 1, 'Then '),
          asksFor('en', 2, fromNed, 0, 'Then '),
        ])
        expect(
          JSON.parse(localStorage.getItem('taiyaku.prefs.lookup') ?? '{}'),
        ).toMatchObject({ includeEarlierBooks: false })
        press('Escape')
        await tapOn(host, 2, 6)
        expect(characters()).toEqual([
          asksFor('en', 2, fromNed, 1, 'Then '),
          asksFor('en', 2, fromNed, 0, 'Then '),
          asksFor('en', 2, fromNed, 0, 'Then '),
        ])
      })

      it('offers Include earlier books only in an edition with character data', async () => {
        on()
        const { host } = await withCharacters(cast, inEnglish)
        const offered = () =>
          [...host.querySelectorAll('[aria-label="Look up"] label')].some(
            (label) => label.textContent === 'Include earlier books',
          )
        await tapOn(host, 2, 6)
        expect(offered()).toBe(true)
        press('Escape')
        press(' ')
        await land()
        expect(edition(host)).toBe('하나')
        await tapOn(host, 2, 4)
        expect(lookUpTitle()).toBe('네드')
        expect(offered()).toBe(false)
      })

      /** The cards the look-up draws, by their headings. */
      const cardsDrawn = () =>
        [...(panel()?.querySelectorAll('.book-lookup-character h3') ?? [])].map(
          (heading) => heading.textContent,
        )
      const entriesDrawn = () => [
        ...(panel()?.querySelectorAll('.book-lookup-entry') ?? []),
      ]
      /** The clock the hold's wait runs on, run by hand from here. */
      const stopClock = () =>
        vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      const elapse = async (ms: number) => {
        await act(async () => {
          vi.advanceTimersByTime(ms)
        })
      }

      it('holds the first draw until the characters are in', async () => {
        on()
        const characters = deferred<Response>()
        const { host } = await withCharacters(cast, inEnglish, {
          characters: () => characters.promise,
        })
        stopClock()
        await tapOn(host, 2, 6)
        await elapse(CARDS_WAIT_MS - 1)
        expect(entriesDrawn()).toEqual([])
        await flush(() => characters.resolve(Response.json(naming(NED))))
        await land()
        expect(cardsDrawn()).toEqual(['Ned Reed'])
        const [entry] = entriesDrawn()
        if (!entry) throw new Error('no entry drawn')
        const card = panel()?.querySelector('.book-lookup-character')
        expect(
          card &&
            card.compareDocumentPosition(entry) &
              Node.DOCUMENT_POSITION_FOLLOWING,
        ).toBeTruthy()
      })

      it('holds the first draw until the dictionary is in too when the characters come first', async () => {
        on()
        const dictionary = deferred<Response>()
        const { host } = await withCharacters(cast, inEnglish, {
          characters: () => Response.json(naming(NED)),
          dictionary: () => dictionary.promise,
        })
        stopClock()
        await tapOn(host, 2, 6)
        expect(cardsDrawn()).toEqual([])
        await flush(() => dictionary.resolve(Response.json([who])))
        await land()
        expect(cardsDrawn()).toEqual(['Ned Reed'])
        expect(entriesDrawn()).toHaveLength(1)
      })

      it('draws the dictionary when the characters miss the wait, and a late answer then moves nothing', async () => {
        on()
        const characters = deferred<Response>()
        const { host } = await withCharacters(cast, inEnglish, {
          characters: () => characters.promise,
        })
        stopClock()
        await tapOn(host, 2, 6)
        await elapse(CARDS_WAIT_MS - 1)
        expect(entriesDrawn()).toEqual([])
        await elapse(1)
        const [entry] = entriesDrawn()
        expect(entry).toBeDefined()
        await flush(() => characters.resolve(Response.json(naming(NED))))
        await land()
        expect(cardsDrawn()).toEqual([])
        expect(entriesDrawn()[0]).toBe(entry)
      })

      it('draws the dictionary alone when the characters fail, and logs the failure', async () => {
        on()
        const { host } = await withCharacters(cast, inEnglish, {
          characters: () => new Response('the store broke', { status: 500 }),
        })
        const warn = vi.spyOn(console, 'warn').mockImplementation(() => {})
        stopClock()
        await tapOn(host, 2, 6)
        expect(entriesDrawn()).toHaveLength(1)
        expect(cardsDrawn()).toEqual([])
        expect(document.body.textContent).not.toContain('the store broke')
        expect(warn).toHaveBeenCalledOnce()
        expect(String(warn.mock.calls[0]?.[1])).toContain('500 the store broke')
      })

      it('a later tap’s panel never draws an earlier tap’s cards', async () => {
        on()
        const ned = deferred<Response>()
        const { host } = await withCharacters(cast, inEnglish, {
          characters: (text) =>
            text.startsWith('Ned') ? ned.promise : Response.json(naming(MARA)),
        })
        stopClock()
        await tapOn(host, 2, 6)
        await tapOn(host, 5, 1)
        expect(cardsDrawn()).toEqual(['Mara Vell'])
        await flush(() => ned.resolve(Response.json(naming(NED))))
        await land()
        expect(cardsDrawn()).toEqual(['Mara Vell'])
      })

      it('a book without character data draws the dictionary at once', async () => {
        on()
        const { host } = await withCharacters(cast)
        stopClock()
        await tapOn(host, 2, 4)
        expect(entriesDrawn()).toHaveLength(1)
      })

      describe('the light and the marks while a card shows', () => {
        /** The characters route naming `cards` by a name `name.length` units long from `name.start`. */
        const answered = (
          cards: CharacterCard[],
          name: { start?: number; length?: number } = {},
        ) => Response.json({ ...naming(...cards), ...name })
        /**
         * `cast`, its Korean edition writing the name in block 3 in the
         * letters the card has it in, and holding character data where
         * `flagged`.
         */
        const lettered = (flagged: boolean) => ({
          ...cast,
          editions: {
            ...cast.editions,
            ko: {
              ...cast.editions.ko,
              characters: flagged,
              blocks: cast.editions.ko.blocks.map((block, i) =>
                i === 3 ? para('에이다는 Ned Reed 씨를 보았다.') : block,
              ),
            },
          },
        })
        const bySurname = (card: CharacterCard): CharacterCard => ({
          ...card,
          matched: { text: card.name.text, part: 'surname' },
        })

        /**
         * A browser's custom highlights, which jsdom has none of. `marked`
         * is what is set under a name, each range as its block and the words
         * it covers, `gone:` before one whose text is no longer drawn.
         */
        function highlights() {
          const marks = new Map<string, { ranges: Range[] }>()
          vi.stubGlobal('CSS', { highlights: marks })
          vi.stubGlobal(
            'Highlight',
            class {
              readonly ranges: Range[]
              constructor(...ranges: Range[]) {
                this.ranges = ranges
              }
            },
          )
          const marked = (name: string) =>
            (marks.get(name)?.ranges ?? []).map((range) => {
              const at = range.startContainer
              const block =
                at.parentElement?.closest<HTMLElement>('[data-block]')
              return `${at.isConnected ? '' : 'gone:'}${block?.dataset.block}:${range}`
            })
          return { marks, marked }
        }

        /**
         * The text 800 px tall and each block 500 px of it in turn, scrolled
         * `top` px down: at 0 the blocks within a screen of it are 0 to 3.
         * Answers what scrolls it, as a browser would.
         */
        function laidOut(host: HTMLElement) {
          let top = 0
          const box = (y: number, height: number, width: number) =>
            ({
              left: 0,
              right: width,
              width,
              top: y,
              bottom: y + height,
              height,
            }) as DOMRect
          vi.spyOn(
            Element.prototype,
            'getBoundingClientRect',
          ).mockImplementation(function (this: Element) {
            if (this.classList.contains('book-text')) return box(0, 800, 600)
            const block = (this as HTMLElement).dataset?.block
            if (block !== undefined) {
              return box(Number(block) * 500 - top, 500, 600)
            }
            // A figure takes no room, at the top of the block it is set before.
            const next = (this.nextElementSibling as HTMLElement | null)
              ?.dataset?.block
            return next === undefined
              ? box(0, 0, 0)
              : box(Number(next) * 500 - top, 0, 600)
          })
          return (to: number) => {
            top = to
            act(() => {
              host
                .querySelector('.book-text')
                ?.dispatchEvent(new Event('scroll'))
            })
          }
        }

        /** The frames asked for and not yet drawn, run when a test says. */
        function frames() {
          const waiting = new Map<number, FrameRequestCallback>()
          let asked = 0
          vi.spyOn(window, 'requestAnimationFrame').mockImplementation(
            (run) => {
              waiting.set(++asked, run)
              return asked
            },
          )
          vi.spyOn(window, 'cancelAnimationFrame').mockImplementation((id) => {
            waiting.delete(id)
          })
          return {
            asked: () => asked,
            run: () =>
              act(() => {
                const due = [...waiting.values()]
                waiting.clear()
                for (const draw of due) draw(0)
              }),
          }
        }

        it('lights the word tapped until the cards say how far the name runs, then the whole name', async () => {
          on()
          const { marked } = highlights()
          const characters = deferred<Response>()
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => characters.promise,
          })
          stopClock()
          await tapOn(host, 2, 6)
          expect(selectedText()).toBe('Ned')
          expect(marked('book-lookup-word')).toEqual(['2:Ned'])
          await flush(() => characters.resolve(answered([NED], { length: 8 })))
          await land()
          expect(selectedText()).toBe('Ned Reed')
          expect(marked('book-lookup-word')).toEqual(['2:Ned Reed'])
        })

        it('lights back over the words before the tap where the name begins there', async () => {
          on()
          const { marked } = highlights()
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => answered([NED], { start: -4, length: 8 }),
          })
          await tapOn(host, 3, 13)
          expect(lookUpTitle()).toBe('Reed')
          expect(selectedText()).toBe('Ned Reed')
          expect(marked('book-lookup-word')).toEqual(['3:Ned Reed'])
        })

        it('lights a name that begins past a stutter with the word tapped, all of both', async () => {
          on()
          const { marked } = highlights()
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => answered([NED], { start: 4, length: 8 }),
          })
          await tapOn(host, 6, 5)
          expect(lookUpTitle()).toBe('N-N-Ned')
          expect(selectedText()).toBe('N-N-Ned Reed')
          expect(marked('book-lookup-word')).toEqual(['6:N-N-Ned Reed'])
        })

        it('never lights less than the word tapped, nor from before its block', async () => {
          on()
          const names = [{ length: 2 }, { start: -99, length: 8 }]
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => answered([NED], names.shift()),
          })
          await tapOn(host, 2, 6)
          expect(selectedText()).toBe('Ned')
          press('Escape')
          await tapOn(host, 2, 6)
          expect(selectedText()).toBe('Then Ned')
        })

        it('lights the word alone where the answer names no one, or comes after the wait', async () => {
          on()
          const late = deferred<Response>()
          const answers = [answered([], { length: 8 }), late.promise]
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => answers.shift() as Response | Promise<Response>,
          })
          await tapOn(host, 2, 6)
          expect(selectedText()).toBe('Ned')
          press('Escape')
          stopClock()
          await tapOn(host, 2, 6)
          await elapse(CARDS_WAIT_MS)
          await flush(() => late.resolve(answered([NED], { length: 8 })))
          await land()
          expect(entriesDrawn()).toHaveLength(1)
          expect(selectedText()).toBe('Ned')
        })

        it('keeps the name marked as a highlight of its own while the look-up is open, whatever is selected, and lets it go as it closes', async () => {
          on()
          const { marks, marked } = highlights()
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => answered([NED], { length: 8 }),
          })
          await tapOn(host, 2, 6)
          select(host, 1, 0, 3)
          await land()
          expect(marked('book-lookup-word')).toEqual(['2:Ned Reed'])
          expect(selectedText()).toBe('Ada')
          press('Escape')
          expect(panel()).toBeNull()
          expect(marks.has('book-lookup-word')).toBe(false)
        })

        it('lights nothing when the dictionary answers a hold after the look-up has closed', async () => {
          on()
          const { marks } = highlights()
          const dictionary = deferred<Response>()
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => answered([NED], { length: 8 }),
            dictionary: () => dictionary.promise,
          })
          stopClock()
          await tapOn(host, 2, 6)
          expect(selectedText()).toBe('Ned')
          press('Escape')
          expect(panel()).toBeNull()
          await flush(() => dictionary.resolve(Response.json([who])))
          await land()
          expect(selectedText()).toBe('')
          expect(marks.has('book-lookup-word')).toBe(false)
        })

        it('marks the other places near the screen that name the card’s character, and not the name lit', async () => {
          on()
          const { marked } = highlights()
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => answered([NED], { length: 8 }),
          })
          laidOut(host)
          await tapOn(host, 2, 6)
          expect(cardsDrawn()).toEqual(['Ned Reed'])
          expect(marked('book-mention')).toEqual(['3:Ned Reed'])
        })

        it('passes over a figure set between two blocks near the screen', async () => {
          on()
          const { marked } = highlights()
          const figured = {
            ...cast,
            editions: {
              ...cast.editions,
              en: {
                ...cast.editions.en,
                figures: [{ before: 3, image: 1, alt: 'a lamp' }],
              },
            },
          }
          const { host } = await withCharacters(figured, inEnglish, {
            characters: () => answered([NED], { length: 8 }),
          })
          laidOut(host)
          await tapOn(host, 2, 6)
          expect(
            host.querySelector('.book-text > .book-flow > [data-block="2"]')
              ?.nextElementSibling?.tagName,
          ).toBe('FIGURE')
          expect(marked('book-mention')).toEqual(['3:Ned Reed'])
        })

        it('marks what of a name the light on the word leaves', async () => {
          on()
          const { marked } = highlights()
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => answered([NED]),
          })
          laidOut(host)
          await tapOn(host, 3, 13)
          expect(marked('book-lookup-word')).toEqual(['3:Reed'])
          expect(marked('book-mention')).toEqual(['2:Ned Reed', '3:Ned'])
        })

        it('marks the mentions for a look-up from the selection bar, which lights no word of its own', async () => {
          const { marks, marked } = highlights()
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => answered([NED]),
          })
          laidOut(host)
          await lookUpFromBar(host, 3, 8, 16)
          expect(cardsDrawn()).toEqual(['Ned Reed'])
          expect(marked('book-mention')).toEqual(['2:Ned Reed', '3:Ned Reed'])
          expect(marks.has('book-lookup-word')).toBe(false)
        })

        it('marks nothing in an edition swapped to after a look-up from the selection bar, though that edition’s own look-up marks the name there', async () => {
          const { marks, marked } = highlights()
          const { host } = await withCharacters(lettered(true), inEnglish, {
            characters: () => answered([NED]),
          })
          laidOut(host)
          await lookUpFromBar(host, 3, 8, 16)
          expect(marked('book-mention')).toEqual(['2:Ned Reed', '3:Ned Reed'])
          press(' ')
          await land()
          expect([...marks.keys()]).toEqual([])
          await lookUpFromBar(host, 3, 5, 13)
          expect(lookUpTitle()).toBe('Ned Reed')
          expect(marked('book-mention')).toEqual(['3:Ned Reed'])
        })

        it('marks again as a scroll brings another block near, once a frame, and not for a scroll that brings none', async () => {
          on()
          const { marks, marked } = highlights()
          const frame = frames()
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => answered([NED], { length: 8 }),
          })
          const scroll = laidOut(host)
          await tapOn(host, 2, 6)
          const first = marks.get('book-mention')
          expect(marked('book-mention')).toEqual(['3:Ned Reed'])
          const before = frame.asked()
          scroll(20)
          scroll(50)
          expect(frame.asked()).toBe(before + 1)
          frame.run()
          expect(marks.get('book-mention')).toBe(first)
          scroll(500)
          expect(marked('book-mention')).toEqual(['3:Ned Reed'])
          frame.run()
          expect(marked('book-mention')).toEqual(['3:Ned Reed', '4:Ned Reed'])
        })

        it('clears the marks as the look-up closes, and a frame still waiting marks nothing', async () => {
          on()
          const { marks, marked } = highlights()
          const frame = frames()
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => answered([NED], { length: 8 }),
          })
          const scroll = laidOut(host)
          await tapOn(host, 2, 6)
          expect(marked('book-mention')).toEqual(['3:Ned Reed'])
          scroll(500)
          press('Escape')
          expect(marks.has('book-mention')).toBe(false)
          frame.run()
          expect(marks.has('book-mention')).toBe(false)
        })

        it('clears the marks on a new tap that names no one, and moves the word’s own mark', async () => {
          on()
          const { marks, marked } = highlights()
          const { host } = await withCharacters(cast, inEnglish, {
            characters: (text) =>
              text.startsWith('Ned')
                ? answered([NED], { length: 8 })
                : answered([]),
          })
          laidOut(host)
          await tapOn(host, 2, 6)
          expect(marked('book-mention')).toEqual(['3:Ned Reed'])
          await tapOn(host, 1, 1)
          expect(lookUpTitle()).toBe('Ada')
          expect(marks.has('book-mention')).toBe(false)
          expect(marked('book-lookup-word')).toEqual(['1:Ada'])
        })

        it('marks nothing where a tap on a surname names several', async () => {
          on()
          const { marks } = highlights()
          const { host } = await withCharacters(cast, inEnglish, {
            characters: () => answered([bySurname(NED), bySurname(ADA)]),
          })
          laidOut(host)
          await tapOn(host, 3, 13)
          expect(cardsDrawn()).toEqual(['Ned Reed', 'Ada Reed'])
          expect(marks.has('book-mention')).toBe(false)
        })

        it('marks nothing in an edition swapped to, and marks the text drawn anew on the way back', async () => {
          on()
          const { marks, marked } = highlights()
          const { host } = await withCharacters(lettered(false), inEnglish, {
            characters: () => answered([NED], { length: 8 }),
          })
          laidOut(host)
          await tapOn(host, 2, 6)
          expect(marked('book-mention')).toEqual(['3:Ned Reed'])
          press(' ')
          await land()
          expect(edition(host)).toBe('하나')
          expect(
            host.querySelector('[data-block="3"] [data-text]')?.textContent,
          ).toContain('Ned Reed')
          expect([...marks.keys()]).toEqual([])
          press(' ')
          await land()
          expect(edition(host)).toBe('One')
          expect(marked('book-mention')).toEqual(['3:Ned Reed'])
          expect(marked('book-lookup-word')).toEqual(['2:Ned Reed'])
        })
      })
    })
  })

  it('hands over every highlight as cards for Anki from the notes list', async () => {
    const made: Blob[] = []
    vi.stubGlobal('URL', {
      ...URL,
      createObjectURL: (blob: Blob) => {
        made.push(blob)
        return 'blob:words'
      },
      revokeObjectURL: vi.fn(),
    })
    const click = vi
      .spyOn(HTMLAnchorElement.prototype, 'click')
      .mockImplementation(() => {})
    const { host } = await opened(undefined, sentenced, [
      note({ id: 'w', slot: 1, text: { start: 0, end: 3 }, body: 'who' }),
    ])
    press('a')
    const exporting = [
      ...host.querySelectorAll('[aria-label="Notes"] button'),
    ].find((b) => b.textContent === 'Export words') as HTMLElement
    act(() => exporting.click())
    expect(click).toHaveBeenCalledTimes(1)
    expect(await made[0]?.text()).toBe('Who,who<br><i>Who asked.</i>')
  })

  it('writes no note before the notes have been read, which a write would overwrite', async () => {
    const { fetch } = server()
    const answer = fetch.getMockImplementation()
    fetch.mockImplementation((url: string, init?: RequestInit) =>
      url === '/api/works/w/notes'
        ? new Promise<Response>(() => {})
        : (answer?.(url, init) as Promise<Response>),
    )
    vi.stubGlobal('fetch', fetch)
    Element.prototype.scrollIntoView = vi.fn()
    const host = mount(<BookReader work="w" onLeave={vi.fn()} />)
    await land()
    press('n')
    await saved()
    expect(fetch.mock.calls.some(([, init]) => init?.method === 'PUT')).toBe(
      false,
    )
    expect(host.querySelector('.book-notice')).toBeNull()
    expect(host.querySelector('.book-note-mark')).toBeNull()
    select(host, 1, 1, 6)
    touch(host, { travel: 40 })
    expect(host.querySelector('[role="toolbar"]')).toBeNull()
  })

  it('says why a write of the notes was refused, and keeps them', async () => {
    const { fetch } = server()
    const answer = fetch.getMockImplementation()
    fetch.mockImplementation(async (url: string, init?: RequestInit) =>
      url === '/api/works/w/notes' && init?.method === 'PUT'
        ? new Response('no room', { status: 507 })
        : (answer?.(url, init) as Promise<Response>),
    )
    vi.stubGlobal('fetch', fetch)
    Element.prototype.scrollIntoView = vi.fn()
    const host = mount(<BookReader work="w" onLeave={vi.fn()} />)
    await land()
    press('n')
    await saved()
    expect(host.querySelector('.book-notice')?.textContent).toContain('no room')
    expect(host.querySelectorAll('.book-note-mark')).toHaveLength(1)
  })

  it('says when the notes could not be read', async () => {
    const { fetch } = server()
    const answer = fetch.getMockImplementation()
    fetch.mockImplementation(async (url: string, init?: RequestInit) =>
      url === '/api/works/w/notes'
        ? new Response('down', { status: 500 })
        : (answer?.(url, init) as Promise<Response>),
    )
    vi.stubGlobal('fetch', fetch)
    Element.prototype.scrollIntoView = vi.fn()
    const host = mount(<BookReader work="w" onLeave={vi.fn()} />)
    await land()
    expect(host.querySelector('.book-notice')?.textContent).toContain(
      'could not be read',
    )
  })

  describe('the Notes panel while the notes are read', () => {
    /** The reader with its Notes panel open, and the notes read held until `answer`. */
    async function openedEarly() {
      const { fetch } = server()
      const held = deferred<Response>()
      vi.stubGlobal('fetch', (url: string, init?: RequestInit) =>
        url === '/api/works/w/notes' ? held.promise : fetch(url, init),
      )
      Element.prototype.scrollIntoView = vi.fn()
      const host = mount(<BookReader work="w" onLeave={vi.fn()} />)
      await land()
      press('a')
      const panel = () =>
        host.querySelector('[role="dialog"][aria-label="Notes"]')
      const answer = async (res: Response) => {
        await flush(() => held.resolve(res))
        await land()
      }
      return { host, panel, answer }
    }

    const read = (notes: Note[]) =>
      Response.json({ work: 'w', notes }, { headers: { etag: '"n0"' } })

    it('says they are loading until the read answers, then that there are none', async () => {
      const { panel, answer } = await openedEarly()
      expect(panel()?.textContent).toContain('Loading notes…')
      expect(panel()?.textContent).not.toContain('No notes yet')
      await answer(read([]))
      expect(panel()?.textContent).toContain('No notes yet')
      expect(panel()?.textContent).not.toContain('Loading notes')
    })

    it('says they are loading until the read answers, then lists them', async () => {
      const { panel, answer } = await openedEarly()
      expect(panel()?.textContent).toContain('Loading notes…')
      expect(panel()?.textContent).not.toContain('No notes yet')
      await answer(
        read([note({ id: 'p', edition: 'en', slot: 2, body: 'end' })]),
      )
      const rows = [...(panel()?.querySelectorAll('li button') ?? [])]
      expect(rows.map((row) => row.textContent)).toEqual(['Nobody.end'])
      expect(panel()?.textContent).not.toContain('Loading notes')
    })

    it('says they could not be read once the read fails, and the notice bar why', async () => {
      const { host, panel, answer } = await openedEarly()
      await answer(new Response('down', { status: 500 }))
      expect(panel()?.textContent).toContain(
        'These notes could not be read. Reload the page to try again.',
      )
      expect(panel()?.textContent).not.toContain('Loading notes')
      expect(panel()?.textContent).not.toContain('No notes yet')
      expect(host.querySelector('.book-notice')?.textContent).toContain(
        'could not be read',
      )
    })
  })

  it('offers nothing for a selection that holds none of its first paragraph’s words', async () => {
    const { host } = await opened()
    const from = host.querySelector(
      '[data-block="1"] [data-sentence]',
    )?.firstChild
    const to = host.querySelector(
      '[data-block="2"] [data-sentence]',
    )?.firstChild
    const range = document.createRange()
    range.setStart(from as Node, (from?.textContent ?? '').length)
    range.setEnd(to as Node, 3)
    window.getSelection()?.removeAllRanges()
    window.getSelection()?.addRange(range)
    touch(host, { travel: 40 })
    expect(host.querySelector('[role="toolbar"]')).toBeNull()
  })

  it('keeps a reader’s notes on top of another device’s, and shows both', async () => {
    const { fetch, written } = server()
    let refused = false
    const answer = fetch.getMockImplementation()
    fetch.mockImplementation(async (url: string, init?: RequestInit) => {
      if (url === '/api/works/w/notes' && init?.method === 'PUT' && !refused) {
        refused = true
        return new Response('these notes changed since you read them', {
          status: 412,
        })
      }
      if (url === '/api/works/w/notes' && !init?.method && refused) {
        return Response.json(
          { work: 'w', notes: [note({ id: 'elsewhere', slot: 2 })] },
          { headers: { etag: '"n9"' } },
        )
      }
      return answer?.(url, init) as Promise<Response>
    })
    vi.stubGlobal('fetch', fetch)
    Element.prototype.scrollIntoView = vi.fn()
    const host = mount(<BookReader work="w" onLeave={vi.fn()} />)
    await land()
    press('n')
    await saved()
    expect(written.at(-1)?.notes.map((n) => n.id)).toContain('elsewhere')
    expect(host.querySelectorAll('.book-note-mark')).toHaveLength(2)
    expect(host.querySelector('.book-notice')?.textContent).toContain(
      'kept on top',
    )
  })

  it('opens a note on a slow double tap on its highlight, leaving the bars down', async () => {
    const { host } = await opened(undefined, book, [highlightOn('en', 1, 0, 3)])
    const on = host.querySelector('mark')
    touch(host, { on, at: 40_000 })
    touch(host, { on, at: 40_250 })
    expect(
      host.querySelector('[role="dialog"][aria-label="Note"]'),
    ).not.toBeNull()
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })

  it('keeps the words typed when the note is closed from its button', async () => {
    const { host, written } = await opened()
    press('n')
    const dialog = host.querySelector('[role="dialog"][aria-label="Note"]')
    const box = dialog?.querySelector('textarea') as HTMLTextAreaElement
    await typeInto(box, 'kept')
    const close = [...(dialog?.querySelectorAll('button') ?? [])].find(
      (b) => b.textContent === 'Close',
    )
    act(() => close?.click())
    await saved()
    expect(written.at(-1)?.notes[0].body).toBe('kept')
  })

  it('reads out how long has been read, and after a minute how long the chapter will take', async () => {
    saveBookLayout()
    vi.useFakeTimers({ toFake: ['Date'] })
    vi.setSystemTime(new Date('2026-11-15T10:00:00Z'))
    const { host } = await opened()
    press('Tab')
    expect(readout(host)).toBe(
      '0% · <1m read · CHAPTER ONE · 0% of the chapter',
    )
    vi.setSystemTime(new Date('2026-11-15T10:02:00Z'))
    scrolledPast(1)
    act(() => {
      host.querySelector('.book-text')?.dispatchEvent(new Event('scroll'))
    })
    // 11 characters read in two minutes, and 23 left in the chapter.
    expect(readout(host)).toBe(
      '19% · 2m read · ~4m left in the chapter · CHAPTER ONE · 32% of the chapter',
    )
    vi.useRealTimers()
  })

  it('starts the pace afresh on swapping to another edition', async () => {
    saveBookLayout()
    vi.useFakeTimers({ toFake: ['Date'] })
    vi.setSystemTime(new Date('2026-11-15T10:00:00Z'))
    const { host } = await opened()
    press('Tab')
    vi.setSystemTime(new Date('2026-11-15T10:02:00Z'))
    scrolledPast(1)
    act(() => {
      host.querySelector('.book-text')?.dispatchEvent(new Event('scroll'))
    })
    expect(readout(host)).toContain('left in the chapter')
    press(' ')
    // The other edition's text runs at its own rate, so the one read so far
    // says nothing of it.
    expect(readout(host)).not.toContain('left in the chapter')
    vi.useRealTimers()
  })

  /** A book whose second block is `length` characters, its chapter going on after it. */
  const holding = (length: number) => ({
    ...book,
    editions: {
      ...book.editions,
      en: {
        ...book.editions.en,
        blocks: [
          { text: 'CHAPTER ONE', heading: true, sentences: [[0, 11]] },
          {
            text: 'x'.repeat(length),
            heading: false,
            sentences: [[0, length]],
          },
          { text: 'Nobody.', heading: false, sentences: [[0, 7]] },
          { text: 'Somebody.', heading: false, sentences: [[0, 9]] },
        ],
      },
    },
  })

  // The heading's 11 characters and the block's.
  it.each([
    ['counts a scroll of 3,000 characters as reading', 2989, true],
    [
      'does not count a scroll of more as reading, as a drag past chapters is not',
      2990,
      false,
    ],
  ])('%s', async (_, length, counted) => {
    saveBookLayout()
    vi.useFakeTimers({ toFake: ['Date'] })
    vi.setSystemTime(new Date('2026-11-15T10:00:00Z'))
    const { host } = await opened(undefined, holding(length))
    press('Tab')
    vi.setSystemTime(new Date('2026-11-15T10:02:00Z'))
    scrolledPast(2)
    act(() => {
      host.querySelector('.book-text')?.dispatchEvent(new Event('scroll'))
    })
    expect(readout(host)).toMatch(/^\d+% · 2m read · /)
    expect(readout(host)?.includes('left in the chapter')).toBe(counted)
    vi.useRealTimers()
  })

  it('counts what is read once as reading, where two scrolls are heard before the reader is drawn', async () => {
    saveBookLayout()
    vi.useFakeTimers({ toFake: ['Date'] })
    vi.setSystemTime(new Date('2026-11-15T10:00:00Z'))
    const { host } = await opened()
    press('Tab')
    vi.setSystemTime(new Date('2026-11-15T10:02:00Z'))
    scrolledPast(1)
    const text = host.querySelector('.book-text')
    act(() => {
      text?.dispatchEvent(new Event('scroll'))
      text?.dispatchEvent(new Event('scroll'))
    })
    // 11 characters read in two minutes, and 23 left in the chapter.
    expect(readout(host)).toContain('~4m left in the chapter')
    vi.useRealTimers()
  })

  it('counts a page turned as reading however much it holds, and no jump in pages', async () => {
    paged()
    const page = paging([0, 0, 1, 2])
    vi.useFakeTimers({ toFake: ['Date'] })
    vi.setSystemTime(new Date('2026-11-15T10:00:00Z'))
    const { host } = await opened(undefined, holding(4000))
    const text = host.querySelector('.book-text') as HTMLElement
    press('Tab')
    vi.setSystemTime(new Date('2026-11-15T10:02:00Z'))
    // The browser's own move of the text, as when it finds a word.
    act(() => text.scrollTo({ left: 600 }))
    expect(page()).toBe(1)
    expect(readout(host)).not.toContain('left in the chapter')

    press('PageUp')
    expect(page()).toBe(0)
    expect(readout(host)).not.toContain('left in the chapter')
    press('PageDown')
    expect(page()).toBe(1)
    expect(readout(host)).toContain('left in the chapter')
    vi.useRealTimers()
  })

  it('goes where the progress line is pressed and dragged to', async () => {
    const { host } = await opened()
    touch(host, { x: 300 })
    const slider = host.querySelector<HTMLElement>('[role="slider"]')
    const line = slider?.querySelector<HTMLElement>('.reader-progress')
    if (!slider || !line) throw new Error('no progress line')
    line.getBoundingClientRect = () =>
      ({ left: 100, width: 200, top: 0, bottom: 4 }) as DOMRect
    let captured = false
    slider.setPointerCapture = () => {
      captured = true
    }
    slider.hasPointerCapture = () => captured
    act(() => {
      slider.dispatchEvent(
        new PointerEvent('pointerdown', { clientX: 200, bubbles: true }),
      )
    })
    // Half way through the 57 characters is in block 2.
    expect(scrolledTo().at(-1)).toBe('2')
    act(() => {
      slider.dispatchEvent(
        new PointerEvent('pointermove', { clientX: 300, bubbles: true }),
      )
    })
    expect(scrolledTo().at(-1)).toBe('5')
    captured = false
    act(() => {
      slider.dispatchEvent(
        new PointerEvent('pointermove', { clientX: 100, bubbles: true }),
      )
    })
    expect(scrolledTo().at(-1)).toBe('5')
  })

  it('moves along the progress line on its keys, which turn no page', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened()
    touch(host, { x: 300 })
    const slider = host.querySelector<HTMLElement>('[role="slider"]')
    const key = (key: string) => {
      const event = new KeyboardEvent('keydown', {
        key,
        bubbles: true,
        cancelable: true,
      })
      act(() => {
        slider?.dispatchEvent(event)
      })
      return event
    }
    expect(key('End').defaultPrevented).toBe(true)
    expect(page()).toBe(2)
    key('Home')
    expect(page()).toBe(0)
    key('ArrowRight')
    expect(page()).toBe(0)
    expect(key('x').defaultPrevented).toBe(false)
  })

  it('moves a tenth of the book on the progress line’s Page Down, and a hundredth on its arrow', async () => {
    const long = {
      ...book,
      editions: {
        ...book.editions,
        en: {
          ...book.editions.en,
          blocks: [
            { text: 'CHAPTER ONE', heading: true, sentences: [[0, 11]] },
            { text: 'x'.repeat(100), heading: false, sentences: [[0, 100]] },
          ],
        },
      },
    }
    const { host } = await opened(undefined, long)
    press('Tab')
    const slider = host.querySelector<HTMLElement>('[role="slider"]')
    const key = (key: string) =>
      act(() => {
        slider?.dispatchEvent(
          new KeyboardEvent('keydown', {
            key,
            bubbles: true,
            cancelable: true,
          }),
        )
      })
    const at = () => Number(slider?.getAttribute('aria-valuenow'))
    key('ArrowRight')
    expect(scrolledTo().at(-1)).toBe('0')
    key('Home')
    key('PageDown')
    expect(scrolledTo().at(-1)).toBe('1')
    const tenth = at()
    key('Home')
    // Each press inside the heading leaves the reader at its start, and the
    // next goes on from where the last asked, not from the heading again.
    for (let i = 0; i < 10; i++) key('ArrowRight')
    expect(at()).toBeGreaterThanOrEqual(tenth)
  })

  it('starts the progress line’s steps afresh in another edition, and once it has lost focus', async () => {
    const long = {
      ...book,
      editions: {
        ...book.editions,
        en: {
          ...book.editions.en,
          blocks: [
            { text: 'CHAPTER ONE', heading: true, sentences: [[0, 11]] },
            { text: 'x'.repeat(100), heading: false, sentences: [[0, 100]] },
          ],
        },
      },
    }
    const { host } = await opened(undefined, long)
    scrolledPast(0)
    press('Tab')
    const slider = host.querySelector<HTMLElement>('[role="slider"]')
    const presses = (n: number) => {
      for (let i = 0; i < n; i++) {
        act(() => {
          slider?.dispatchEvent(
            new KeyboardEvent('keydown', {
              key: 'ArrowRight',
              bubbles: true,
              cancelable: true,
            }),
          )
        })
      }
    }
    const at = () => slider?.getAttribute('aria-valuenow')
    // Three hundredths into English's heading, a tenth of the book.
    presses(3)
    expect(at()).toBe('0')
    press(' ')
    // Korean's heading is a ninth of its 18 characters: nine hundredths in
    // stay in it, where twelve would not.
    presses(9)
    expect(at()).toBe('0')
    act(() => {
      slider?.dispatchEvent(new FocusEvent('focusout', { bubbles: true }))
    })
    presses(3)
    expect(at()).toBe('0')
  })

  it('never takes the reader back on the progress line’s forward arrow, from a later page of a paragraph', async () => {
    paged()
    // The long paragraph runs from page 0 to page 2.
    const page = paging([0, [0, 2]])
    const long = {
      ...book,
      editions: {
        ...book.editions,
        en: {
          ...book.editions.en,
          blocks: [
            { text: 'CHAPTER ONE', heading: true, sentences: [[0, 11]] },
            { text: 'x'.repeat(100), heading: false, sentences: [[0, 100]] },
          ],
        },
      },
    }
    const { host } = await opened(undefined, long)
    touch(host, { x: 300 })
    press('ArrowRight')
    press('ArrowRight')
    expect(page()).toBe(2)
    const slider = host.querySelector<HTMLElement>('[role="slider"]')
    act(() => {
      slider?.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'ArrowRight',
          bubbles: true,
          cancelable: true,
        }),
      )
    })
    expect(page()).toBe(2)
  })

  it('never takes the reader back on the progress line’s forward steps, compared, from a later page of a row', async () => {
    paged('compare')
    // Read in Korean, the row of its blocks 1 and 2 runs from page 0 to 2.
    const page = paging([0, [0, 2], 2, 2, 2])
    const { host } = await opened({ edition: 'ko', slot: 0 })
    touch(host, { x: 300 })
    press('ArrowRight')
    press('ArrowRight')
    expect(page()).toBe(2)
    const slider = host.querySelector<HTMLElement>('[role="slider"]')
    // Three tenths on, the third lands on Korean block 2, inside the row.
    for (let i = 0; i < 3; i++) {
      act(() => {
        slider?.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'PageDown',
            bubbles: true,
            cancelable: true,
          }),
        )
      })
      expect(page()).toBe(2)
    }
  })

  it('takes the reader on, compared, on a progress line step that lands past the row at the top', async () => {
    paged('compare')
    // Read in Korean, the row of its blocks 1 and 2 runs from page 0 to 2,
    // and the row of its block 3 is on page 3.
    const page = paging([0, [0, 2], 2, 3, 3])
    const { host } = await opened({ edition: 'ko', slot: 0 })
    touch(host, { x: 300 })
    press('ArrowRight')
    press('ArrowRight')
    expect(page()).toBe(2)
    const slider = host.querySelector<HTMLElement>('[role="slider"]')
    const step = () =>
      act(() => {
        slider?.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'PageDown',
            bubbles: true,
            cancelable: true,
          }),
        )
      })
    // Six tenths on is still Korean block 2, inside the row; seven is its
    // block 3.
    for (let i = 0; i < 6; i++) {
      step()
      expect(page()).toBe(2)
    }
    step()
    expect(page()).toBe(3)
  })

  it('takes the reader back on the progress line’s back arrow, from a later page of a paragraph, to the block before', async () => {
    paged()
    // The long paragraph runs from page 0 to page 2.
    const page = paging([0, [0, 2]])
    const { host } = await opened(undefined, headed)
    touch(host, { x: 300 })
    press('ArrowRight')
    press('ArrowRight')
    expect(page()).toBe(2)
    act(() => {
      host.querySelector('[role="slider"]')?.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'ArrowLeft',
          bubbles: true,
          cancelable: true,
        }),
      )
    })
    expect(page()).toBe(0)
  })

  it('starts the progress line’s steps afresh after a press on the line', async () => {
    const { host } = await opened(undefined, headed)
    // The line a hundred pixels long, and every block on the screen.
    vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(
      () => ({ top: 0, bottom: 100, left: 0, width: 100 }) as DOMRect,
    )
    press('Tab')
    const slider = host.querySelector<HTMLElement>('[role="slider"]')
    const at = () => slider?.getAttribute('aria-valuenow')
    const presses = (n: number) => {
      for (let i = 0; i < n; i++) {
        act(() => {
          slider?.dispatchEvent(
            new KeyboardEvent('keydown', {
              key: 'ArrowRight',
              bubbles: true,
              cancelable: true,
            }),
          )
        })
      }
    }
    // Nine hundredths into the heading, which runs to 11 of 111 characters.
    presses(9)
    expect(at()).toBe('0')
    // A press five hundredths along, in the heading too.
    act(() => {
      slider?.dispatchEvent(
        new PointerEvent('pointerdown', { clientX: 5, bubbles: true }),
      )
    })
    expect(at()).toBe('0')
    // Gone on from the press, not from the nine hundredths asked before it.
    presses(1)
    expect(at()).toBe('0')
  })

  it('starts the progress line’s steps afresh once the reader has moved by other means', async () => {
    const longer = {
      ...headed,
      editions: {
        ...headed.editions,
        en: {
          ...headed.editions.en,
          blocks: [
            ...headed.editions.en.blocks,
            { text: 'y'.repeat(100), heading: false, sentences: [[0, 100]] },
          ],
        },
      },
    }
    const { host } = await opened(undefined, longer)
    const scrolled = (first: number) => {
      scrolledPast(first)
      act(() => {
        host.querySelector('.book-text')?.dispatchEvent(new Event('scroll'))
      })
    }
    scrolled(1)
    press('Tab')
    const slider = host.querySelector<HTMLElement>('[role="slider"]')
    const at = () => slider?.getAttribute('aria-valuenow')
    const presses = (n: number) => {
      for (let i = 0; i < n; i++) {
        act(() => {
          slider?.dispatchEvent(
            new KeyboardEvent('keydown', {
              key: 'ArrowRight',
              bubbles: true,
              cancelable: true,
            }),
          )
        })
      }
    }
    // The paragraph after the heading runs from 11 to 111 of 211 characters:
    // five hundredths on stay in it.
    expect(at()).toBe('5')
    presses(5)
    expect(at()).toBe('5')
    // Scrolled back to the heading, a hundredth on is in the heading.
    scrolled(0)
    expect(at()).toBe('0')
    presses(1)
    expect(at()).toBe('0')
  })

  it.each([
    {
      outcome: 'successful matching pin',
      work: 'w',
      status: 204,
      discarded: true,
    },
    {
      outcome: 'successful unrelated pin',
      work: 'other',
      status: 204,
      discarded: false,
    },
    { outcome: 'pin conflict', work: 'w', status: 409, discarded: false },
  ])(
    '$outcome preserves the pin refresh and preload rules',
    async ({ work, status, discarded }) => {
      saveBookLayout({ mode: 'compare' })
      const { host, pinned, fetch } = await opened(undefined, book, [], true)
      const response = deferred<Response>()
      let signal: AbortSignal | null | undefined
      vi.stubGlobal('fetch', async (url: string, init?: RequestInit) => {
        if (url === `/api/works/${work}/book`) {
          if (init?.priority === 'low') {
            signal = init.signal
            return response.promise
          }
          if (new Headers(init?.headers).get('if-none-match') === '"book"')
            return new Response(null, {
              status: 304,
              headers: { etag: '"book"' },
            })
        }
        if (url === '/api/works/w/book/pins' && status === 409) {
          pinned.push(JSON.parse(String(init?.body)))
          return new Response('conflict', { status })
        }
        return fetch(url, init)
      })
      preloadBook(work)
      press('c')
      const banner = () => host.querySelector('.book-pinning')?.textContent
      expect(banner()).toContain('Pick a paragraph on the left')
      touch(host, { on: host.querySelector('[data-pick="left:1"]') })
      expect(banner()).toContain('Now pick its match on the right')
      touch(host, { on: host.querySelector('[data-pick="right:2"]') })
      await land()
      expect(pinned).toEqual([
        { edition: 'ko', hub: 'en', hub_block: 1, block: 2 },
      ])
      expect(banner()).toBeUndefined()
      expect(
        fetch.mock.calls.filter(
          ([url, init]) => url === '/api/works/w/book' && !init,
        ),
      ).toHaveLength(status === 204 ? 2 : 1)
      if (status === 409)
        expect(host.textContent).toContain('The pin was not kept')
      const abortedBeforeAnswer = signal?.aborted
      await flush(() =>
        response.resolve(Response.json(book, { headers: { etag: '"book"' } })),
      )
      const retained = takeBookPreload(work, () => true)
      if (discarded) expect(retained).toBeUndefined()
      else expect(await retained).toBeInstanceOf(Blob)
      expect(abortedBeforeAnswer).toBe(discarded)
    },
  )

  it('leaves the mousedown of a tap that picks a paragraph to the browser', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host } = await opened(undefined, book, [], true)
    press('c')
    const pick = host.querySelector('[data-pick="left:1"]') as Element
    touch(host, { on: pick })
    expect(host.querySelector('.book-pinning')?.textContent).toContain(
      'Now pick its match on the right',
    )
    expect(
      pick.dispatchEvent(
        new MouseEvent('mousedown', { bubbles: true, cancelable: true }),
      ),
    ).toBe(true)
  })

  it('waits for a paragraph on the left before a match on the right', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host, pinned } = await opened(undefined, book, [], true)
    press('c')
    touch(host, { on: host.querySelector('[data-pick="right:2"]') })
    await land()
    expect(pinned).toEqual([])
    expect(host.querySelector('.book-pinning')?.textContent).toContain(
      'on the left',
    )
  })

  it('unpins a pinned paragraph, and cancels on Escape', async () => {
    saveBookLayout({ mode: 'compare' })
    const held = {
      ...book,
      alignments: [{ ...book.alignments[0], pins: [[1, 1]] }],
    }
    const { host, pinned } = await opened(undefined, held, [], true)
    expect(
      host.querySelector('.book-row[data-pinned]')?.getAttribute('data-block'),
    ).toBe('1')
    press('c')
    touch(host, { on: host.querySelector('[data-pick="left:2"]') })
    expect(host.querySelector('.book-pinning button')?.textContent).toBe(
      'Cancel',
    )
    touch(host, { on: host.querySelector('[data-pick="left:1"]') })
    const unpin = [
      ...host.querySelectorAll<HTMLElement>('.book-pinning button'),
    ].find((b) => b.textContent === 'Unpin')
    act(() => unpin?.click())
    await land()
    expect(pinned).toEqual([
      { edition: 'ko', hub: 'en', hub_block: 1, block: null },
    ])
    press('c')
    press('Escape')
    expect(host.querySelector('.book-pinning')).toBeNull()
  })

  it('keeps the edition swapped to while a pin was being kept, once it is', async () => {
    saveBookLayout({ mode: 'compare' })
    const { fetch, pinned } = server()
    const answer = fetch.getMockImplementation()
    const kept = deferred<Response>()
    fetch.mockImplementation(async (url: string, init?: RequestInit) => {
      const answered = await (answer?.(url, init) as Promise<Response>)
      return url === '/api/works/w/book/pins' ? kept.promise : answered
    })
    vi.stubGlobal('fetch', fetch)
    Element.prototype.scrollIntoView = vi.fn()
    const host = mount(
      <GateContext value={administrator}>
        <BookReader work="w" onLeave={vi.fn()} />
      </GateContext>,
    )
    await land()
    const columns = () =>
      [
        ...host.querySelectorAll<HTMLElement>(
          '.book-row:first-child > [data-column]',
        ),
      ].map((c) => c.dataset.column)
    press('c')
    touch(host, { on: host.querySelector('[data-pick="left:1"]') })
    touch(host, { on: host.querySelector('[data-pick="right:2"]') })
    await land()
    expect(pinned).toHaveLength(1)
    press(' ')
    expect(columns()).toEqual(['ko', 'en'])
    await flush(() => kept.resolve(new Response(null, { status: 204 })))
    await land()
    expect(
      fetch.mock.calls.filter(([url]) => url === '/api/works/w/book'),
    ).toHaveLength(2)
    expect(columns()).toEqual(['ko', 'en'])
  })

  it('pins to the edition the second column shows, though another comes next', async () => {
    saveBookLayout({ mode: 'compare' })
    localStorage.setItem('taiyaku.book-columns.w', '["ko"]')
    const { host, pinned } = await opened(undefined, three, [], true)
    press('c')
    touch(host, { on: host.querySelector('[data-pick="left:1"]') })
    touch(host, { on: host.querySelector('[data-pick="right:2"]') })
    await land()
    expect(pinned).toEqual([
      { edition: 'ko', hub: 'en', hub_block: 1, block: 2 },
    ])
  })

  it('offers to unpin, and unpins, only what the second column’s edition has pinned', async () => {
    saveBookLayout({ mode: 'compare' })
    localStorage.setItem('taiyaku.book-columns.w', '["ko"]')
    const held = {
      ...three,
      alignments: [
        { ...three.alignments[0], pins: [[1, 1]] },
        { ...three.alignments[1], pins: [[0, 0]] },
      ],
    }
    const { host, pinned } = await opened(undefined, held, [], true)
    expect(
      [...host.querySelectorAll<HTMLElement>('.book-row[data-pinned]')].map(
        (row) => row.dataset.block,
      ),
    ).toEqual(['1'])
    const buttons = () =>
      [...host.querySelectorAll<HTMLElement>('.book-pinning button')].map(
        (b) => b.textContent,
      )
    press('c')
    touch(host, { on: host.querySelector('[data-pick="left:0"]') })
    expect(buttons()).toEqual(['Cancel'])
    touch(host, { on: host.querySelector('[data-pick="left:1"]') })
    expect(buttons()).toEqual(['Unpin', 'Cancel'])
    const unpin = [
      ...host.querySelectorAll<HTMLElement>('.book-pinning button'),
    ].find((b) => b.textContent === 'Unpin')
    act(() => unpin?.click())
    await land()
    expect(pinned).toEqual([
      { edition: 'ko', hub: 'en', hub_block: 1, block: null },
    ])
  })

  it('pins nothing for a reader who is not an administrator', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host } = await opened()
    press('c')
    expect(host.querySelector('.book-pinning')).toBeNull()
  })

  it('pins nothing outside compare, and stops pinning when compare is left', async () => {
    const { host } = await opened(undefined, book, [], true)
    press('c')
    expect(host.querySelector('.book-pinning')).toBeNull()
    press('Tab')
    await layoutTo(host, 'Compare editions')
    press('c')
    expect(host.querySelector('.book-pinning')).not.toBeNull()
    await layoutTo(host, 'One edition')
    expect(host.querySelector('.book-pinning')).toBeNull()
  })

  it('compares a third edition added from the columns’ bar, kept for the work', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host } = await opened(undefined, three)
    const cells = () =>
      [...host.querySelectorAll<HTMLElement>('.book-row')].map((row) =>
        [...row.children].map((cell) => cell.textContent),
      )
    // The next edition in order, French, is the second column until chosen.
    expect(cells()[1]).toEqual([
      'Who asked. Nobody knew.',
      'Qui demanda. Personne.',
    ])
    // Column labels stay hidden while reading and appear when the bars open.
    expect(host.querySelector('.book-columns')).toBeNull()
    press('Tab')
    const add = host.querySelector<HTMLElement>('[aria-label="Add a column"]')
    act(() => add?.click())
    expect(cells()[1]).toEqual([
      'Who asked. Nobody knew.',
      'Qui demanda. Personne.',
      '누가 물었다.아무도 몰랐다.',
    ])
    expect(localStorage.getItem('taiyaku.book-columns.w')).toBe('["fr","ko"]')
    expect(host.querySelector('[aria-label="Add a column"]')).toBeNull()
    // With all editions shown, no column has an alternative to pick so no select renders.
    expect(host.querySelector('.book-columns select')).toBeNull()
    expect(host.querySelector('.reader-title-edition')?.textContent).toBe(
      'English · French · Korean',
    )
    const remove = host.querySelector<HTMLElement>(
      '[aria-label="Remove French"]',
    )
    act(() => remove?.click())
    expect(cells()[1]).toEqual([
      'Who asked. Nobody knew.',
      '누가 물었다.아무도 몰랐다.',
    ])
    expect(host.querySelector('[aria-label="Remove Korean"]')).toBeNull()
    // Once an edition is unshown again, the dropdown returns with its custom chevron.
    expect(
      host.querySelector(
        '.book-column-select-wrap > select.book-column-select',
      ),
    ).not.toBeNull()
    expect(
      host.querySelector(
        '.book-column-select-wrap > svg.book-column-select-chevron',
      ),
    ).not.toBeNull()
  })

  it('draws a plain label rather than a dropdown when only two editions exist, only while bars are open', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host } = await opened()
    expect(host.querySelector('.book-columns')).toBeNull()
    press('Tab')
    const names = [
      ...host.querySelectorAll('.book-columns > .book-column-name'),
    ].map((el) => el.textContent)
    expect(names).toEqual(['English', 'Korean'])
    expect(host.querySelector('.book-columns select')).toBeNull()
    press('Escape')
    expect(host.querySelector('.book-columns')).toBeNull()
  })

  it('changes a column’s edition from its choice in the bar', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host } = await opened(undefined, three)
    press('Tab')
    const choice = host.querySelector<HTMLSelectElement>(
      '[aria-label="Column 2"]',
    ) as HTMLSelectElement
    expect([...choice.options].map((o) => o.textContent)).toEqual([
      'French',
      'Korean',
    ])
    act(() => {
      choice.value = 'ko'
      choice.dispatchEvent(new Event('change', { bubbles: true }))
    })
    expect(
      host.querySelector('.book-row:nth-child(2) [data-column="ko"]')
        ?.textContent,
    ).toBe('누가 물었다.아무도 몰랐다.')
    expect(host.querySelector('[data-column="fr"]')).toBeNull()
  })

  it('lights, across three columns, what each has for a sentence double-tapped in any', async () => {
    saveBookLayout({ mode: 'compare' })
    localStorage.setItem('taiyaku.book-columns.w', '["ko","fr"]')
    const { host } = await opened(undefined, three)
    const french = host.querySelector('[data-column="fr"] [data-sentence="2"]')
    touch(host, { on: french, at: 95_000 })
    touch(host, { on: french, at: 95_150 })
    expect(litSentences(host)).toEqual([
      'Nobody knew.',
      '아무도 몰랐다.',
      'Personne.',
    ])
  })

  it('pins nothing with three columns, a pin joining two', async () => {
    saveBookLayout({ mode: 'compare' })
    localStorage.setItem('taiyaku.book-columns.w', '["ko","fr"]')
    const { host } = await opened(undefined, three, [], true)
    press('c')
    expect(host.querySelector('.book-pinning')).toBeNull()
  })

  it('puts the edition swapped to first, the one left taking its column', async () => {
    saveBookLayout({ mode: 'compare' })
    localStorage.setItem('taiyaku.book-columns.w', '["ko","fr"]')
    const { host } = await opened(undefined, three)
    press(' ')
    expect(
      [
        ...host.querySelectorAll<HTMLElement>(
          '.book-row:first-child > [data-column]',
        ),
      ].map((c) => c.dataset.column),
    ).toEqual(['ko', 'en', 'fr'])
  })

  /**
   * Read in Korean beside English and scrolled to the last row, which holds
   * English's blocks 3 to 5 beside none of Korean's 4, so is named Korean
   * block 4, past Korean's end.
   */
  async function atTheLastRow() {
    saveBookLayout({ mode: 'compare' })
    const opening = await opened({ edition: 'ko', slot: 0 })
    expect(
      [...opening.host.querySelectorAll<HTMLElement>('.book-row')].map(
        (row) => row.dataset.block,
      ),
    ).toEqual(['0', '1', '3', '4'])
    scrolledPast(4)
    act(() => {
      opening.host
        .querySelector('.book-text')
        ?.dispatchEvent(new Event('scroll'))
    })
    return opening
  }

  it('swaps, compared, from a last row of only English to the English it shows, not the book’s start', async () => {
    await atTheLastRow()
    press(' ')
    expect(scrolledTo().at(-1)).toBe('3')
  })

  it('swaps, compared, from the second of two last rows of only English to the English it shows', async () => {
    saveBookLayout({ mode: 'compare' })
    // English's blocks 3 and 4 to 5 are two rows, each beside none of
    // Korean's 4, so both are named Korean block 4.
    const split = {
      ...book,
      alignments: [
        {
          ...book.alignments[0],
          links: [
            [0, 1, 0, 1],
            [1, 2, 1, 3],
            [2, 3, 3, 4],
            [3, 4, 4, 4],
            [4, 6, 4, 4],
          ],
        },
      ],
    }
    const { host } = await opened({ edition: 'ko', slot: 0 }, split)
    const rows = [...host.querySelectorAll<HTMLElement>('.book-row')]
    expect(rows.map((row) => row.dataset.block)).toEqual([
      '0',
      '1',
      '3',
      '4',
      '4',
    ])
    // Every row but the last scrolled past the top.
    vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(
      function (this: Element) {
        const index = rows.indexOf(this as HTMLElement)
        if (index < 0) return { top: 0, bottom: 0 } as DOMRect
        return { top: 0, bottom: index < 4 ? -10 : 100 } as DOMRect
      },
    )
    act(() => {
      host.querySelector('.book-text')?.dispatchEvent(new Event('scroll'))
    })
    press(' ')
    expect(scrolledTo().at(-1)).toBe('4')
  })

  it('lights, swapping compared from a last row of only English, the English blocks the row shows', async () => {
    const { host } = await atTheLastRow()
    press(' ')
    // Compared, no block's light is drawn: it is seen once compare is left
    // before it fades.
    press('Tab')
    await layoutTo(host, 'One edition')
    expect(lit(host)).toEqual(['3', '4', '5'])
  })

  it('writes a note, compared, from a last row of only English on Korean’s last block', async () => {
    const { written } = await atTheLastRow()
    press('n')
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 750))
    })
    await land()
    expect(written.at(-1)?.notes.map((n) => [n.edition, n.slot])).toEqual([
      ['ko', 3],
    ])
  })

  it('reads aloud, compared, from a last row of only English from Korean’s last block', async () => {
    const speech = voices()
    await atTheLastRow()
    press('r')
    expect(speech.spoken.map((u) => [u.text, u.lang])).toEqual([
      ['아무도.', 'ko'],
    ])
  })

  it('puts the edition swapped to first and the one left beside it, with no columns ever chosen', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host } = await opened(undefined, three)
    const shown = () =>
      [
        ...host.querySelectorAll<HTMLElement>(
          '.book-row:first-child > [data-column]',
        ),
      ].map((c) => c.dataset.column)
    const [read, beside] = shown()
    expect(shown()).toHaveLength(2)
    press(' ')
    expect(shown()).toEqual([beside, read])
    press(' ')
    expect(shown()).toEqual([read, beside])
  })

  it('keeps the edition after the one read as the column beside it, with no columns ever chosen, after a swap made reading alone', async () => {
    const { host } = await opened(undefined, three)
    press(' ')
    press('Tab')
    await layoutTo(host, 'Compare editions')
    // French is read, swapped to from English, and Korean is the edition
    // after it.
    expect(
      [
        ...host.querySelectorAll<HTMLElement>(
          '.book-row:first-child > [data-column]',
        ),
      ].map((c) => c.dataset.column),
    ).toEqual(['fr', 'ko'])
  })

  it('lets go of a lit pair of sentences when compare is left', async () => {
    const { host } = await opened(undefined, sentenced)
    press('Tab')
    await layoutTo(host, 'Compare editions')
    const second = host.querySelector(
      '[data-pick="left:1"] [data-sentence="2"]',
    )
    touch(host, { on: second, at: 80_000 })
    touch(host, { on: second, at: 80_150 })
    expect(host.querySelectorAll('[data-sentence][data-lit]')).toHaveLength(2)
    await layoutTo(host, 'One edition')
    await layoutTo(host, 'Compare editions')
    expect(host.querySelectorAll('[data-sentence][data-lit]')).toHaveLength(0)
  })

  it('leaves Space to a focused bar button rather than swapping', async () => {
    const { host } = await opened()
    press('Tab')
    const button = host.querySelector<HTMLElement>('.reader-top-bar button')
    expect(button?.closest('[role="dialog"]')).toBeNull()
    button?.focus()
    const space = new KeyboardEvent('keydown', {
      key: ' ',
      bubbles: true,
      cancelable: true,
    })
    act(() => {
      button?.dispatchEvent(space)
    })
    expect(space.defaultPrevented).toBe(false)
    expect(edition(host)).toBe('CHAPTER ONE')
  })

  it('leaves Space and Enter to a focused button, and a panel’s keys to the panel', async () => {
    const { host } = await opened()
    press('t')
    const entry = host.querySelector<HTMLElement>(
      '[aria-label="Contents"] li button',
    )
    entry?.focus()
    const space = new KeyboardEvent('keydown', {
      key: ' ',
      bubbles: true,
      cancelable: true,
    })
    act(() => {
      entry?.dispatchEvent(space)
    })
    expect(space.defaultPrevented).toBe(false)
    expect(edition(host)).toBe('CHAPTER ONE')
    act(() => {
      entry?.dispatchEvent(
        new KeyboardEvent('keydown', { key: 's', bubbles: true }),
      )
    })
    expect(settingsOf(host)).toBeNull()
    act(() => {
      entry?.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }),
      )
    })
    expect(host.querySelector('[aria-label="Contents"]')).toBeNull()
  })

  it('opens a saved block past a shorter book’s end on its last block', async () => {
    const { host } = await opened({ edition: 'ko', slot: 40 })
    expect(scrolledTo()).toEqual(['3'])
    press('Tab')
    expect(readout(host)).toMatch(/^\d+% · /)
  })

  it('swaps to nothing on Space with one edition', async () => {
    const plain = {
      label: 'Plain',
      language: null,
      blocks: [{ text: 'x', heading: false, sentences: [[0, 1]] }],
    }
    const { host, puts } = await opened(undefined, {
      ...book,
      hub: 'p',
      editions: { p: plain },
      alignments: [],
    })
    press(' ')
    expect(host.querySelector('[data-lit]')).toBeNull()
    await land()
    expect(puts).toEqual([])
  })

  it('closes a note’s panel when an undo takes the note away', async () => {
    const { host } = await opened()
    press('n')
    expect(
      host.querySelector('[role="dialog"][aria-label="Note"]'),
    ).not.toBeNull()
    press('z')
    expect(host.querySelector('[role="dialog"][aria-label="Note"]')).toBeNull()
    tap(host)
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
  })

  it('shows an open note’s words as an undo leaves them', async () => {
    const { host } = await opened(undefined, book, [
      note({ id: 'p', slot: 1, body: 'first' }),
    ])
    touch(host, { on: host.querySelector('[data-block="1"] .book-note-mark') })
    const box = () =>
      host.querySelector<HTMLTextAreaElement>('[aria-label="Note"] textarea')
    act(() => box()?.focus())
    await typeInto(box() as HTMLTextAreaElement, 'second')
    act(() => box()?.blur())
    expect(box()?.value).toBe('second')
    expect(
      host
        .querySelector('[data-block="1"] .book-note-mark')
        ?.getAttribute('title'),
    ).toBe('second')
    press('z')
    expect(
      host
        .querySelector('[data-block="1"] .book-note-mark')
        ?.getAttribute('title'),
    ).toBe('first')
    expect(box()?.value).toBe('first')
  })

  it('swaps on Space to the block that shows the same text, and back', async () => {
    const { host } = await opened()
    scrolledPast(2)
    press(' ')
    expect(edition(host)).toBe('1장')
    expect(scrolledTo().at(-1)).toBe('3')
    scrolledPast(3)
    press(' ')
    expect(edition(host)).toBe('CHAPTER ONE')
    expect(scrolledTo().at(-1)).toBe('2')
  })

  it('goes to the nth edition on its digit', async () => {
    const { host } = await opened()
    scrolledPast(1)
    press('2')
    expect(edition(host)).toBe('1장')
    expect(scrolledTo().at(-1)).toBe('1')
    press('9')
    expect(edition(host)).toBe('1장')
  })

  it('leaves keys typed into a field to the field', async () => {
    const { host } = await opened()
    const field = document.createElement('input')
    host.append(field)
    act(() => {
      field.dispatchEvent(
        new KeyboardEvent('keydown', { key: ' ', bubbles: true }),
      )
    })
    expect(edition(host)).toBe('CHAPTER ONE')
  })

  it('leaves Space with a modifier to the browser', async () => {
    const { host } = await opened()
    press(' ', { ctrlKey: true })
    expect(edition(host)).toBe('CHAPTER ONE')
  })

  it('saves the place a swap lands on once the reader has stopped', async () => {
    const { puts } = await opened()
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    scrolledPast(2)
    press(' ')
    expect(puts).toEqual([])
    scrolledPast(3)
    await savedProgress()
    expect(puts).toEqual([expect.objectContaining({ edition: 'ko', slot: 3 })])
  })

  it('saves the block at the top once scrolling has stopped, and reads it out', async () => {
    const { host, puts } = await opened()
    tap(host)
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    scrolledPast(1)
    const text = host.querySelector<HTMLElement>('.book-text') as HTMLElement
    act(() => {
      text.scrollTop = 100
      text.dispatchEvent(new Event('scroll'))
    })
    await savedProgress()
    expect(puts).toEqual([expect.objectContaining({ edition: 'en', slot: 1 })])
    expect(readout(host)).toBe(
      '19% · <1m read · CHAPTER ONE · 32% of the chapter',
    )
  })

  it('says a work with no book edition has none, and leaves from there', async () => {
    const { host, onLeave } = await opened(undefined, {
      title: 'T',
      hub: null,
      editions: {},
      alignments: [],
    })
    expect(host.querySelector('.book-failed')?.textContent).toContain(
      'no book edition',
    )
    host.querySelector('button')?.click()
    expect(onLeave).toHaveBeenCalledOnce()
  })

  it('says a book that would not load could not be opened', async () => {
    const { host, onLeave } = await opened(undefined, null)
    expect(host.querySelector('.book-failed')?.textContent).toContain(
      'could not be opened',
    )
    host.querySelector('button')?.click()
    expect(onLeave).toHaveBeenCalledOnce()
  })

  it('leaves on L', async () => {
    const { onLeave } = await opened()
    press('L')
    expect(onLeave).toHaveBeenCalledOnce()
  })

  it.each([
    [undefined, 'Back to the library'],
    [{ word: 'Series', phrase: 'the series' }, 'Back to the series'],
    [{ word: 'Back', phrase: '' }, 'Back'],
  ])(
    'names the way back from a book that would not load for where it goes: %o',
    async (leaveTo, name) => {
      vi.stubGlobal('fetch', server(undefined, null).fetch)
      const onLeave = vi.fn()
      const host = mount(
        <BookReader work="w" onLeave={onLeave} leaveTo={leaveTo} />,
      )
      await land()
      expect(
        [...host.querySelectorAll('button')].map((b) => b.textContent),
      ).toEqual([name])
      host.querySelector('button')?.click()
      expect(onLeave).toHaveBeenCalledOnce()
    },
  )

  it('names the top bar’s way out by the word it is handed', async () => {
    vi.stubGlobal('fetch', server().fetch)
    Element.prototype.scrollIntoView = vi.fn()
    const host = mount(
      <BookReader
        work="w"
        onLeave={vi.fn()}
        leaveTo={{ word: 'Series', phrase: 'the series' }}
      />,
    )
    await land()
    tap(host)
    expect(host.querySelector('.reader-back')?.textContent).toBe('Series')
  })
})

describe('pages by default (O853)', () => {
  const KEY = 'taiyaku.prefs.book-layout'
  const inPages = (host: HTMLElement) =>
    host.querySelector('.book-text')?.hasAttribute('data-paged')
  /** The top bar's Page turning pressed, the bars brought up for it. */
  const pageTurningPressed = async (host: HTMLElement) => {
    press('Tab')
    act(() => layoutButton(host, 'Page turning').click())
    await laidOut()
  }

  beforeEach(() => {
    paging([0, 0, 1, 1, 2, 2])
    // Written raw, without the mark `saveBookLayout` would add.
    localStorage.setItem(KEY, JSON.stringify({ paged: false, twoPages: true }))
  })

  it('opens in pages once where scroll was saved, and keeps scroll chosen after that', async () => {
    const first = await opened()
    expect(inPages(first.host)).toBe(true)
    expect(JSON.parse(localStorage.getItem(KEY) ?? '{}')).toMatchObject({
      paged: true,
      twoPages: true,
      movedToPages: true,
    })
    await pageTurningPressed(first.host)
    expect(inPages(first.host)).toBe(false)
    unmount(first.host)
    const second = await opened()
    expect(inPages(second.host)).toBe(false)
  })

  it('keeps scroll chosen after Reset to defaults', async () => {
    const first = await opened()
    press('s')
    const settings = settingsOf(first.host) as HTMLElement
    const reset = [...settings.querySelectorAll('button')].find(
      (b) => b.textContent === 'Reset to defaults',
    ) as HTMLElement
    act(() => reset.click())
    await laidOut()
    expect(inPages(first.host)).toBe(true)
    const scroll = [...settings.querySelectorAll('input')].find((input) =>
      [...(input.labels ?? [])].some((l) => l.textContent?.trim() === 'Scroll'),
    ) as HTMLElement
    act(() => scroll.click())
    await laidOut()
    expect(inPages(first.host)).toBe(false)
    unmount(first.host)
    const second = await opened()
    expect(inPages(second.host)).toBe(false)
  })

  it('keeps scroll for the session where nothing can be saved', async () => {
    vi.spyOn(console, 'warn').mockImplementation(() => {})
    vi.stubGlobal('localStorage', {
      ...fakeStorage(),
      setItem: () => {
        throw new Error('the store is full')
      },
    })
    const { host } = await opened()
    expect(inPages(host)).toBe(true)
    await pageTurningPressed(host)
    expect(inPages(host)).toBe(false)
  })
})

/**
 * O431: the book hands its route the series the library's answer for the
 * work names, as the comic reader does, and from the answer alone: the
 * series the top bar keeps starts as `null` before the answer lands, which
 * would say "in no series" before anything is known.
 */
describe('the series the library’s answer names — O431', () => {
  const SEVEN = { id: 7, title: 'Seven' }

  /** The book, the library's answer for the work being `answer`. */
  async function reading(answer: Promise<Response>) {
    const { fetch } = server()
    vi.stubGlobal(
      'fetch',
      vi.fn((url: string, init?: RequestInit) =>
        url === '/api/library/works/w' ? answer : fetch(url, init),
      ),
    )
    Element.prototype.scrollIntoView = vi.fn()
    const onSeries = vi.fn()
    mount(<BookReader work="w" onLeave={vi.fn()} onSeries={onSeries} />)
    await land()
    return onSeries
  }

  it('reports nothing while the answer is out, then its series, once', async () => {
    const answer = deferred<Response>()
    const onSeries = await reading(answer.promise)
    const out = [...onSeries.mock.calls]
    await act(async () => {
      answer.resolve(Response.json({ series: SEVEN }))
    })
    await land()
    expect([out, onSeries.mock.calls]).toEqual([[], [[SEVEN]]])
  })

  it('reports null for a work the answer files in no series', async () => {
    const onSeries = await reading(
      Promise.resolve(Response.json({ series: null })),
    )
    expect(onSeries.mock.calls).toEqual([[null]])
  })

  it('reports nothing when the answer fails', async () => {
    const logged = vi.spyOn(console, 'error').mockImplementation(() => {})
    const onSeries = await reading(
      Promise.resolve(new Response('gone', { status: 500 })),
    )
    expect([onSeries.mock.calls, logged.mock.calls.length > 0]).toEqual([
      [],
      true,
    ])
  })
})

describe('telling the route its text is drawn', () => {
  it('tells its route once, when its text is drawn', async () => {
    const sent = deferred<Response>()
    const { fetch } = server()
    vi.stubGlobal(
      'fetch',
      vi.fn((url: string, init?: RequestInit) =>
        url === '/api/works/w/book' ? sent.promise : fetch(url, init),
      ),
    )
    Element.prototype.scrollIntoView = vi.fn()
    const onDrawn = vi.fn()
    const host = mount(
      <BookReader work="w" onLeave={vi.fn()} onDrawn={onDrawn} />,
    )
    await land()
    const waiting = onDrawn.mock.calls.length
    await act(async () => {
      sent.resolve(Response.json(book))
    })
    await land()
    const drawn = [
      onDrawn.mock.calls.length,
      host.textContent?.includes('Nobody.'),
    ]
    // Space moves the place to the other edition, drawing its text.
    press(' ')
    await land()
    expect([
      waiting,
      drawn,
      host.textContent?.includes('아무도.'),
      onDrawn.mock.calls.length,
    ]).toEqual([0, [1, true], true, 1])
  })

  it('tells its route nothing where the book fails to load', async () => {
    const logged = vi.spyOn(console, 'error').mockImplementation(() => {})
    const { fetch } = server(undefined, null)
    vi.stubGlobal('fetch', fetch)
    Element.prototype.scrollIntoView = vi.fn()
    const onDrawn = vi.fn()
    const host = mount(
      <BookReader work="w" onLeave={vi.fn()} onDrawn={onDrawn} />,
    )
    await land()
    expect([
      host.textContent?.includes('could not be opened'),
      onDrawn.mock.calls.length,
    ]).toEqual([true, 0])
    logged.mockRestore()
  })
})

/** One edition, `en`, its one block `text` drawn with `marks`. */
const marked = (text: string, marks: unknown[]) => ({
  title: 'Marked',
  hub: 'en',
  editions: {
    en: {
      label: 'English',
      language: 'en',
      blocks: [
        {
          text,
          heading: false,
          sentences: [[0, text.length]],
          ...(marks.length > 0 && { marks }),
        },
      ],
    },
  },
  alignments: [],
})

/** Block 0's own words, where its marks are drawn. */
const words = (host: HTMLElement) =>
  host.querySelector('[data-block="0"] [data-text]') as HTMLElement

describe('a block’s marks', () => {
  it('draws italic and bold as <i> and <b>, and a ruby with its reading set aside', async () => {
    const { host } = await opened(
      undefined,
      marked('坊ちゃん big bold', [
        { kind: 'ruby', start: 0, end: 1, reading: 'ぼっ' },
        { kind: 'italic', start: 5, end: 8 },
        { kind: 'bold', start: 9, end: 13 },
      ]),
    )
    const own = words(host)
    expect(own.querySelector('i')?.textContent).toBe('big')
    expect(own.querySelector('b')?.textContent).toBe('bold')
    expect(own.querySelector('ruby')?.outerHTML).toBe(
      '<ruby>坊<rt data-aside="true">ぼっ</rt></ruby>',
    )
  })

  it('counts a selection in the base text alone, as in the block without marks', async () => {
    const text = '坊ちゃんの話'
    const plain = await opened(undefined, marked(text, []))
    select(plain.host, 0, 1, 4)
    const unmarked = bookNotes.selectionIn(
      plain.host.querySelector('.book-text'),
    )
    expect(unmarked?.range).toEqual({ start: 1, end: 4 })
    const { host } = await opened(
      undefined,
      marked(text, [
        { kind: 'ruby', start: 0, end: 1, reading: 'ぼっ' },
        { kind: 'italic', start: 1, end: 3 },
        { kind: 'link', start: 3, end: 5, block: 0, note: false },
      ]),
    )
    // Selected on the drawn text nodes themselves, not through `select`,
    // whose walker skips `[data-aside]` as `selectionIn`'s does: a reading
    // counted by both would still agree.
    const nodes: Text[] = []
    const walker = document.createTreeWalker(words(host), NodeFilter.SHOW_TEXT)
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      nodes.push(node as Text)
    }
    expect(nodes.map((node) => node.data)).toEqual([
      '坊',
      'ぼっ',
      'ちゃ',
      'んの',
      '話',
    ])
    const range = document.createRange()
    range.setStart(nodes[2], 0)
    range.setEnd(nodes[3], 1)
    window.getSelection()?.removeAllRanges()
    window.getSelection()?.addRange(range)
    expect(window.getSelection()?.toString()).toBe('ちゃん')
    expect(
      bookNotes.selectionIn(host.querySelector('.book-text'))?.range,
    ).toEqual(unmarked?.range)
  })

  it('draws no reading with furigana off, the base text as it is', async () => {
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ furigana: false }),
    )
    const { host } = await opened(
      undefined,
      marked('坊ちゃん', [{ kind: 'ruby', start: 0, end: 1, reading: 'ぼっ' }]),
    )
    expect(words(host).querySelector('rt')).toBeNull()
    expect(words(host).textContent).toBe('坊ちゃん')
  })

  // The book's `<a><sup><i>` comes as three marks over one run, drawn in
  // `Runs`' one order whatever the book's was.
  it('nests a link, a superscript and an italic, the text whole', async () => {
    const { host } = await opened(
      undefined,
      marked('see 12 here', [
        { kind: 'italic', start: 4, end: 6 },
        { kind: 'sup', start: 4, end: 6 },
        { kind: 'link', start: 4, end: 6, block: 0, note: true },
      ]),
    )
    const own = words(host)
    const link = own.querySelector('a')
    expect(link?.dataset).toMatchObject({ linkBlock: '0', linkNote: 'true' })
    expect(link?.querySelector(':scope > i > sup')?.textContent).toBe('12')
    expect(own.textContent).toBe('see 12 here')
  })

  it('opens a web link in a new tab, even one read as a note', async () => {
    const { host } = await opened(
      undefined,
      marked('a site', [
        { kind: 'link', start: 2, end: 6, url: 'https://x.org/', note: true },
      ]),
    )
    const link = words(host).querySelector('a')
    expect(link?.getAttribute('href')).toBe('https://x.org/')
    expect(link?.target).toBe('_blank')
    expect(link?.rel).toBe('noopener noreferrer')
    expect(link?.dataset).toMatchObject({ linkUrl: 'https://x.org/' })
    expect(link?.dataset.linkNote).toBeUndefined()
  })

  it('draws an inline image from the book’s images, with no text of its own', async () => {
    const { host } = await opened(
      undefined,
      marked('ab', [
        { kind: 'image', start: 1, end: 1, image: 3, alt: 'a map' },
      ]),
    )
    const own = words(host)
    const image = own.querySelector('img')
    expect(image?.getAttribute('src')).toBe(bookImageUrl('w', 'en', 3))
    expect(image?.getAttribute('src')).toBe('/api/works/w/en/book/images/3')
    expect(image?.alt).toBe('a map')
    expect(own.textContent).toBe('ab')
  })

  it('opens an inline image tapped full size, as a figure opens', async () => {
    const { host } = await opened(
      undefined,
      marked('ab', [
        { kind: 'image', start: 1, end: 1, image: 3, alt: 'a map' },
      ]),
    )
    touch(host, { on: words(host).querySelector('.book-inline-image') })
    const full = host.querySelector<HTMLDialogElement>(
      'dialog.book-figure-full',
    )
    expect(full?.open).toBe(true)
    expect(full?.querySelector('img')?.getAttribute('src')).toBe(
      bookImageUrl('w', 'en', 3),
    )
    expect(full?.querySelector('img')?.alt).toBe('a map')
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })
})

/** `en` read and `ja` the next edition, whose one block is drawn with `marks`. */
const twoEditions = (marks: unknown[]) => ({
  title: 'Two',
  hub: 'en',
  editions: {
    en: {
      label: 'English',
      language: 'en',
      blocks: [{ text: 'Hello.', heading: false, sentences: [[0, 6]] }],
    },
    ja: {
      label: 'Japanese',
      language: 'ja',
      blocks: [
        {
          text: '坊ちゃん big',
          heading: false,
          sentences: [[0, 8]],
          marks,
        },
      ],
    },
  },
  alignments: [
    {
      to: 'ja',
      links: [[0, 1, 0, 1]],
      sentences: [[0, 1, 0, 1]],
      pins: [],
    },
  ],
})

const japaneseMarks = [
  { kind: 'ruby', start: 0, end: 1, reading: 'ぼっ' },
  { kind: 'italic', start: 5, end: 8 },
]

describe('another edition’s marks beside the one read', () => {
  it('draws the ruby in the interlinear line under a sentence', async () => {
    saveBookLayout({ mode: 'interlinear' })
    const { host } = await opened(undefined, twoEditions(japaneseMarks))
    const line = host.querySelector('.book-interlinear') as HTMLElement
    expect(line.querySelector('ruby')?.outerHTML).toBe(
      '<ruby>坊<rt data-aside="true">ぼっ</rt></ruby>',
    )
    expect(line.querySelector('i')?.textContent).toBe('big')
  })

  it('draws the italic in the peek of a block', async () => {
    const { host } = await opened(undefined, twoEditions(japaneseMarks))
    scrolledPast(0)
    press('p')
    expect(host.querySelector('.book-peek i')?.textContent).toBe('big')
  })

  it('draws marks in a compare column', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host } = await opened(undefined, twoEditions(japaneseMarks))
    const cell = host.querySelectorAll('.book-row')[0].children[1]
    expect(cell.querySelector('i')?.textContent).toBe('big')
    expect(cell.querySelector('ruby')?.textContent).toContain('坊')
  })
})

describe('vertical Japanese', () => {
  /** The reader opened on `edition` of `twoEditions`, with `writingDirection` and `layout` as the prefs. */
  async function verticalOn(
    edition: string,
    writingDirection: 'auto' | 'horizontal' | 'vertical',
    layout: object = {},
    direction?: 'ltr' | 'rtl' | null,
  ) {
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ writingDirection }),
    )
    saveBookLayout(layout)
    // jsdom has no `scrollTo`, which placing a paged text calls.
    Element.prototype.scrollTo = vi.fn()
    const base = twoEditions(japaneseMarks)
    const sent =
      direction === undefined
        ? base
        : {
            ...base,
            editions: {
              ...base.editions,
              [edition]: {
                ...base.editions[edition as keyof typeof base.editions],
                page_progression_direction: direction,
              },
            },
          }
    const { host } = await opened({ edition, slot: 0 }, sent)
    return host.querySelector<HTMLElement>('.book-text')?.dataset.vertical
  }

  it('sets a Japanese edition vertically with vertical selected, scrolled or paged', async () => {
    expect(await verticalOn('ja', 'vertical')).toBe('true')
    expect(await verticalOn('ja', 'vertical', { paged: true })).toBe('true')
  })

  it('auto-enables vertical for Japanese RTL EPUBs, scrolled or paged, and leaves LTR/omitted/non-Japanese horizontal', async () => {
    expect(await verticalOn('ja', 'auto', {}, 'rtl')).toBe('true')
    expect(await verticalOn('ja', 'auto', { paged: true }, 'rtl')).toBe('true')
    expect(await verticalOn('ja', 'auto', {}, 'ltr')).toBeUndefined()
    expect(await verticalOn('ja', 'auto', {}, null)).toBeUndefined()
    expect(await verticalOn('ja', 'auto')).toBeUndefined()
    expect(await verticalOn('en', 'auto', {}, 'rtl')).toBeUndefined()
  })

  it('leaves the text horizontal for an edition not Japanese, or with horizontal selected even on RTL', async () => {
    expect(await verticalOn('en', 'vertical', {}, 'rtl')).toBeUndefined()
    expect(await verticalOn('ja', 'horizontal', {}, 'rtl')).toBeUndefined()
    expect(await verticalOn('ja', 'horizontal')).toBeUndefined()
  })

  it('leaves the text horizontal compared or interlinear', async () => {
    expect(
      await verticalOn('ja', 'vertical', { mode: 'compare' }),
    ).toBeUndefined()
    expect(
      await verticalOn('ja', 'vertical', { mode: 'interlinear' }),
    ).toBeUndefined()
    expect(
      await verticalOn('ja', 'auto', { mode: 'compare' }, 'rtl'),
    ).toBeUndefined()
    expect(
      await verticalOn('ja', 'auto', { mode: 'interlinear' }, 'rtl'),
    ).toBeUndefined()
  })

  it('defaults to auto and lets settings switch between auto, horizontal, vertical, and reset', async () => {
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ justify: true }),
    )
    const base = twoEditions(japaneseMarks)
    const rtlBook = {
      ...base,
      editions: {
        ...base.editions,
        ja: { ...base.editions.ja, page_progression_direction: 'rtl' as const },
      },
    }
    const { host } = await opened({ edition: 'ja', slot: 0 }, rtlBook)
    const text = () => host.querySelector<HTMLElement>('.book-text')
    expect(text()?.dataset.vertical).toBe('true')
    press('s')
    const settings = settingsOf(host)
    const row = (name: string) =>
      [...(settings?.querySelectorAll('label') ?? [])]
        .find((label) => label.textContent === name)
        ?.querySelector<HTMLInputElement>('input')
    expect(row('Justify text')?.checked).toBe(true)
    const direction = (value: string) =>
      settings?.querySelector<HTMLInputElement>(
        `fieldset input[type="radio"][value="${value}"]`,
      )
    expect(direction('auto')?.checked).toBe(true)
    act(() => direction('horizontal')?.click())
    await laidOut()
    expect(text()?.dataset.vertical).toBeUndefined()
    act(() => direction('vertical')?.click())
    await laidOut()
    expect(text()?.dataset.vertical).toBe('true')
    act(() => direction('horizontal')?.click())
    await laidOut()
    expect(text()?.dataset.vertical).toBeUndefined()
    act(() =>
      [...(settings?.querySelectorAll<HTMLElement>('button') ?? [])]
        .find((b) => b.textContent === 'Reset to defaults')
        ?.click(),
    )
    await laidOut()
    expect(direction('auto')?.checked).toBe(true)
    expect(text()?.dataset.vertical).toBe('true')
  })

  it.each([
    ['jpn', 'jpn'],
    ['untagged', null],
  ])(
    'shows Writing direction and Furigana in settings for a %s Japanese edition',
    async (_name, language) => {
      const base = twoEditions(japaneseMarks)
      const book = {
        ...base,
        editions: {
          ...base.editions,
          ja: {
            ...base.editions.ja,
            language,
            blocks: [
              {
                text: '吾輩は猫である。',
                heading: false,
                sentences: [[0, 8]],
              },
            ],
          },
        },
      }
      const { host } = await opened({ edition: 'ja', slot: 0 }, book)
      press('s')
      const settings = settingsOf(host)
      const names = [
        ...(settings?.querySelectorAll('.book-settings-name') ?? []),
      ].map((el) => el.textContent?.trim())
      expect(names).toContain('Writing direction')
      expect(names).toContain('Furigana')
    },
  )

  const NEXT = 'the next page or screen'
  const BEFORE = 'the page or screen before'

  it.each([
    ['horizontal', 'ja', 'horizontal' as const, {}, undefined],
    ['horizontal, not Japanese', 'en', 'vertical' as const, {}, undefined],
    [
      'horizontal, compared',
      'ja',
      'vertical' as const,
      { mode: 'compare' },
      undefined,
    ],
    [
      'horizontal, interlinear',
      'ja',
      'vertical' as const,
      { mode: 'interlinear' },
      undefined,
    ],
    ['vertical, scrolled', 'ja', 'vertical' as const, {}, 'true'],
    ['vertical, paged', 'ja', 'vertical' as const, { paged: true }, 'true'],
  ])(
    'lists in Help the arrow each step takes, %s, Page Down and Up as ever',
    async (_, edition, writingDirection, layout, drawn) => {
      expect(await verticalOn(edition, writingDirection, layout)).toBe(drawn)
      press('?')
      const steps = [
        ...document.querySelectorAll('[aria-label="Keyboard help"] dl > div'),
      ]
        .map((row) => [
          row.querySelector('kbd')?.textContent,
          row.querySelector('dd')?.textContent,
        ])
        .filter(([, does]) => does === NEXT || does === BEFORE)
      expect(steps).toEqual(
        drawn
          ? [
              ['← / PageDown', NEXT],
              ['→ / PageUp', BEFORE],
            ]
          : [
              ['→ / PageDown', NEXT],
              ['← / PageUp', BEFORE],
            ],
      )
    },
  )

  /** The vertical reader, `layout` its layout, its text a screen 500 px wide that records `scrollBy`. */
  async function verticalText(layout: object = {}) {
    await verticalOn('ja', 'vertical', layout)
    const text = document.querySelector('.book-text') as HTMLElement
    vi.spyOn(Element.prototype, 'clientWidth', 'get').mockReturnValue(500)
    vi.spyOn(Element.prototype, 'scrollWidth', 'get').mockReturnValue(1500)
    text.scrollLeft = -500
    text.scrollBy = vi.fn()
    return text
  }

  it('reads ← as on and → as back, Page Down and Up as ever', async () => {
    const text = await verticalText()
    press('ArrowLeft')
    press('ArrowRight')
    press('PageDown')
    press('PageUp')
    expect(vi.mocked(text.scrollBy).mock.calls).toEqual([
      [{ left: -450 }],
      [{ left: 450 }],
      [{ left: -450 }],
      [{ left: 450 }],
    ])
  })

  it('scrolls on along the text, leftward, on the wheel turned down, and back turned up', async () => {
    const text = await verticalText()
    const wheel = (init: WheelEventInit) => {
      const event = new WheelEvent('wheel', { cancelable: true, ...init })
      act(() => {
        text.dispatchEvent(event)
      })
      return event
    }
    expect(wheel({ deltaY: 100 }).defaultPrevented).toBe(true)
    wheel({ deltaY: -40 })
    wheel({ deltaY: 1, deltaMode: WheelEvent.DOM_DELTA_PAGE })
    expect(vi.mocked(text.scrollBy).mock.calls).toEqual([
      [{ left: -100 }],
      [{ left: 40 }],
      [{ left: -500 }],
    ])
    // Sideways, and a pinch, are the browser's.
    expect(wheel({ deltaX: 100 }).defaultPrevented).toBe(false)
    expect(wheel({ deltaY: 100, ctrlKey: true }).defaultPrevented).toBe(false)
    expect(text.scrollBy).toHaveBeenCalledTimes(3)
  })

  it('sizes a vertical paged book’s text on the wheel, as a horizontal one’s', async () => {
    const text = await verticalText({ paged: true })
    const event = new WheelEvent('wheel', { deltaY: -100, cancelable: true })
    act(() => {
      text.dispatchEvent(event)
    })
    expect(event.defaultPrevented).toBe(true)
    expect(text.style.getPropertyValue('--book-text-size')).toBe('20px')
    expect(text.scrollBy).not.toHaveBeenCalled()
  })
})

describe('a sentence peek of several sentences', () => {
  it('is one span, the sentences joined by a space', async () => {
    const sent = twoEditions([])
    sent.editions.ja.blocks[0] = {
      text: 'One.Two.',
      heading: false,
      sentences: [
        [0, 4],
        [4, 8],
      ],
      marks: [],
    } as never
    sent.alignments[0].sentences = [[0, 1, 0, 2]]
    const { host } = await opened(undefined, sent)
    const first = host.querySelector('[data-block="0"] [data-sentence="0"]')
    touch(host, { on: first, at: 60_000 })
    touch(host, { on: first, at: 60_150 })
    const spans = host.querySelectorAll('.book-peek > span')
    expect([...spans].map((x) => x.textContent)).toEqual(['One. Two.'])
  })
})

/** `book`, with an image before its second block and one after its last in each edition. */
const figured = {
  ...book,
  editions: {
    en: {
      ...book.editions.en,
      figures: [
        { before: 1, image: 7, alt: 'a map' },
        { before: 6, image: 8, alt: 'the end' },
      ],
    },
    ko: {
      ...book.editions.ko,
      figures: [{ before: 3, image: 2, alt: '지도' }],
    },
  },
}

/**
 * `book` with a cover before its first block, a page of its own, a title
 * graphic after the cover, as an image-only title page holding more than one
 * image sends it, and a map after the first block.
 */
const covered = {
  ...book,
  editions: {
    ...book.editions,
    en: {
      ...book.editions.en,
      figures: [
        { before: 0, image: 3, alt: 'the cover', page: true },
        { before: 0, image: 4, alt: 'the title' },
        { before: 1, image: 7, alt: 'a map' },
      ],
    },
  },
}

/**
 * `book` with a plate set before chapter two's heading, `page` saying
 * whether it is sent as a page of its own; one that is not can still take a
 * page, as a picture a page high does.
 */
const plated = (page: boolean) => ({
  ...book,
  editions: {
    ...book.editions,
    en: {
      ...book.editions.en,
      figures: [{ before: 3, image: 5, alt: 'the plate', page }],
    },
  },
})

/** `covered` with only its cover, set in a web link. */
const linkedCover = {
  ...covered,
  editions: {
    ...covered.editions,
    en: {
      ...covered.editions.en,
      figures: [
        {
          before: 0,
          image: 3,
          alt: 'the cover',
          page: true,
          link: { url: 'https://y.org/', note: false },
        },
      ],
    },
  },
}

/**
 * `image` drawn from a picture `natural` px across and down into `box` on
 * the screen, as a browser draws it: by default `paging`'s whole page.
 */
function drawnInto(
  image: Element,
  [w, h]: [number, number],
  box = { left: 0, top: 0, width: 600, height: 800 },
) {
  Object.defineProperties(image, {
    naturalWidth: { value: w, configurable: true },
    naturalHeight: { value: h, configurable: true },
    getBoundingClientRect: {
      configurable: true,
      value: () => ({
        ...box,
        right: box.left + box.width,
        bottom: box.top + box.height,
      }),
    },
  })
}

/** The click the browser sends on `on` after a tap: `taken` where the tap cancelled it. */
function clickAfter(on: Element): 'taken' | 'followed' {
  const click = new MouseEvent('click', {
    bubbles: true,
    cancelable: true,
    detail: 1,
  })
  act(() => {
    on.dispatchEvent(click)
  })
  return click.defaultPrevented ? 'taken' : 'followed'
}

/** The images of `within`, by their source. */
const sources = (within: Element) =>
  [...within.querySelectorAll('img')].map((img) => img.getAttribute('src'))

describe('the flow a book’s text is drawn in', () => {
  // Rows compared, blocks otherwise; `figured`'s figures in the editions shown.
  it.each([
    ['plain, scrolled', 'scroll', false, [6, 2]],
    ['plain, paged', 'scroll', true, [6, 2]],
    ['compared, scrolled', 'compare', false, [4, 3]],
    ['compared, paged', 'compare', true, [4, 3]],
    ['interlinear, scrolled', 'interlinear', false, [6, 2]],
    ['interlinear, paged', 'interlinear', true, [6, 2]],
  ] as const)(
    'draws a book’s text inside one flow, scrolled and paged: %s',
    async (_, mode, paged, drawn) => {
      saveBookLayout({ mode, paged })
      if (paged) paging([0])
      const { host } = await opened(undefined, figured)
      const text = host.querySelector('.book-text') as HTMLElement
      expect(
        [...text.children].map((child) => [
          child.className,
          (child as HTMLElement).dataset.flow,
        ]),
      ).toEqual([['book-flow', '0']])
      const flow = text.firstElementChild as HTMLElement
      expect(
        ['[data-block]', '[data-figure]'].map(
          (items) => flow.querySelectorAll(items).length,
        ),
      ).toEqual(drawn)
    },
  )

  // One file of four blocks of 9,014 units each: under the budget at the
  // default line spacing, and past it at twice that, which halves it.
  it.each([
    ['the default', 1.6, ['0']],
    ['twice the default', 3.2, ['0', '2']],
  ] as const)(
    'cuts a long file paged by the line spacing the reader sets it at: %s',
    async (_, lineSpacing, firsts) => {
      const words = 'a'.repeat(9_000)
      const long = {
        title: 'Long',
        hub: 'en',
        editions: {
          en: {
            label: 'English',
            language: 'en',
            blocks: Array.from({ length: 4 }, () => ({
              text: words,
              heading: false,
              sentences: [[0, words.length]],
            })),
            document_starts: [0],
          },
        },
        alignments: [],
      }
      paged()
      localStorage.setItem(
        'taiyaku.prefs.book-text',
        JSON.stringify({ lineSpacing }),
      )
      paging([0, 0, 0, 0])
      const { host } = await opened(undefined, long)
      const flows = host.querySelectorAll('.book-text > .book-flow')
      expect(
        [...flows].map(
          (flow) =>
            (flow.firstElementChild as HTMLElement | null)?.dataset.block,
        ),
      ).toEqual(firsts)
    },
  )
})

describe('a book’s images between blocks', () => {
  it('draws a figure before the block it names, and after the last block', async () => {
    const { host } = await opened(undefined, figured)
    const flow = host.querySelector('.book-text > .book-flow') as HTMLElement
    const drawn = [...flow.children].map((child) =>
      child.tagName === 'FIGURE'
        ? child.querySelector('img')?.getAttribute('src')
        : (child as HTMLElement).dataset.block,
    )
    expect(drawn).toEqual([
      '0',
      bookImageUrl('w', 'en', 7),
      '1',
      '2',
      '3',
      '4',
      '5',
      bookImageUrl('w', 'en', 8),
    ])
    const figure = flow.querySelector('figure') as HTMLElement
    expect(figure.className).toBe('book-figure')
    expect(figure.dataset.block).toBeUndefined()
    expect(figure.dataset.line).toBeUndefined()
    expect(figure.querySelector('img')?.alt).toBe('a map')
  })

  it('takes the block after a figure at the top as the block at the top', async () => {
    const { host } = await opened(undefined, figured)
    vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(
      function (this: Element) {
        const block = (this as HTMLElement).dataset?.block
        return { top: 0, bottom: block === '0' ? -10 : 100 } as DOMRect
      },
    )
    press('p')
    expect(peeked(host)?.[0]).toBe('1')
  })

  it('takes the last block as the block at the top where only the figures after it are left', async () => {
    const { host } = await opened(undefined, figured)
    vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(
      function (this: Element) {
        const block = (this as HTMLElement).dataset?.block
        return { top: 0, bottom: block === undefined ? 100 : -10 } as DOMRect
      },
    )
    press('p')
    expect(peeked(host)?.[0]).toBe('5')
  })

  it('draws a figure, compared, only in its own edition’s column', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host } = await opened(undefined, figured)
    const column = (key: string) =>
      [...host.querySelectorAll(`[data-column="${key}"]`)].flatMap(sources)
    expect(column('en')).toEqual([
      bookImageUrl('w', 'en', 7),
      bookImageUrl('w', 'en', 8),
    ])
    expect(column('ko')).toEqual([bookImageUrl('w', 'ko', 2)])
    const rows = [...host.querySelectorAll('.book-row')]
    expect(rows.map((row) => sources(row).length)).toEqual([0, 1, 1, 1])
    const enOfRow = (row: number) =>
      rows[row].querySelector('[data-column="en"]')
    expect(enOfRow(1)?.firstElementChild?.tagName).toBe('FIGURE')
    expect(enOfRow(3)?.lastElementChild?.tagName).toBe('FIGURE')
    expect(
      rows[2].querySelector('[data-column="ko"]')?.firstElementChild?.tagName,
    ).toBe('FIGURE')
  })

  it('opens a figure tapped full size, the bars left as they were, until Escape', async () => {
    const { host } = await opened(undefined, figured)
    touch(host, { on: host.querySelector('.book-figure img') })
    const full = host.querySelector<HTMLDialogElement>(
      'dialog.book-figure-full',
    )
    expect(full?.open).toBe(true)
    expect(full?.querySelector('img')?.getAttribute('src')).toBe(
      bookImageUrl('w', 'en', 7),
    )
    expect(full?.querySelector('img')?.alt).toBe('a map')
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    press('Escape')
    expect(host.querySelector('dialog')).toBeNull()
  })

  it.each([
    ['unset', undefined, 'true'],
    ['on', true, 'true'],
    ['off', false, undefined],
  ])(
    'lets a figure opened full size grow past its own size as the comic reader’s upscale-to-fit setting says, %s',
    async (_, upscaleToFit, upscale) => {
      if (upscaleToFit !== undefined) {
        localStorage.setItem(
          'taiyaku.prefs.fit',
          JSON.stringify({ upscaleToFit }),
        )
      }
      const { host } = await opened(undefined, figured)
      touch(host, { on: host.querySelector('.book-figure img') })
      expect(
        host.querySelector<HTMLElement>('dialog.book-figure-full')?.dataset
          .upscale,
      ).toBe(upscale)
    },
  )

  it('marks a figure sent as a page of its own as a page image, and no other', async () => {
    // jsdom has no `scrollTo`, which opening the book at its cover calls.
    Element.prototype.scrollTo = vi.fn()
    const { host } = await opened(undefined, covered)
    const [cover, title, map] =
      host.querySelectorAll<HTMLElement>('.book-figure')
    expect(cover.querySelector('img')?.alt).toBe('the cover')
    expect(cover.dataset.pageImage).toBe('true')
    expect(title.dataset.pageImage).toBeUndefined()
    expect(map.dataset.pageImage).toBeUndefined()
  })

  it.each([
    ['unset', undefined, 'true'],
    ['on', true, 'true'],
    ['off', false, undefined],
  ])(
    'lets a page image grow past its own size as the comic reader’s upscale-to-fit setting says, %s',
    async (_, upscaleToFit, upscale) => {
      if (upscaleToFit !== undefined) {
        localStorage.setItem(
          'taiyaku.prefs.fit',
          JSON.stringify({ upscaleToFit }),
        )
      }
      Element.prototype.scrollTo = vi.fn()
      const { host } = await opened(undefined, covered)
      expect(
        host.querySelector<HTMLElement>('.book-text')?.dataset.upscale,
      ).toBe(upscale)
    },
  )

  it('turns a paged book’s page on a tap on a page image’s outer thirds, and shows or hides the bars from its middle, opening nothing', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened(undefined, covered)
    const cover = host.querySelector('[data-page-image] img') as Element
    // Its picture the whole page, so every tap here is on it.
    drawnInto(cover, [600, 800])
    const bars = () => host.querySelector('.reader-top-bar') !== null
    const full = () => host.querySelector('dialog.book-figure-full')
    touch(host, { on: cover, x: 500 })
    expect([page(), bars(), full()]).toEqual([1, false, null])
    touch(host, { on: cover, x: 100 })
    expect([page(), bars(), full()]).toEqual([0, false, null])
    touch(host, { on: cover, x: 300 })
    expect([page(), bars(), full()]).toEqual([0, true, null])
    touch(host, { on: cover, x: 300 })
    expect([page(), bars(), full()]).toEqual([0, false, null])
  })

  it('takes the click of a tap that turns the page from a page image set in a web link, a mouse’s too, and leaves one on its middle to the link', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened(undefined, linkedCover)
    const cover = host.querySelector('[data-page-image] img') as Element
    expect(cover.closest('a')?.target).toBe('_blank')
    drawnInto(cover, [600, 800])
    const clicked = () => clickAfter(cover)
    touch(host, { on: cover, x: 500, by: 'mouse' })
    expect(clicked()).toBe('taken')
    expect(page()).toBe(1)
    touch(host, { on: cover, x: 100, by: 'touch' })
    expect(clicked()).toBe('taken')
    expect(page()).toBe(0)
    touch(host, { on: cover, x: 300, by: 'mouse' })
    expect(clicked()).toBe('followed')
    expect(page()).toBe(0)
    expect(host.querySelector('dialog.book-figure-full')).toBeNull()
  })

  it('with the look-up mode on, turns the page at once from a tap on a linked page image’s outer thirds and leaves one on its middle to the link, looking nothing up', async () => {
    paged()
    localStorage.setItem('taiyaku.prefs.lookup', JSON.stringify({ on: true }))
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host, fetch } = await opened(undefined, linkedCover)
    const cover = host.querySelector('[data-page-image] img') as Element
    drawnInto(cover, [600, 800])
    const clicked = () => clickAfter(cover)
    touch(host, { on: cover, x: 500 }, false)
    expect(page()).toBe(1)
    expect(clicked()).toBe('taken')
    touch(host, { on: cover, x: 100 }, false)
    expect(page()).toBe(0)
    touch(host, { on: cover, x: 300, by: 'mouse' })
    expect(clicked()).toBe('followed')
    expect(page()).toBe(0)
    await land()
    expect(
      fetch.mock.calls.some(([url]) =>
        String(url).startsWith('/api/dictionary/'),
      ),
    ).toBe(false)
  })

  it('shows or hides the bars from a tap on a paged page image’s middle third, on its picture or beside it, and opens nothing', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened(undefined, covered)
    const cover = host.querySelector('[data-page-image] img') as Element
    // A wide picture, drawn across the page from 300 px down to 500.
    drawnInto(cover, [600, 200])
    const bars = () => host.querySelector('.reader-top-bar') !== null
    const full = () => host.querySelector('dialog.book-figure-full')
    // Above it, on the figure, as where the image is drawn its own size.
    touch(host, { on: cover.closest('figure'), x: 300, y: 100 })
    expect([bars(), full(), page()]).toEqual([true, null, 0])
    touch(host, { on: cover, x: 300, y: 400 })
    expect([bars(), full(), page()]).toEqual([false, null, 0])
    // Below it, on the image, as where the image is drawn the page's size.
    touch(host, { on: cover, x: 300, y: 700 })
    expect([bars(), full(), page()]).toEqual([true, null, 0])
    touch(host, { on: cover, x: 300, y: 400 })
    expect([bars(), full(), page()]).toEqual([false, null, 0])
  })

  it('follows the link from a tap on the picture of a paged page image set in a web link, and shows or hides the bars from one beside a tall picture', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened(undefined, linkedCover)
    const cover = host.querySelector('[data-page-image] img') as Element
    // A tall picture, drawn down the page from 250 px across to 350.
    drawnInto(cover, [100, 800])
    const bars = () => host.querySelector('.reader-top-bar') !== null
    touch(host, { on: cover, x: 210, y: 400, by: 'mouse' })
    expect([clickAfter(cover), bars(), page()]).toEqual(['taken', true, 0])
    touch(host, { on: cover, x: 390, y: 400, by: 'touch' })
    expect([clickAfter(cover), bars(), page()]).toEqual(['taken', false, 0])
    touch(host, { on: cover, x: 300, y: 400, by: 'mouse' })
    expect([clickAfter(cover), bars(), page()]).toEqual(['followed', false, 0])
    expect(host.querySelector('dialog.book-figure-full')).toBeNull()
  })

  it('opens a page image full size from a tap on it in a scrolled book, drawn or not, on its picture or beside it', async () => {
    Element.prototype.scrollTo = vi.fn()
    const { host } = await opened(undefined, covered)
    const cover = host.querySelector('[data-page-image] img') as Element
    const shown = () =>
      host.querySelector('dialog.book-figure-full img')?.getAttribute('alt')
    touch(host, { on: cover, x: 300 })
    expect(shown()).toBe('the cover')
    press('Escape')
    expect(host.querySelector('dialog')).toBeNull()
    // A wide picture, drawn across the page from 300 px down to 500, tapped
    // above it, where paged the tap would be the page's, and then on it.
    drawnInto(cover, [600, 200])
    touch(host, { on: cover, x: 300, y: 100 })
    expect(shown()).toBe('the cover')
    press('Escape')
    touch(host, { on: cover, x: 300, y: 400 })
    expect(shown()).toBe('the cover')
  })

  it.each([
    ['', covered],
    [', set in a web link', linkedCover],
  ])(
    'shows or hides the bars from a tap on the middle of a paged page image not drawn yet%s',
    async (_, sent) => {
      paged()
      paging([0, 0, 1, 1, 2, 2])
      const { host } = await opened(undefined, sent)
      const cover = host.querySelector('[data-page-image] img') as Element
      touch(host, { on: cover, x: 300, by: 'mouse' })
      expect([
        clickAfter(cover),
        host.querySelector('.reader-top-bar') !== null,
        host.querySelector('dialog.book-figure-full'),
      ]).toEqual(['taken', true, null])
    },
  )

  it('takes the click of a tap beside the picture of a paged page image set in a web link, a mouse’s too, and shows or hides the bars, and leaves one on the picture to the link', async () => {
    paged()
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened(undefined, linkedCover)
    const cover = host.querySelector('[data-page-image] img') as Element
    const link = cover.closest('a') as Element
    drawnInto(cover, [600, 200])
    const bars = () => host.querySelector('.reader-top-bar') !== null
    touch(host, { on: cover, x: 300, y: 100, by: 'mouse' })
    expect([clickAfter(cover), bars(), page()]).toEqual(['taken', true, 0])
    touch(host, { on: link, x: 300, y: 700, by: 'touch' })
    expect([clickAfter(link), bars(), page()]).toEqual(['taken', false, 0])
    touch(host, { on: cover, x: 300, y: 400, by: 'mouse' })
    expect([clickAfter(cover), bars(), page()]).toEqual(['followed', false, 0])
  })

  it('opens a page image full size from a tap on its outer thirds when compared, where it is drawn as any figure', async () => {
    saveBookLayout({ mode: 'compare', paged: true })
    const page = paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened(undefined, covered)
    expect(
      host.querySelector('.book-text')?.hasAttribute('data-compared'),
    ).toBe(true)
    touch(host, { on: host.querySelector('[data-page-image] img'), x: 500 })
    expect(page()).toBe(0)
    expect(
      host.querySelector('dialog.book-figure-full img')?.getAttribute('alt'),
    ).toBe('the cover')
  })

  it('opens a paged book afresh on the page of the cover set before its first block, not on the title’s after it', async () => {
    paged()
    const page = paging([2, 2, 3, 3, 4, 4], 0, [0, 1, 2])
    await opened(undefined, covered)
    expect(page()).toBe(0)
  })

  it('reads page 1 of the first chapter on the cover a paged book opens on afresh, its first block a heading, not page 0', async () => {
    paged()
    // The cover alone on page 0; the title and chapter one from page 1 to
    // page 2, where chapter two starts.
    const page = paging([1, 1, 2, 2, 3, 3], 0, [0, 1, 1])
    const { host } = await opened(undefined, covered)
    expect(page()).toBe(0)
    touch(host, { x: 300 })
    expect(readout(host)).toBe(
      'page 1 of 4 · <1m read · CHAPTER ONE · page 1 of 3',
    )
  })

  it('opens a scrolled book afresh at the top of the cover set before its first block, not at the title after it or the block', async () => {
    Element.prototype.scrollTo = vi.fn()
    // The title drawn below the cover; anything else measured as jsdom does.
    const measured = Element.prototype.getBoundingClientRect
    vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(
      function (this: Element) {
        const alt = this.querySelector(':scope > img')?.getAttribute('alt')
        return alt === 'the title'
          ? ({ top: 300, bottom: 400 } as DOMRect)
          : measured.call(this)
      },
    )
    await opened(undefined, covered)
    expect(scrolledTo()).toEqual([])
    expect(Element.prototype.scrollTo).toHaveBeenCalledWith({ top: 0 })
  })

  it.each([
    ['a page image', true],
    ['a figure not sent as a page', false],
  ])(
    'goes from the contents to the page of a chapter’s heading, not to %s set before it',
    async (_, page) => {
      paged()
      // Chapter one on pages 0 and 1, the plate alone on page 2, and chapter
      // two's heading on page 3. The plate's page is the chapter's first
      // (`pagesOf`), so the heading's reads page 2 of the chapter.
      const shown = paging([0, 0, 1, 3, 3, 4], 0, [2])
      const { host } = await opened(undefined, plated(page))
      press('t')
      const entries = host.querySelectorAll<HTMLElement>(
        '[aria-label="Contents"] li button',
      )
      expect(entries[1]?.textContent).toBe('CHAPTER TWO · The End')
      act(() => entries[1]?.click())
      expect(shown()).toBe(3)
      press('t')
      press('Tab')
      expect(readout(host)).toBe(
        'page 4 of 5 · <1m read · The End · page 2 of 3',
      )
    },
  )

  it('leaves the bars as they were on a figure tapped just after a tap on the text', async () => {
    const { host } = await opened(undefined, figured)
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const at = later()
    touch(host, { at }, false)
    touch(host, { on: host.querySelector('.book-figure img'), at: at + 100 })
    act(() => vi.advanceTimersByTime(1000))
    vi.useRealTimers()
    expect(host.querySelector('dialog.book-figure-full')).not.toBeNull()
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })

  it('closes the full-size figure on a tap beside it, not on the image', async () => {
    const { host } = await opened(undefined, figured)
    touch(host, { on: host.querySelector('.book-figure img') })
    const full = () => host.querySelector('dialog.book-figure-full')
    const image = full()?.querySelector('img') ?? null
    // Drawn, its picture filling its box, so every tap on it is on the picture.
    drawnInto(image as Element, [600, 800])
    touch(host, { on: image })
    act(() => image?.click())
    expect(full()).not.toBeNull()
    touch(host, { on: full() })
    act(() => (full() as HTMLElement).click())
    expect(full()).toBeNull()
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })

  it('keeps the full-size figure open when the tap that opened it clicks on it, as a touch screen’s does', async () => {
    const { host } = await opened(undefined, figured)
    touch(host, { on: host.querySelector('.book-figure img') })
    const full = () => host.querySelector('dialog.book-figure-full')
    act(() => (full() as HTMLElement).click())
    expect(full()).not.toBeNull()
  })

  it('goes back to the reader’s place, paged, when an image before it loads, and not for one after', async () => {
    paged()
    paging([0, 1, 2, 3, 4, 5])
    const { host } = await opened({ edition: 'en', slot: 4 }, figured)
    const scrolls = vi.mocked(Element.prototype.scrollTo)
    scrolls.mockClear()
    const [before, after] = host.querySelectorAll('.book-figure img')
    act(() => {
      after.dispatchEvent(new Event('load'))
    })
    expect(scrolls).not.toHaveBeenCalled()
    act(() => {
      before.dispatchEvent(new Event('load'))
    })
    expect(scrolls.mock.calls).toEqual([[{ left: 4 * 600 }]])
  })

  describe('the pages counted again, paged, as an image after the reader’s place loads or fails', () => {
    /**
     * `book` with a plate in chapter one, before block 2, and a figure closing
     * the book: each its words' pages, and the figures', as drawn before any
     * image loads.
     */
    const recounted = {
      ...book,
      editions: {
        en: {
          ...book.editions.en,
          figures: [
            { before: 2, image: 7, alt: 'a plate' },
            { before: 6, image: 8, alt: 'the end' },
          ],
        },
      },
      alignments: [],
    }

    /** Each image of the text loaded, and the frame its count waits for drawn. */
    async function loads(...images: Element[]) {
      await act(async () => {
        for (const image of images) image.dispatchEvent(new Event('load'))
        await new Promise((done) => requestAnimationFrame(done))
      })
    }

    it('counts the pages of the book and of its chapter again, and leaves the page shown, for a figure in the chapter read', async () => {
      paged()
      // Chapter one on pages 0 and 1, the plate on page 1 with block 2.
      const pages: (number | [number, number])[] = [0, 0, 1, 2, 3, 3]
      const figures = [1, 3]
      const page = paging(pages, 0, figures)
      const { host } = await opened(undefined, recounted)
      touch(host, { x: 300 })
      expect(readout(host)).toBe(
        'page 1 of 4 · <1m read · CHAPTER ONE · page 1 of 2',
      )
      const scrolls = vi.mocked(Element.prototype.scrollTo)
      scrolls.mockClear()
      // The plate loaded at its size takes a page of its own, and pushes
      // block 2 and all after it a page on.
      pages.splice(0, pages.length, 0, 0, 2, 3, 4, 4)
      figures.splice(0, figures.length, 1, 4)
      await loads(host.querySelectorAll('.book-figure img')[0])
      expect(scrolls).not.toHaveBeenCalled()
      expect(page()).toBe(0)
      expect(readout(host)).toBe(
        'page 1 of 5 · <1m read · CHAPTER ONE · page 1 of 3',
      )
    })

    it('counts a page the figure closing the book adds to the book and to its last chapter, on the book’s last page', async () => {
      paged()
      const figures = [1, 3]
      const page = paging([0, 0, 1, 2, 3, 3], 0, figures)
      const { host } = await opened({ edition: 'en', slot: 5 }, recounted)
      expect(page()).toBe(3)
      touch(host, { x: 300 })
      expect(readout(host)).toBe(
        'page 4 of 4 · <1m read · The End · page 2 of 2',
      )
      // Chapter two's heading and The End's run on as one entry, from page 2.
      // Loaded, the figure no longer fits on the last page and opens one more.
      figures[1] = 4
      await loads(host.querySelectorAll('.book-figure img')[1])
      expect(page()).toBe(3)
      expect(readout(host)).toBe(
        'page 4 of 5 · <1m read · The End · page 2 of 3',
      )
    })

    it('counts by the chapter turned to where a page turn and the load come in the same frame', async () => {
      paged()
      const figures = [1, 3]
      const page = paging([0, 0, 1, 2, 3, 3], 0, figures)
      const { host } = await opened(undefined, recounted)
      touch(host, { x: 300 })
      const text = host.querySelector('.book-text') as HTMLElement
      // The figure closing the book loads, and the reader turns to chapter
      // two's first page, before the frame the count waits for: the count is
      // the new chapter's, and not the one the reader has left.
      figures[1] = 4
      await act(async () => {
        host
          .querySelectorAll('.book-figure img')[1]
          .dispatchEvent(new Event('load'))
        text.scrollTo({ left: 2 * 600 })
        await new Promise((done) => requestAnimationFrame(done))
      })
      expect(page()).toBe(2)
      expect(readout(host)).toBe(
        'page 3 of 5 · <1m read · The End · page 1 of 3',
      )
    })

    it('still goes back to the place for a figure before it, loaded in the same frame as one after it', async () => {
      paged()
      const pages: (number | [number, number])[] = [0, 1, 2, 3, 4, 5]
      const figures = [1, 5]
      const page = paging(pages, 0, figures)
      const { host } = await opened({ edition: 'en', slot: 4 }, recounted)
      expect(page()).toBe(4)
      touch(host, { x: 300 })
      const scrolls = vi.mocked(Element.prototype.scrollTo)
      scrolls.mockClear()
      // The plate, before the place, moves block 4 a page on; the reader is
      // taken back to it, and the count is the one the move made.
      pages.splice(0, pages.length, 0, 1, 3, 4, 5, 6)
      figures.splice(0, figures.length, 2, 6)
      const [before, after] = host.querySelectorAll('.book-figure img')
      await loads(after, before)
      expect(scrolls.mock.calls).toEqual([[{ left: 5 * 600 }]])
      expect(page()).toBe(5)
      expect(readout(host)).toBe(
        'page 6 of 7 · <1m read · The End · page 2 of 3',
      )
    })

    it('counts the pages again for a figure in the chapter read whose image fails, and leaves the page shown', async () => {
      paged()
      const pages: (number | [number, number])[] = [0, 0, 1, 2, 3, 3]
      const figures = [1, 3]
      const page = paging(pages, 0, figures)
      const { host } = await opened(undefined, recounted)
      touch(host, { x: 300 })
      const scrolls = vi.mocked(Element.prototype.scrollTo)
      scrolls.mockClear()
      // A broken image is drawn at another size, here one that takes a page
      // of its own and pushes block 2 and all after it a page on.
      pages.splice(0, pages.length, 0, 0, 2, 3, 4, 4)
      figures.splice(0, figures.length, 1, 4)
      await act(async () => {
        host
          .querySelectorAll('.book-figure img')[0]
          .dispatchEvent(new Event('error'))
        await new Promise((done) => requestAnimationFrame(done))
      })
      expect(scrolls).not.toHaveBeenCalled()
      expect(page()).toBe(0)
      expect(readout(host)).toBe(
        'page 1 of 5 · <1m read · CHAPTER ONE · page 1 of 3',
      )
    })

    it('still saves the place a turn lands on where a figure after it loads before the frame the save waits for', async () => {
      paged()
      const figures = [1, 3]
      const page = paging([0, 0, 1, 2, 3, 3], 0, figures)
      const { host, puts } = await opened(undefined, recounted)
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      press('PageDown')
      expect(page()).toBe(1)
      // The count waits for a frame of its own: taking the save's would
      // lose the turn's place.
      figures[1] = 4
      act(() => {
        host
          .querySelectorAll('.book-figure img')[1]
          .dispatchEvent(new Event('load'))
      })
      await savedProgress()
      expect(puts).toEqual([
        expect.objectContaining({ edition: 'en', slot: 2 }),
      ])
      touch(host, { x: 300 })
      expect(readout(host)).toBe(
        'page 2 of 5 · <1m read · CHAPTER ONE · page 2 of 2',
      )
    })

    it('counts the pages again for a figure `/book` sizes whose image fails, as WebKit draws it at another size', async () => {
      paged()
      const pages: (number | [number, number])[] = [0, 0, 1, 2, 3, 3]
      const figures = [1, 3]
      const page = paging(pages, 0, figures)
      const [plate, end] = recounted.editions.en.figures
      const sized = {
        ...recounted,
        editions: {
          en: {
            ...recounted.editions.en,
            figures: [{ ...plate, width: 600, height: 800 }, end],
          },
        },
      }
      const { host } = await opened(undefined, sized)
      const image = host.querySelectorAll('.book-figure img')[0]
      // Given its size, so its `load` keeps its box and counts nothing.
      expect(image.getAttribute('width')).toBe('600')
      touch(host, { x: 300 })
      const scrolls = vi.mocked(Element.prototype.scrollTo)
      scrolls.mockClear()
      pages.splice(0, pages.length, 0, 0, 2, 3, 4, 4)
      figures.splice(0, figures.length, 1, 4)
      await act(async () => {
        image.dispatchEvent(new Event('error'))
        await new Promise((done) => requestAnimationFrame(done))
      })
      expect(scrolls).not.toHaveBeenCalled()
      expect(page()).toBe(0)
      expect(readout(host)).toBe(
        'page 1 of 5 · <1m read · CHAPTER ONE · page 1 of 3',
      )
    })

    it('counts by the block at the top of a book end put back, after a turn that goes nowhere', async () => {
      paged()
      // The whole book on its first page, so putting its end back scrolls
      // nothing, and a turn on, kept inside the text as a browser keeps it,
      // scrolls nothing either: no scroll counts the pages again before the
      // figure closing the book loads.
      const figures = [0, 0]
      const page = paging([0, 0, 0, 0, 0, 0], 0, figures)
      const unclamped = Element.prototype.scrollTo as (
        to: ScrollToOptions,
      ) => void
      Element.prototype.scrollTo = vi.fn(function (
        this: Element,
        to: ScrollToOptions,
      ) {
        const most = this.scrollWidth - this.clientWidth
        const left = Math.min(Math.max(to.left ?? 0, 0), most)
        unclamped.call(this, { ...to, left })
      }) as Element['scrollTo']
      vi.spyOn(Element.prototype, 'clientHeight', 'get').mockImplementation(
        function (this: Element) {
          return this.classList.contains('book-text') ? 800 : 0
        },
      )
      const revision = 'r1'
      const ending = {
        ...recounted,
        editions: {
          en: { ...recounted.editions.en, progress_revision: revision },
        },
      }
      // Saved at the end where block 5 opens the last page, as a narrower
      // screen lays the book out.
      const saved = { edition: 'en', slot: 5, end: { kind: 'epub', revision } }
      const { host } = await opened(saved, ending)
      touch(host, { x: 300 })
      // Counted by block 0, at the top of the page the end is on.
      expect(readout(host)).toBe(
        'page 1 of 1 · <1m read · CHAPTER ONE · page 1 of 1',
      )
      press('PageDown')
      expect(page()).toBe(0)
      figures[1] = 1
      await loads(host.querySelectorAll('.book-figure img')[1])
      expect(readout(host)).toBe(
        'page 1 of 2 · <1m read · CHAPTER ONE · page 1 of 1',
      )
    })

    it('counts once for images after the place that load in one frame', async () => {
      paged()
      const pages: (number | [number, number])[] = [0, 0, 1, 2, 3, 3]
      const figures = [1, 3]
      paging(pages, 0, figures)
      const { host } = await opened(undefined, recounted)
      touch(host, { x: 300 })
      // The plate takes a page of its own and the figure closing the book
      // one more: both counted by the one count.
      pages.splice(0, pages.length, 0, 0, 2, 3, 4, 4)
      figures.splice(0, figures.length, 1, 5)
      // The opening's own frame drawn first, so the frames asked for below
      // are the count's alone.
      await act(() => new Promise((done) => requestAnimationFrame(done)))
      const frames = vi.spyOn(window, 'requestAnimationFrame')
      const [plate, end] = host.querySelectorAll('.book-figure img')
      act(() => {
        plate.dispatchEvent(new Event('load'))
        end.dispatchEvent(new Event('load'))
      })
      // Each count lays the book out, so a second in the frame is waste.
      expect(frames).toHaveBeenCalledTimes(1)
      await act(() => new Promise((done) => requestAnimationFrame(done)))
      expect(readout(host)).toBe(
        'page 1 of 6 · <1m read · CHAPTER ONE · page 1 of 3',
      )
    })

    it('counts nothing once the reader is closed before the frame its count waits for', async () => {
      paged()
      const figures = [1, 3]
      paging([0, 0, 1, 2, 3, 3], 0, figures)
      const { host } = await opened(undefined, recounted)
      figures[1] = 4
      act(() => {
        host
          .querySelectorAll('.book-figure img')[1]
          .dispatchEvent(new Event('load'))
      })
      const text = host.querySelector('.book-text')
      const width = vi.mocked(
        Object.getOwnPropertyDescriptor(Element.prototype, 'scrollWidth')
          ?.get as () => number,
      )
      const measures = () =>
        width.mock.contexts.filter((measured) => measured === text).length
      const errors = vi.spyOn(console, 'error')
      unmount(host)
      const measured = measures()
      await act(() => new Promise((done) => requestAnimationFrame(done)))
      // The count's frame given back, nothing measures a text no longer shown.
      expect(measures()).toBe(measured)
      expect(errors).not.toHaveBeenCalled()
    })
  })

  it('leaves a scrolled reader to the browser when an image loads', async () => {
    const { host } = await opened({ edition: 'en', slot: 4 }, figured)
    vi.mocked(Element.prototype.scrollIntoView).mockClear()
    act(() => {
      host.querySelector('.book-figure img')?.dispatchEvent(new Event('load'))
    })
    expect(scrolledTo()).toEqual([])
  })
})

/**
 * `book`, its blocks linked: block 0 to a web page, block 1 to a footnote in
 * block 5, block 2 straight on to block 3, and the Korean block 1 to a
 * footnote in its own block 3.
 */
const linked = {
  ...book,
  editions: {
    en: {
      ...book.editions.en,
      blocks: book.editions.en.blocks.map((block, i) => {
        const marks = [
          [
            {
              kind: 'link',
              start: 8,
              end: 11,
              url: 'https://x.org/',
              note: false,
            },
          ],
          [{ kind: 'link', start: 1, end: 4, block: 5, note: true }],
          [{ kind: 'link', start: 0, end: 6, block: 3, note: false }],
          [],
          [],
          [{ kind: 'italic', start: 0, end: 4 }],
        ][i]
        return marks.length > 0 ? { ...block, marks } : block
      }),
    },
    ko: {
      ...book.editions.ko,
      blocks: book.editions.ko.blocks.map((block, i) =>
        i === 1
          ? {
              ...block,
              marks: [{ kind: 'link', start: 1, end: 3, block: 3, note: true }],
            }
          : block,
      ),
    },
  },
}

/** `book` with English's block 1 linking to its block 5. */
const linkingOn = {
  ...book,
  editions: {
    ...book.editions,
    en: {
      ...book.editions.en,
      blocks: book.editions.en.blocks.map((block, i) =>
        i === 1
          ? {
              ...block,
              marks: [
                { kind: 'link', start: 1, end: 5, block: 5, note: false },
              ],
            }
          : block,
      ),
    },
  },
}

/** `linked` with its footnote, English's block 5, linking to block 3. */
const linkingFromNote = {
  ...linked,
  editions: {
    ...linked.editions,
    en: {
      ...linked.editions.en,
      blocks: linked.editions.en.blocks.map((block, i) =>
        i === 5
          ? {
              ...block,
              marks: [
                { kind: 'italic', start: 0, end: 4 },
                { kind: 'link', start: 0, end: 4, block: 3, note: false },
              ],
            }
          : block,
      ),
    },
  },
}

/**
 * `linked` with its footnote, English's block 5, holding a reference to a
 * note in block 2, and a link to a block English does not have.
 */
const noteInNote = {
  ...linked,
  editions: {
    ...linked.editions,
    en: {
      ...linked.editions.en,
      blocks: linked.editions.en.blocks.map((block, i) =>
        i === 5
          ? {
              ...block,
              marks: [
                { kind: 'link', start: 0, end: 2, block: 2, note: true },
                { kind: 'link', start: 2, end: 4, block: 99, note: false },
              ],
            }
          : block,
      ),
    },
  },
}

/** The link drawn in block `block` of the text read. */
const linkIn = (host: HTMLElement, block: number) =>
  host.querySelector<HTMLElement>(`.book-text [data-block="${block}"] a`)

const footnote = (host: HTMLElement) =>
  host.querySelector<HTMLDialogElement>('dialog.book-footnote')

const backButton = (host: HTMLElement) =>
  [...host.querySelectorAll<HTMLElement>('.reader-bottom-bar button')].find(
    (b) => b.textContent === 'Back',
  )

/** An image set in the paragraph before its first word. */
const pictured = { kind: 'image', start: 0, end: 0, image: 4, alt: 'a map' }

/** `sent`, each edition named in `versions` with the image version the server sends beside it. */
function versioned<T extends { editions: Record<string, object> }>(
  sent: T,
  versions: Record<string, string>,
): T {
  return {
    ...sent,
    editions: Object.fromEntries(
      Object.entries(sent.editions).map(([key, edition]) => [
        key,
        key in versions
          ? { ...edition, image_version: versions[key] }
          : edition,
      ]),
    ),
  }
}

// Kept for good by the browser only at the address the server names the
// bytes by, so each image goes out at its own edition's version, whichever
// edition's text it is drawn beside; scrolled, no sooner than the reader
// nears it.
describe('a book’s images, at their edition’s version', () => {
  it('draws the figures and a block’s own image of the edition read at its version, lazily', async () => {
    const sent = versioned(
      {
        ...figured,
        editions: {
          ...figured.editions,
          en: {
            ...figured.editions.en,
            blocks: figured.editions.en.blocks.map((block, i) =>
              i === 2 ? { ...block, marks: [pictured] } : block,
            ),
          },
        },
      },
      { en: 'en-b1', ko: 'ko-b1' },
    )
    // A browser that anchors its scroll, which jsdom, having no
    // `CSS.supports`, does not say.
    vi.stubGlobal('CSS', { supports: () => true })
    const { host } = await opened(undefined, sent)
    const text = host.querySelector('.book-text') as HTMLElement
    expect(sources(text)).toEqual([
      '/api/works/w/en/book/images/7?v=en-b1',
      '/api/works/w/en/book/images/4?v=en-b1',
      '/api/works/w/en/book/images/8?v=en-b1',
    ])
    for (const image of text.querySelectorAll('img')) {
      expect(image.getAttribute('loading')).toBe('lazy')
      expect(image.getAttribute('decoding')).toBe('async')
    }
  })

  // Without scroll anchoring, each figure loading above the line read would
  // move the text, so a scrolled book asks for every image as it opens.
  it('asks for a scrolled book’s figures as it opens where the browser does not anchor its scroll', async () => {
    const asked: string[][] = []
    vi.stubGlobal('CSS', {
      supports: (property: string, value: string) => {
        asked.push([property, value])
        return property !== 'overflow-anchor'
      },
    })
    const { host } = await opened(
      undefined,
      versioned(figured, { en: 'en-b1' }),
    )
    const images = [
      ...(host.querySelector('.book-text')?.querySelectorAll('img') ?? []),
    ]
    expect([
      images.length > 0,
      images.map((image) => image.getAttribute('loading')),
      asked.some(([property]) => property === 'overflow-anchor'),
    ]).toEqual([true, images.map(() => 'eager'), true])
  })

  // Paged, the pages are counted from the images' sizes, so an image is asked
  // for as the book opens unless it is a figure whose box `/book` sizes, off
  // the opening page (`bookLazyFigures.browser.test.tsx`).
  it('asks for a paged book’s blocks’ images, its unsized figures and its opening page’s as it opens, and the rest as the reader nears them', async () => {
    paged()
    // A sized figure on the opening page, a sized one and block 2's own image
    // on the next, and a figure without a size on the last.
    paging([0, 0, 1, 1, 2, 2], 0, [0, 1, 2])
    const { host } = await opened(
      undefined,
      versioned(
        {
          ...figured,
          editions: {
            ...figured.editions,
            en: {
              ...figured.editions.en,
              blocks: figured.editions.en.blocks.map((block, i) =>
                i === 2 ? { ...block, marks: [pictured] } : block,
              ),
              figures: [
                { before: 1, image: 7, alt: 'a map', width: 400, height: 300 },
                {
                  before: 3,
                  image: 9,
                  alt: 'a plate',
                  width: 400,
                  height: 300,
                },
                { before: 6, image: 8, alt: 'the end' },
              ],
            },
          },
        },
        { en: 'en-b1' },
      ),
    )
    const images = [
      ...(host.querySelector('.book-text')?.querySelectorAll('img') ?? []),
    ]
    expect(
      images.map((image) => [
        image.getAttribute('src'),
        image.getAttribute('loading'),
      ]),
    ).toEqual([
      ['/api/works/w/en/book/images/7?v=en-b1', 'eager'],
      ['/api/works/w/en/book/images/4?v=en-b1', 'eager'],
      ['/api/works/w/en/book/images/9?v=en-b1', 'lazy'],
      ['/api/works/w/en/book/images/8?v=en-b1', 'eager'],
    ])
  })

  it('makes pending figures eager when switching from scrolling to page turning', async () => {
    vi.stubGlobal('CSS', { supports: () => true })
    paging([0, 0, 1, 1, 2, 2], 0, [0, 2])
    const { host } = await opened(undefined, figured)
    const images = () => [
      ...host.querySelectorAll<HTMLImageElement>('.book-text figure img'),
    ]
    const loading = () => images().map((image) => image.getAttribute('loading'))
    expect(images().map((image) => [image.alt, image.complete])).toEqual([
      ['a map', false],
      ['the end', false],
    ])
    expect(loading()).toEqual(['lazy', 'lazy'])

    touch(host, { x: 300 })
    const pageTurning = [
      ...host.querySelectorAll<HTMLButtonElement>(
        '[aria-label="Layout"] button',
      ),
    ].find((button) => button.textContent === 'Page turning')
    expect(pageTurning?.getAttribute('aria-pressed')).toBe('false')
    act(() => pageTurning?.click())
    expect(pageTurning?.getAttribute('aria-pressed')).toBe('true')
    await laidOut()
    expect(loading()).toEqual(['eager', 'eager'])
  })

  it('draws each compared column’s figures at that column’s version', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host } = await opened(
      undefined,
      versioned(figured, { en: 'en-b1', ko: 'ko-b1' }),
    )
    const column = (key: string) =>
      [...host.querySelectorAll(`[data-column="${key}"]`)].flatMap(sources)
    expect(column('en')).toEqual([
      '/api/works/w/en/book/images/7?v=en-b1',
      '/api/works/w/en/book/images/8?v=en-b1',
    ])
    expect(column('ko')).toEqual(['/api/works/w/ko/book/images/2?v=ko-b1'])
  })

  it('draws the next edition’s image in the interlinear line at that edition’s version', async () => {
    saveBookLayout({ mode: 'interlinear' })
    const { host } = await opened(
      undefined,
      versioned(twoEditions([pictured]), { en: 'en-b1', ja: 'ja-b1' }),
    )
    const line = host.querySelector('.book-interlinear') as HTMLElement
    expect(sources(line)).toEqual(['/api/works/w/ja/book/images/4?v=ja-b1'])
  })

  it('draws the next edition’s image in a peek at that edition’s version', async () => {
    const { host } = await opened(
      undefined,
      versioned(twoEditions([pictured]), { en: 'en-b1', ja: 'ja-b1' }),
    )
    scrolledPast(0)
    press('p')
    const peek = host.querySelector('.book-peek') as HTMLElement
    expect(sources(peek)).toEqual(['/api/works/w/ja/book/images/4?v=ja-b1'])
  })

  it('draws a footnote’s image at its edition’s version', async () => {
    const sent = versioned(
      {
        ...linked,
        editions: {
          ...linked.editions,
          en: {
            ...linked.editions.en,
            blocks: linked.editions.en.blocks.map((block, i) =>
              i === 5 ? { ...block, marks: [pictured] } : block,
            ),
          },
        },
      },
      { en: 'en-b1', ko: 'ko-b1' },
    )
    const { host } = await opened(undefined, sent)
    touch(host, { on: linkIn(host, 1) })
    expect(sources(footnote(host) as HTMLElement)).toEqual([
      '/api/works/w/en/book/images/4?v=en-b1',
    ])
  })
})

describe('a book’s links', () => {
  it('opens a footnote reference’s note in a popup on a tap, its marks drawn, the bars left as they were', async () => {
    const { host } = await opened(undefined, linked)
    touch(host, { on: linkIn(host, 1) })
    const popup = footnote(host)
    expect(popup?.open).toBe(true)
    expect(popup?.querySelector('.book-footnote-text')?.textContent).toBe(
      'Done.',
    )
    expect(popup?.querySelector('i')?.textContent).toBe('Done')
    expect(popup?.closest('.book-text')).toBeNull()
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })

  it('opens the note once on a double tap on its reference, and peeks nothing', async () => {
    const { host } = await opened(undefined, linked)
    const on = linkIn(host, 1)
    const at = later()
    touch(host, { on, at })
    touch(host, { on, at: at + 150 })
    expect(footnote(host)?.open).toBe(true)
    expect(host.querySelectorAll('dialog.book-footnote')).toHaveLength(1)
    expect(host.querySelector('.book-peek')).toBeNull()
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })

  it('closes the popup on Escape, and nothing else with it', async () => {
    const { host } = await opened(undefined, linked)
    tap(host)
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    touch(host, { on: linkIn(host, 1) })
    press('Escape')
    expect(footnote(host)).toBeNull()
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
  })

  it('closes the popup on a tap beside it', async () => {
    const { host } = await opened(undefined, linked)
    touch(host, { on: linkIn(host, 1) })
    expect(footnote(host)?.open).toBe(true)
    touch(host, { on: footnote(host) })
    act(() => footnote(host)?.click())
    expect(footnote(host)).toBeNull()
  })

  it('keeps the popup open when the tap that opened it clicks on it, as a touch screen’s does', async () => {
    const { host } = await opened(undefined, linked)
    touch(host, { on: linkIn(host, 1) })
    act(() => footnote(host)?.click())
    expect(footnote(host)?.open).toBe(true)
  })

  it('goes to the note from the popup, and Back returns to where the reader was, then goes', async () => {
    const { host } = await opened(undefined, linked)
    scrolledPast(1)
    touch(host, { on: linkIn(host, 1) })
    const go = [...(footnote(host)?.querySelectorAll('button') ?? [])].find(
      (b) => b.textContent === 'Go to note',
    )
    act(() => go?.click())
    expect(footnote(host)).toBeNull()
    expect(scrolledTo().at(-1)).toBe('5')
    expect(backButton(host)).toBeDefined()
    act(() => backButton(host)?.click())
    expect(scrolledTo().at(-1)).toBe('1')
    expect(backButton(host)).toBeUndefined()
  })

  it.each([
    ['a click', (on: HTMLElement) => on.click()],
    [
      'Enter',
      (on: HTMLElement) =>
        on.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Enter',
            bubbles: true,
            cancelable: true,
          }),
        ),
    ],
  ])(
    'follows an in-book link in a footnote’s note on %s, closing the popup, and Back returns to where the reader was',
    async (_, follow) => {
      const { host } = await opened(undefined, linkingFromNote)
      scrolledPast(1)
      touch(host, { on: linkIn(host, 1) })
      const inNote =
        footnote(host)?.querySelector<HTMLElement>('a[data-link-block]')
      expect(inNote?.dataset.linkBlock).toBe('3')
      act(() => {
        if (inNote) follow(inNote)
      })
      expect(footnote(host)).toBeNull()
      expect(scrolledTo().at(-1)).toBe('3')
      act(() => backButton(host)?.click())
      expect(scrolledTo().at(-1)).toBe('1')
      expect(backButton(host)).toBeUndefined()
    },
  )

  it('opens the note a reference in a footnote’s note names in the popup’s place, and keeps the popup on a link to no block', async () => {
    const { host } = await opened(undefined, noteInNote)
    touch(host, { on: linkIn(host, 1) })
    const links = () => [
      ...(footnote(host)?.querySelectorAll<HTMLElement>('a[data-link-block]') ??
        []),
    ]
    const before = scrolledTo().length
    act(() => links()[1]?.click())
    expect(footnote(host)?.open).toBe(true)
    expect(
      footnote(host)?.querySelector('.book-footnote-text')?.textContent,
    ).toBe('Done.')
    const first = footnote(host)
    act(() => links()[0]?.click())
    expect(host.querySelectorAll('dialog.book-footnote')).toHaveLength(1)
    expect(footnote(host)).not.toBe(first)
    expect(footnote(host)?.open).toBe(true)
    expect(
      footnote(host)?.querySelector('.book-footnote-text')?.textContent,
    ).toBe('Nobody.')
    expect(scrolledTo()).toHaveLength(before)
    expect(backButton(host)).toBeUndefined()
  })

  it('jumps straight on a tap on any other in-book link, with the same way back', async () => {
    const { host } = await opened(undefined, linked)
    scrolledPast(2)
    touch(host, { on: linkIn(host, 2) })
    expect(footnote(host)).toBeNull()
    expect(scrolledTo().at(-1)).toBe('3')
    act(() => backButton(host)?.click())
    expect(scrolledTo().at(-1)).toBe('2')
    expect(backButton(host)).toBeUndefined()
  })

  it('returns, compared and paged, to the page the link was followed from, not the first its row is on', async () => {
    paged('compare')
    // English's block 1, in a row that runs from page 0 to page 2, links to
    // block 5 on the last page.
    const page = paging([0, [0, 2], 2, 2])
    const { host } = await opened(undefined, linkingOn)
    press('ArrowRight')
    expect(page()).toBe(1)
    touch(host, { on: host.querySelector('[data-pick="left:1"] a') })
    expect(page()).toBe(2)
    act(() => backButton(host)?.click())
    expect(page()).toBe(1)
  })

  it('returns to the block a link was followed from, compared and paged, once paging is left before Back', async () => {
    paged('compare')
    const page = paging([0, [0, 2], 2, 2])
    const { host } = await opened(undefined, linkingOn)
    press('ArrowRight')
    expect(page()).toBe(1)
    touch(host, { on: host.querySelector('[data-pick="left:1"] a') })
    expect(page()).toBe(2)
    act(() => layoutButton(host, 'Page turning').click())
    await laidOut()
    vi.mocked(Element.prototype.scrollIntoView).mockClear()
    act(() => backButton(host)?.click())
    // Placed by the row holding block 1, not scrolled a third of the way into
    // it, which is how far into the row the page the link was on began.
    expect(scrolledTo()).toEqual(['1'])
  })

  it('returns to the block a link was followed from, scrolled, though compare is chosen before Back', async () => {
    const { host } = await opened(undefined, linked)
    // The screen starts a quarter into the first line of block 0.
    vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(
      () => ({ top: 0, bottom: 100, left: 0, right: 600 }) as DOMRect,
    )
    Object.defineProperty(Range.prototype, 'getClientRects', {
      configurable: true,
      value: () => [{ top: -5, bottom: 15, left: 0, right: 10 }],
    })
    onTestFinished(() => {
      Reflect.deleteProperty(Range.prototype, 'getClientRects')
    })
    host.querySelector<HTMLElement>('.book-text')!.scrollTo = vi.fn()
    touch(host, { on: linkIn(host, 2) })
    expect(scrolledTo().at(-1)).toBe('3')
    await layoutTo(host, 'Compare editions')
    act(() => backButton(host)?.click())
    // Placed by the row holding block 0, not by a fraction of a line's
    // height taken into a row's.
    expect(scrolledTo().at(-1)).toBe('0')
  })

  it('keeps the bars and Back up on a link tapped just after a tap on the text', async () => {
    const { host } = await opened(undefined, linked)
    scrolledPast(2)
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const at = later()
    touch(host, { at }, false)
    touch(host, { on: linkIn(host, 2), at: at + 100 })
    act(() => vi.advanceTimersByTime(1000))
    vi.useRealTimers()
    expect(scrolledTo().at(-1)).toBe('3')
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    expect(backButton(host)).toBeDefined()
  })

  it('closes an open panel on a jump, so nothing covers Back', async () => {
    const { host } = await opened(undefined, linked)
    press('t')
    expect(host.querySelector('[aria-label="Contents"]')).not.toBeNull()
    touch(host, { on: linkIn(host, 2) })
    expect(scrolledTo().at(-1)).toBe('3')
    expect(host.querySelector('[aria-label="Contents"]')).toBeNull()
    expect(backButton(host)).toBeDefined()
  })

  it('leaves a web link to the browser: no popup, no jump, the bars as they were', async () => {
    const { host } = await opened(undefined, linked)
    const link = host.querySelector<HTMLAnchorElement>(
      '.book-text [data-block="0"] a',
    )
    expect(link?.getAttribute('href')).toBe('https://x.org/')
    expect(link?.target).toBe('_blank')
    expect(link?.rel).toBe('noopener noreferrer')
    const before = scrolledTo().length
    const click = new MouseEvent('click', { bubbles: true, cancelable: true })
    touch(host, { on: link })
    act(() => {
      link?.dispatchEvent(click)
    })
    expect(click.defaultPrevented).toBe(false)
    expect(footnote(host)).toBeNull()
    expect(scrolledTo()).toHaveLength(before)
    expect(host.querySelector('.reader-top-bar')).toBeNull()
  })

  it('selects a link’s words for a highlight on a press past the slop, or held', async () => {
    const { host } = await opened(undefined, linked)
    const bar = () =>
      host.querySelector('[role="toolbar"][aria-label="Selection"]')
    select(host, 1, 1, 4)
    touch(host, { on: linkIn(host, 1), travel: 40 })
    expect(bar()).not.toBeNull()
    expect(footnote(host)).toBeNull()
    select(host, 1, 1, 4)
    touch(host, { on: linkIn(host, 1), held: 600 })
    expect(bar()).not.toBeNull()
    expect(footnote(host)).toBeNull()
  })

  it('opens a link’s note, compared, from its own column’s edition', async () => {
    saveBookLayout({ mode: 'compare' })
    const { host } = await opened(undefined, linked)
    touch(host, { on: host.querySelector('[data-column="ko"] a') })
    expect(
      footnote(host)?.querySelector('.book-footnote-text')?.textContent,
    ).toBe('아무도.')
    expect(
      footnote(host)
        ?.querySelector('.book-footnote-card')
        ?.getAttribute('lang'),
    ).toBe('ko')
  })

  it('makes an in-book link one a keyboard reaches and follows on Enter, with no address of its own', async () => {
    const { host } = await opened(undefined, linked)
    const link = linkIn(host, 1) as HTMLElement
    expect(link.getAttribute('href')).toBeNull()
    expect(link.getAttribute('role')).toBe('link')
    expect(link.tabIndex).toBe(0)
    act(() => {
      link.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }),
      )
    })
    expect(footnote(host)?.open).toBe(true)
  })

  it('keeps a note’s card on the screen when the window turns from tall to short under it', async () => {
    vi.stubGlobal('innerHeight', 800)
    const { host } = await opened(undefined, linked)
    vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(
      function (this: Element) {
        return (
          this.matches('a[data-link]')
            ? { left: 40, right: 60, top: 600, bottom: 620 }
            : { left: 0, right: 0, top: 0, bottom: 100 }
        ) as DOMRect
      },
    )
    touch(host, { on: linkIn(host, 1) })
    const card = () =>
      footnote(host)?.querySelector<HTMLElement>('.book-footnote-card')
    expect(card()?.style.bottom).toBe('204px')
    vi.stubGlobal('innerHeight', 400)
    act(() => {
      window.dispatchEvent(new Event('resize'))
    })
    const style = card()?.style as CSSStyleDeclaration
    expect(style.maxHeight).toBe('180px')
    const extent = style.top
      ? [Number.parseFloat(style.top), Number.parseFloat(style.top) + 180]
      : style.bottom
        ? [
            400 - Number.parseFloat(style.bottom) - 180,
            400 - Number.parseFloat(style.bottom),
          ]
        : [110, 290]
    expect(extent[0]).toBeGreaterThanOrEqual(0)
    expect(extent[1]).toBeLessThanOrEqual(400)
    vi.unstubAllGlobals()
  })
})

/**
 * `book`, its images set in links: block 0's to a web page, block 1's calling
 * the footnote in block 5, block 2's straight on to block 3; a figure before
 * block 4 going to block 3 too, and one after the last to a web page.
 */
const imagesLinked = {
  ...book,
  editions: {
    ...book.editions,
    en: {
      ...book.editions.en,
      blocks: book.editions.en.blocks.map((block, i) => {
        const link = [
          { url: 'https://x.org/', note: false },
          { block: 5, note: true },
          { block: 3, note: false },
        ][i]
        return link
          ? {
              ...block,
              marks: [
                { kind: 'image', start: 1, end: 1, image: 3, alt: 'go', link },
              ],
            }
          : block
      }),
      figures: [
        { before: 4, image: 7, alt: 'on', link: { block: 3, note: false } },
        {
          before: 6,
          image: 8,
          alt: 'out',
          link: { url: 'https://y.org/', note: false },
        },
      ],
    },
  },
}

/** The image drawn in block `block` of the text read. */
const imageIn = (host: HTMLElement, block: number) =>
  host.querySelector<HTMLElement>(`.book-text [data-block="${block}"] img`)

const fullFigure = (host: HTMLElement) =>
  host.querySelector('dialog.book-figure-full')

describe('a book’s images set in links', () => {
  it('jumps on a tap on an inline image set in an in-book link, with Back, and opens no figure', async () => {
    const { host } = await opened(undefined, imagesLinked)
    scrolledPast(2)
    touch(host, { on: imageIn(host, 2) })
    expect(fullFigure(host)).toBeNull()
    expect(scrolledTo().at(-1)).toBe('3')
    act(() => backButton(host)?.click())
    expect(scrolledTo().at(-1)).toBe('2')
  })

  it('opens the note an inline image calls as its reference', async () => {
    const { host } = await opened(undefined, imagesLinked)
    touch(host, { on: imageIn(host, 1) })
    expect(fullFigure(host)).toBeNull()
    expect(footnote(host)?.open).toBe(true)
    expect(
      footnote(host)?.querySelector('.book-footnote-text')?.textContent,
    ).toBe('Done.')
  })

  it('leaves an inline image linked to the web to the browser, in a new tab', async () => {
    const { host } = await opened(undefined, imagesLinked)
    const link = imageIn(host, 0)?.closest('a')
    expect(link?.getAttribute('href')).toBe('https://x.org/')
    expect(link?.target).toBe('_blank')
    const before = scrolledTo().length
    touch(host, { on: imageIn(host, 0) })
    expect(fullFigure(host)).toBeNull()
    expect(footnote(host)).toBeNull()
    expect(scrolledTo()).toHaveLength(before)
  })

  it('opens the note a figure calls as its reference mid-screen when the figure is taller than the screen', async () => {
    const { host } = await opened(undefined, {
      ...imagesLinked,
      editions: {
        ...imagesLinked.editions,
        en: {
          ...imagesLinked.editions.en,
          figures: [
            { before: 4, image: 7, alt: 'on', link: { block: 5, note: true } },
          ],
        },
      },
    })
    vi.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(
      function (this: Element) {
        return (
          this.closest('figure')
            ? { left: 0, right: 300, top: -100, bottom: innerHeight + 100 }
            : { left: 0, right: 0, top: 0, bottom: 0 }
        ) as DOMRect
      },
    )
    touch(host, { on: host.querySelector('.book-figure img') })
    expect(fullFigure(host)).toBeNull()
    expect(footnote(host)?.open).toBe(true)
    const card = footnote(host)?.querySelector<HTMLElement>(
      '.book-footnote-card',
    )
    expect(card?.textContent).toContain('Done.')
    expect(card?.dataset.placed).toBeUndefined()
    expect([card?.style.top, card?.style.bottom]).toEqual(['', ''])
  })

  it('names a link holding only an image with no alt text for where it goes', async () => {
    const sent = marked('abc', [
      {
        kind: 'image',
        start: 0,
        end: 0,
        image: 1,
        alt: '',
        link: { block: 0, note: true },
      },
      {
        kind: 'image',
        start: 1,
        end: 1,
        image: 2,
        alt: '',
        link: { url: 'https://www.x.org/about/us', note: false },
      },
      {
        kind: 'image',
        start: 2,
        end: 2,
        image: 3,
        alt: '',
        link: { block: 0, note: false },
      },
      {
        kind: 'image',
        start: 3,
        end: 3,
        image: 4,
        alt: 'a map',
        link: { block: 0, note: false },
      },
      {
        kind: 'image',
        start: 3,
        end: 3,
        image: 6,
        alt: '',
        link: { url: 'mailto:a@x.org', note: false },
      },
    ])
    const { host } = await opened(undefined, {
      ...sent,
      editions: {
        en: {
          ...sent.editions.en,
          figures: [
            { before: 1, image: 5, alt: '', link: { block: 0, note: false } },
          ],
        },
      },
    })
    const names = [...host.querySelectorAll('.book-text a')].map((a) => [
      a.querySelector('img')?.getAttribute('src'),
      a.getAttribute('aria-label'),
    ])
    expect(names).toEqual([
      [bookImageUrl('w', 'en', 1), 'Note'],
      [bookImageUrl('w', 'en', 2), 'x.org'],
      [bookImageUrl('w', 'en', 3), 'Linked passage'],
      [bookImageUrl('w', 'en', 4), null],
      [bookImageUrl('w', 'en', 6), 'mailto:a@x.org'],
      [bookImageUrl('w', 'en', 5), 'Linked passage'],
    ])
  })

  it('follows a figure set in a link, and leaves one linked to the web to the browser', async () => {
    const { host } = await opened(undefined, imagesLinked)
    scrolledPast(1)
    const [onward, out] = host.querySelectorAll('.book-figure img')
    expect(onward.getAttribute('alt')).toBe('on')
    expect(out.closest('a')?.getAttribute('href')).toBe('https://y.org/')
    expect(out.closest('a')?.target).toBe('_blank')
    const before = scrolledTo().length
    touch(host, { on: out })
    expect(fullFigure(host)).toBeNull()
    expect(scrolledTo()).toHaveLength(before)
    touch(host, { on: onward })
    expect(fullFigure(host)).toBeNull()
    expect(scrolledTo().at(-1)).toBe('3')
    expect(backButton(host)).toBeDefined()
  })
})

describe('sentences requiring general run construction', () => {
  it.each<{
    reason: string
    sentences?: [number, number][]
    text?: string
    marks?: Mark[]
    highlights?: Note[]
    found?: [number, number]
    upright?: boolean
    html: string
  }>([
    {
      reason: 'an empty sentence',
      sentences: [[1, 1]],
      html: '1<span data-sentence="4"></span>2abc',
    },
    {
      reason: 'overlap',
      sentences: [
        [0, 3],
        [2, 5],
      ],
      html: '<span data-sentence="4">12a</span><span data-sentence="5">abc</span>',
    },
    {
      reason: 'reordered sentences',
      sentences: [
        [2, 5],
        [0, 2],
      ],
      html: '12<span data-sentence="4">abc</span><span data-sentence="5">12</span>abc',
    },
    {
      reason: 'out-of-bounds limits',
      sentences: [[-1, 6]],
      html: '<span data-sentence="4">12abc</span>',
    },
    {
      reason: 'fractional limits',
      sentences: [[0.5, 2.5]],
      html: '<span data-sentence="4">12</span>abc',
    },
    {
      reason: 'a mark',
      marks: [{ kind: 'italic', start: 0, end: 2 }],
      html: '<span data-sentence="4"><i>12</i>abc</span>',
    },
    {
      reason: 'a highlight',
      highlights: [
        {
          id: 'highlight',
          edition: 'en',
          slot: 0,
          text: { start: 0, end: 2 },
          color: 'yellow',
          body: '',
          created: '1970-01-01T00:00:00.000Z',
          updated: '1970-01-01T00:00:00.000Z',
        },
      ],
      html: '<span data-sentence="4"><mark data-note="highlight">12</mark>abc</span>',
    },
    {
      reason: 'a search match',
      found: [2, 5],
      html: '<span data-sentence="4">12<mark class="book-found">abc</mark></span>',
    },
    {
      reason: 'upright text',
      upright: true,
      text: '12 ',
      sentences: [[0, 2]],
      html: '<span data-sentence="4"><span class="book-upright">12</span></span> ',
    },
  ])(
    'draws $reason with general runs',
    ({
      sentences = [[0, 5]],
      text = '12abc',
      marks,
      highlights = [],
      upright,
      found,
      html,
    }) => {
      const pieces = vi.spyOn(bookNotes, 'pieces')
      const host = mount(
        <Sentences
          block={{ text, heading: false, sentences, marks }}
          first={4}
          highlights={highlights}
          work="w"
          edition="en"
          furigana
          found={found}
          upright={upright}
        />,
      )
      expect(host.innerHTML.replace(/ style="[^"]*"/g, '')).toBe(html)
      expect(pieces).toHaveBeenCalledOnce()
    },
  )
})

describe('fullscreen', () => {
  function stubFullscreen() {
    const restores: (() => void)[] = []
    onTestFinished(() => {
      for (const restore of restores.splice(0).reverse()) restore()
    })
    const define = (
      target: object,
      key: string,
      descriptor: PropertyDescriptor,
    ) => {
      const hadOwn = Object.hasOwn(target, key)
      const prev = Object.getOwnPropertyDescriptor(target, key)
      Object.defineProperty(target, key, descriptor)
      restores.push(() => {
        if (hadOwn && prev) Object.defineProperty(target, key, prev)
        else Reflect.deleteProperty(target, key)
      })
    }

    let current: Element | null = null
    const requestFullscreen = vi.fn(() => {
      current = document.documentElement
      document.dispatchEvent(new Event('fullscreenchange'))
      return Promise.resolve()
    })
    const exitFullscreen = vi.fn(() => {
      current = null
      document.dispatchEvent(new Event('fullscreenchange'))
      return Promise.resolve()
    })

    define(document, 'fullscreenEnabled', {
      value: true,
      configurable: true,
      writable: true,
    })
    define(document, 'fullscreenElement', {
      get: () => current,
      configurable: true,
    })
    define(document, 'exitFullscreen', {
      value: exitFullscreen,
      configurable: true,
      writable: true,
    })
    define(document.documentElement, 'requestFullscreen', {
      value: requestFullscreen,
      configurable: true,
      writable: true,
    })

    return { requestFullscreen, exitFullscreen }
  }

  async function hostedBook(onStagingLayout?: () => void) {
    const { exitFullscreen } = stubFullscreen()
    const next = deferred<Response>()
    const { fetch } = server()
    vi.stubGlobal('fetch', async (url: string, init?: RequestInit) => {
      if (url === '/api/works/next/book') return next.promise
      if (url === '/api/works/next/notes') {
        return Response.json(
          { work: 'next', notes: [] },
          { headers: { etag: '"n0"' } },
        )
      }
      if (url === '/api/library/works/next')
        return Response.json({ series: null })
      return fetch(url, init)
    })
    Element.prototype.scrollIntoView = vi.fn()
    const router = (
      <MemoryRouter initialEntries={['/', '/book/w']}>
        <Routes>
          <Route path="/" element={<p>Library</p>} />
          <Route
            path="/book/:work"
            element={
              <ReaderSessionHost
                kind="book"
                draw={(props) => (
                  <div data-work={props.work}>
                    <BookReader {...props} />
                    {props.onVolumeTransition && (
                      <button
                        type="button"
                        data-start-handoff
                        onClick={() =>
                          props.onVolumeTransition?.({
                            direction: 'next',
                            hint: {
                              slug: 'next',
                              currentShortLabel: 'Vol. 1',
                              targetShortLabel: 'Vol. 2',
                              targetTitle: 'Next Book',
                            },
                            commitOutgoing: () => {},
                            bottomClearance: 0,
                          })
                        }
                      >
                        Start handoff
                      </button>
                    )}
                  </div>
                )}
              />
            }
          />
        </Routes>
      </MemoryRouter>
    )
    let onCommit: (() => void) | undefined
    const host = mount(
      <Profiler id="hosted book" onRender={() => onCommit?.()}>
        {router}
      </Profiler>,
    )
    await land()
    press('f')
    expect(document.fullscreenElement).toBe(document.documentElement)
    // The enclosing Profiler runs after the host's layout effects, before
    // passive cleanup. A key sent after act() would miss that interval.
    onCommit = () => {
      if (!host.querySelector('.reader-stage-hidden [data-work="next"]')) return
      onCommit = undefined
      onStagingLayout?.()
    }
    act(() =>
      host.querySelector<HTMLButtonElement>('[data-start-handoff]')!.click(),
    )
    expect(onCommit).toBeUndefined()
    return { host, next, exitFullscreen }
  }

  it('routes Escape to the handoff during the staging layout commit', async () => {
    const event = new KeyboardEvent('keydown', {
      key: 'Escape',
      cancelable: true,
    })
    const { host, exitFullscreen } = await hostedBook(() => {
      window.dispatchEvent(event)
    })
    await land()

    expect(event.defaultPrevented).toBe(true)
    expect(exitFullscreen).not.toHaveBeenCalled()
    expect(host.querySelector('[data-work="next"]')).toBeNull()
  })

  it('cancels a fullscreen handoff on Escape without exiting fullscreen', async () => {
    const { host, next, exitFullscreen } = await hostedBook()

    expect(press('Escape').defaultPrevented).toBe(true)
    expect(host.querySelector('[data-work="next"]')).toBeNull()
    expect(exitFullscreen).not.toHaveBeenCalled()
    next.resolve(Response.json({ ...book, title: 'Next Book' }))
    await land()
    expect(host.querySelector('[data-work="next"]')).toBeNull()
    expect(
      host.querySelector('[data-work="w"] [data-fullscreen]'),
    ).not.toBeNull()
  })

  it('keeps fullscreen after a staging failure and dismisses its dialog on Escape', async () => {
    const { host, next, exitFullscreen } = await hostedBook()
    next.resolve(new Response('missing', { status: 404 }))
    await land()

    const dialog = host.querySelector('[role="dialog"]')
    expect(dialog?.querySelector('h2')?.textContent).toBe(
      'Could not open Vol. 2',
    )
    expect(exitFullscreen).not.toHaveBeenCalled()
    expect(press('Escape').defaultPrevented).toBe(true)
    expect(host.querySelector('[role="dialog"]')).toBeNull()
    expect(exitFullscreen).not.toHaveBeenCalled()
    expect(
      host.querySelector('[data-work="w"] [data-fullscreen]'),
    ).not.toBeNull()
  })

  it('keeps fullscreen through promotion and exits it on leaving the reader', async () => {
    const { host, next, exitFullscreen } = await hostedBook()
    const incoming = host.querySelector('[data-work="next"]')
    next.resolve(Response.json({ ...book, title: 'Next Book' }))
    await land()

    expect(host.querySelector('[data-work="next"]')).toBe(incoming)
    expect(host.querySelector('[data-work="w"]')).toBeNull()
    expect(incoming?.querySelector('[data-fullscreen]')).not.toBeNull()
    expect(exitFullscreen).not.toHaveBeenCalled()

    press('Escape')
    expect(exitFullscreen).toHaveBeenCalledTimes(1)
    expect(incoming?.isConnected).toBe(true)
    press('f')
    expect(document.fullscreenElement).toBe(document.documentElement)
    press('L')
    expect(host.textContent).toBe('Library')
    expect(exitFullscreen).toHaveBeenCalledTimes(2)
    expect(document.fullscreenElement).toBeNull()
  })

  const topBarButton = (host: HTMLElement, name: string) =>
    [...host.querySelectorAll<HTMLElement>('.reader-top-bar button')].find(
      (b) => b.textContent === name,
    )

  const helpRows = (host: HTMLElement, heading: string) => {
    const section = [
      ...host.querySelectorAll('[aria-label="Keyboard help"] section'),
    ].find((s) => s.querySelector('h3')?.textContent === heading)
    if (!section) return undefined
    return [...section.querySelectorAll('dl > div')].map((row) => [
      row.querySelector('kbd')?.textContent,
      row.querySelector('dd')?.textContent,
    ])
  }

  it('toggles fullscreen with f and the TopBar button when supported', async () => {
    const { requestFullscreen, exitFullscreen } = stubFullscreen()
    const { host } = await opened()

    expect(press('f').defaultPrevented).toBe(true)
    expect(requestFullscreen).toHaveBeenCalledTimes(1)
    expect(press('f').defaultPrevented).toBe(true)
    expect(exitFullscreen).toHaveBeenCalledTimes(1)

    press('Tab')
    const enter = topBarButton(host, 'Enter fullscreen')
    expect(enter).toBeDefined()
    expect(enter?.getAttribute('aria-pressed')).toBe('false')
    expect(enter?.getAttribute('title')).toBe('Enter fullscreen (f)')

    act(() => enter?.click())
    expect(requestFullscreen).toHaveBeenCalledTimes(2)
    const exit = topBarButton(host, 'Exit fullscreen')
    expect(exit).toBeDefined()
    expect(exit?.getAttribute('aria-pressed')).toBe('true')
    expect(exit?.getAttribute('title')).toBe('Exit fullscreen (f)')

    act(() => exit?.click())
    expect(exitFullscreen).toHaveBeenCalledTimes(2)
    expect(
      topBarButton(host, 'Enter fullscreen')?.getAttribute('aria-pressed'),
    ).toBe('false')
  })

  it('lists f under Fullscreen and F under Layout in Help when supported', async () => {
    stubFullscreen()
    const { host } = await opened()

    press('?')
    const headings = [
      ...host.querySelectorAll('[aria-label="Keyboard help"] section > h3'),
    ].map((heading) => heading.textContent)
    expect(headings.slice(0, 2)).toEqual(['Reading', 'Fullscreen'])
    expect(helpRows(host, 'Fullscreen')).toEqual([
      ['f', 'enter or leave fullscreen'],
    ])
    expect(helpRows(host, 'Layout')).toEqual([
      ['F', 'two pages side by side, while page turning is on'],
    ])
  })

  it.each(['Search', 'Editions', 'Typeface'])(
    'exits fullscreen before Escape dismisses the focused %s control',
    async (control) => {
      stubFullscreen()
      const { host } = await opened()
      press('f')
      press('Tab')
      let target: HTMLElement | null
      if (control === 'Search') {
        press('/')
        target = host.querySelector('.book-search-box')
      } else if (control === 'Editions') {
        editionsOpened(host)
        target = host.querySelector('[role="menuitemradio"]')
      } else {
        press('s')
        const trigger = host.querySelector<HTMLButtonElement>(
          '.book-settings [aria-haspopup="listbox"]',
        )
        expect(trigger).not.toBeNull()
        act(() => trigger?.click())
        target = host.querySelector('[role="listbox"] [role="option"]')
      }
      if (!target) throw new Error(`missing ${control} control`)
      const focused = target
      act(() => focused.focus())
      expect(document.activeElement).toBe(focused)
      expect(document.fullscreenElement).toBe(document.documentElement)
      const pressEscape = () =>
        act(() => {
          focused.dispatchEvent(
            new KeyboardEvent('keydown', {
              key: 'Escape',
              bubbles: true,
              cancelable: true,
            }),
          )
        })
      pressEscape()
      expect(focused.isConnected).toBe(true)
      expect(document.activeElement).toBe(focused)
      expect(document.fullscreenElement).toBeNull()

      pressEscape()
      expect(focused.isConnected).toBe(false)
    },
  )

  it('exits fullscreen on Escape without closing Help, hiding bars, or leaving', async () => {
    const { exitFullscreen } = stubFullscreen()
    const { host, onLeave } = await opened()

    press('Tab')
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    press('?')
    expect(
      host.querySelector('[role="dialog"][aria-label="Keyboard help"]'),
    ).not.toBeNull()
    press('f')
    expect(document.fullscreenElement).toBe(document.documentElement)

    expect(press('Escape').defaultPrevented).toBe(true)
    expect(exitFullscreen).toHaveBeenCalledTimes(1)
    expect(document.fullscreenElement).toBeNull()
    expect(
      host.querySelector('[role="dialog"][aria-label="Keyboard help"]'),
    ).not.toBeNull()
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    expect(onLeave).not.toHaveBeenCalled()

    press('Escape')
    expect(
      host.querySelector('[role="dialog"][aria-label="Keyboard help"]'),
    ).toBeNull()
    expect(host.querySelector('.reader-top-bar')).not.toBeNull()
    expect(onLeave).not.toHaveBeenCalled()

    press('Escape')
    expect(host.querySelector('.reader-top-bar')).toBeNull()
    expect(onLeave).not.toHaveBeenCalled()

    press('Escape')
    expect(onLeave).toHaveBeenCalledOnce()
  })

  it('exits fullscreen on Escape before closing a full-size figure', async () => {
    const { exitFullscreen } = stubFullscreen()
    const { host } = await opened(undefined, figured)
    press('f')
    touch(host, { on: host.querySelector('.book-figure img') })
    expect(
      host.querySelector<HTMLDialogElement>('dialog.book-figure-full')?.open,
    ).toBe(true)
    expect(press('Escape').defaultPrevented).toBe(true)
    expect(exitFullscreen).toHaveBeenCalledTimes(1)
    expect(
      host.querySelector<HTMLDialogElement>('dialog.book-figure-full')?.open,
    ).toBe(true)
    press('Escape')
    expect(host.querySelector('dialog.book-figure-full')).toBeNull()
  })

  it('exits fullscreen on Escape before closing a footnote', async () => {
    const { exitFullscreen } = stubFullscreen()
    const { host } = await opened(undefined, linked)
    press('f')
    touch(host, { on: linkIn(host, 1) })
    expect(footnote(host)?.open).toBe(true)
    expect(press('Escape').defaultPrevented).toBe(true)
    expect(exitFullscreen).toHaveBeenCalledTimes(1)
    expect(footnote(host)?.open).toBe(true)
    press('Escape')
    expect(footnote(host)).toBeNull()
  })

  it('keeps F toggling Two pages while paged when fullscreen is supported', async () => {
    const { requestFullscreen } = stubFullscreen()
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const { host } = await opened()

    press('F')
    await laidOut()
    expect(host.querySelector<HTMLElement>('.book-text')?.dataset.spread).toBe(
      'true',
    )
    expect(requestFullscreen).not.toHaveBeenCalled()

    expect(press('f').defaultPrevented).toBe(true)
    expect(requestFullscreen).toHaveBeenCalledTimes(1)
    expect(host.querySelector<HTMLElement>('.book-text')?.dataset.spread).toBe(
      'true',
    )
  })

  it('omits the fullscreen button and Help section and leaves f unclaimed when unsupported', async () => {
    const { host } = await opened()

    press('Tab')
    expect(host.querySelector('.reader-fullscreen')).toBeNull()

    press('?')
    expect(helpRows(host, 'Fullscreen')).toBeUndefined()
    const keys = [
      ...host.querySelectorAll('[aria-label="Keyboard help"] kbd'),
    ].map((k) => k.textContent)
    expect(keys).not.toContain('f')
    press('Escape')

    expect(press('f').defaultPrevented).toBe(false)
  })
})

describe('a search match lit in a block', () => {
  it('draws .book-found around exactly the match, leaving selection offsets alone', () => {
    const block = {
      text: '坊ちゃんの話',
      sentences: [[0, 6]] as [number, number][],
      marks: [{ kind: 'italic', start: 1, end: 3 }],
    }
    const draw = (found?: [number, number]) =>
      mount(
        <div data-block="0">
          <span data-text>
            <Sentences
              block={block as never}
              first={0}
              highlights={[]}
              work="w"
              edition="en"
              furigana
              found={found}
            />
          </span>
        </div>,
      )
    const host = draw([1, 4])
    const lit = [...host.querySelectorAll('.book-found')]
    expect(lit.map((el) => el.textContent).join('')).toBe('ちゃん')
    expect(host.querySelector('[data-text]')?.textContent).toBe('坊ちゃんの話')
    // Characters `from` to `to` selected on whichever text nodes the
    // drawing split the words into, as `selectionIn` counts them.
    const selected = (on: HTMLElement, from: number, to: number) => {
      const nodes: Text[] = []
      const walker = document.createTreeWalker(
        on.querySelector('[data-text]') as Node,
        NodeFilter.SHOW_TEXT,
      )
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        nodes.push(node as Text)
      }
      const point = (at: number, end: boolean): [Text, number] => {
        let left = at
        for (const node of nodes) {
          if (end ? left <= node.length : left < node.length)
            return [node, left]
          left -= node.length
        }
        throw new Error(`no character ${at}`)
      }
      const range = document.createRange()
      range.setStart(...point(from, false))
      range.setEnd(...point(to, true))
      window.getSelection()?.removeAllRanges()
      window.getSelection()?.addRange(range)
      const got = bookNotes.selectionIn(on)?.range
      window.getSelection()?.removeAllRanges()
      return got
    }
    const plain = draw()
    // Inside the match, the match whole, from inside it on past it, from
    // before it into it, across it, after it, and before it.
    for (const [from, to] of [
      [2, 3],
      [1, 4],
      [2, 5],
      [0, 2],
      [0, 6],
      [4, 6],
      [0, 1],
    ]) {
      const want = { start: from, end: to }
      expect(selected(host, from, to), `lit, ${from} to ${to}`).toEqual(want)
      expect(selected(plain, from, to), `plain, ${from} to ${to}`).toEqual(want)
    }
  })
})

describe('checked position saves and conflict banner', () => {
  const SAVE_ID = /^[A-Za-z0-9_-]{1,64}$/
  const statusBanner = (host: HTMLElement) =>
    host.querySelector<HTMLElement>('.position-conflict-banner[role="status"]')
  const offerButton = (host: HTMLElement) =>
    host.querySelector<HTMLButtonElement>('.position-conflict-offer')
  const closeButton = (host: HTMLElement) =>
    host.querySelector<HTMLButtonElement>(
      '.position-conflict-banner button[aria-label="Close"]',
    )

  const percentBook = {
    title: 'Percent Book',
    hub: 'en',
    editions: {
      en: {
        label: 'English',
        language: 'en',
        progress_revision: 'rev-en',
        blocks: Array.from({ length: 4 }, (_, i) => ({
          text: `${i}`.repeat(10),
          heading: false,
          sentences: [[0, 10]],
        })),
      },
      ko: {
        label: 'Korean',
        language: 'ko',
        progress_revision: 'rev-ko',
        blocks: Array.from({ length: 4 }, (_, i) => ({
          text: `${i}`.repeat(10),
          heading: false,
          sentences: [[0, 10]],
        })),
      },
    },
    alignments: [
      {
        to: 'ko',
        links: [
          [0, 1, 0, 1],
          [1, 2, 1, 2],
          [2, 3, 2, 3],
          [3, 4, 3, 4],
        ],
        sentences: [
          [0, 1, 0, 1],
          [1, 2, 1, 2],
          [2, 3, 2, 3],
          [3, 4, 3, 4],
        ],
        pins: [],
      },
    ],
  }

  interface CheckedBookHarnessOpts {
    bookData?: {
      title: string
      hub: string
      editions: Record<string, (typeof percentBook)['editions']['en']>
      alignments: (typeof percentBook)['alignments']
    }
    getPositions?: () => Promise<Response>
    onPut?: (
      body: Record<string, unknown>,
      count: number,
    ) => Promise<Response> | Response
    detail?: Record<string, unknown>
    seriesWorks?: Record<string, unknown>[]
    props?: Partial<ComponentProps<typeof BookReader>>
    withRouter?: boolean
  }

  async function openCheckedBook(opts: CheckedBookHarnessOpts = {}) {
    clearBookPreload()
    const puts: Record<string, unknown>[] = []
    const bookData = opts.bookData ?? percentBook
    const fetchMock = vi.fn(async (url: string, init?: RequestInit) => {
      if (url === '/api/works/w/book') return Response.json(bookData)
      if (url === '/api/works/w/notes') {
        return Response.json(
          { work: 'w', notes: [] },
          { headers: { etag: '"n0"' } },
        )
      }
      if (url === '/api/library/works/w') {
        return Response.json(opts.detail ?? { series: null })
      }
      if (url.startsWith('/api/library/series/')) {
        return Response.json({
          series: {
            id: 7,
            title: 'The Books',
            works: opts.seriesWorks?.length ?? 2,
            editions: 4,
            aligned: 2,
            added: 0,
            unread: 2,
            cover: null,
            titles: [],
          },
          works: opts.seriesWorks ?? [],
        })
      }
      if (url === '/api/works/w/progress') {
        if (init?.method === 'PUT') {
          const body = JSON.parse(String(init.body)) as Record<string, unknown>
          puts.push(body)
          if (opts.onPut) return await opts.onPut(body, puts.length)
          return new Response(null, { status: 204 })
        }
        if (opts.getPositions) return await opts.getPositions()
        return new Response(null, { status: 204 })
      }
      return new Response(null, { status: 404 })
    })
    vi.stubGlobal('fetch', fetchMock)
    Element.prototype.scrollIntoView = vi.fn()
    const onLeave = vi.fn()
    let routerLocation = '/book/w'
    function LocationProbe() {
      routerLocation = useLocation().pathname
      return null
    }
    const readerEl = <BookReader work="w" onLeave={onLeave} {...opts.props} />
    const host = mount(
      opts.withRouter ? (
        <MemoryRouter initialEntries={['/book/w']}>
          {readerEl}
          <LocationProbe />
        </MemoryRouter>
      ) : (
        readerEl
      ),
    )
    await land()
    return {
      host,
      puts,
      fetchMock,
      onLeave,
      location: () => routerLocation,
    }
  }

  it('fetches getProgressPositions, degrades non-401 errors to knew {}, propagates 401, seeds resumed positions, handles endsOnOpening, and omits knew on old server', async () => {
    // 1. 401 Unauthenticated propagates: triggers whenSignedOut, does not open book or draw error.
    const signedOut = vi.fn()
    whenSignedOut(signedOut)
    onTestFinished(() => whenSignedOut(() => {}))
    const auth = await openCheckedBook({
      getPositions: async () => new Response('unauthorized', { status: 401 }),
    })
    expect(signedOut).toHaveBeenCalledTimes(1)
    expect(auth.host.querySelector('.book-failed')).toBeNull()
    expect(auth.host.querySelector('[data-block]')).toBeNull()
    unmount(auth.host)

    // 2. Non-401 GET failure degrades to [] -> knew: {} on first turn.
    paged()
    paging([0, 1, 2, 3])
    const failedGet = await openCheckedBook({
      getPositions: async () => new Response('down', { status: 503 }),
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(failedGet.puts).toHaveLength(1)
    expect(failedGet.puts[0]).toMatchObject({
      edition: 'en',
      slot: 1,
      knew: {},
    })
    expect(failedGet.puts[0].save).toMatch(SAVE_ID)
    unmount(failedGet.host)

    // 3. Resumed open seeds positions[0] and older; 204 updates confirmed id for next turn.
    paging([0, 1, 2, 3])
    const resumed = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 1, updated: 't2', save: 's-en-1' },
            { edition: 'ko', slot: 2, updated: 't1', save: 's-ko-2' },
          ] satisfies ServerPosition[],
        }),
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(resumed.puts).toHaveLength(1)
    const firstId = resumed.puts[0].save as string
    expect(firstId).toMatch(SAVE_ID)
    expect(resumed.puts[0].knew).toEqual({
      en: ['s-en-1'],
      ko: ['s-ko-2'],
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(resumed.puts).toHaveLength(2)
    expect(resumed.puts[1].knew).toEqual({
      en: [firstId],
      ko: ['s-ko-2'],
    })
    unmount(resumed.host)

    // 4. endsOnOpening seeds only positions on the opened last block.
    paging([0, 1, 2, 3])
    const endMatched = await openCheckedBook({
      props: { handoff: { landAtEnd: true } },
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 3, updated: 't2', save: 's-en-end' },
            { edition: 'ko', slot: 1, updated: 't1', save: 's-ko-old' },
          ] satisfies ServerPosition[],
        }),
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowLeft')
    await savedProgress()
    expect(endMatched.puts[0].knew).toEqual({ en: ['s-en-end'] })
    unmount(endMatched.host)

    paging([0, 1, 2, 3])
    const endMid = await openCheckedBook({
      props: { handoff: { landAtEnd: true } },
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 1, updated: 't2', save: 's-en-mid' },
          ] satisfies ServerPosition[],
        }),
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowLeft')
    await savedProgress()
    expect(endMid.puts[0].knew).toEqual({})
    unmount(endMid.host)

    // 5. Old server omitting save omits knew on PUT.
    paging([0, 1, 2, 3])
    const oldServer = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [{ edition: 'en', slot: 1, updated: 't1' }],
        }),
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(oldServer.puts[0].save).toMatch(SAVE_ID)
    expect('knew' in oldServer.puts[0]).toBe(false)
    expect('knew_clear' in oldServer.puts[0]).toBe(false)
  })

  it('seeds cleared from initial 200 empty progress, resends with updated cleared on 409, and passes cleared through conflict banner', async () => {
    paged()
    paging([0, 1, 2, 3])
    let call = 0
    const { host, puts } = await openCheckedBook({
      getPositions: async () => Response.json({ positions: [], cleared: 'c1' }),
      onPut: () => {
        call += 1
        if (call === 2) {
          return Response.json(
            { positions: [], cleared: 'c2' },
            { status: 409 },
          )
        }
        if (call === 4) {
          return Response.json(
            {
              positions: [
                { edition: 'en', slot: 3, updated: 't2', save: 's-post-c3' },
              ] satisfies ServerPosition[],
              cleared: 'c3',
            },
            { status: 409 },
          )
        }
        return new Response(null, { status: 204 })
      },
    })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(puts).toHaveLength(1)
    expect(puts[0]).toMatchObject({ knew: {}, knew_clear: 'c1' })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(puts).toHaveLength(3)
    expect(puts[1]).toMatchObject({ knew_clear: 'c1' })
    expect(puts[2]).toMatchObject({ knew: {}, knew_clear: 'c2' })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowLeft')
    await savedProgress()
    expect(statusBanner(host)).not.toBeNull()
    act(() => closeButton(host)!.click())
    await land()
    expect(statusBanner(host)).toBeNull()
    expect(puts).toHaveLength(5)
    expect(puts[4]).toMatchObject({
      knew: { en: ['s-post-c3'] },
      knew_clear: 'c3',
    })
  })

  it('409 acceptOnScreen records id without banner, and 409 cleared resends capped at 2 per turn', async () => {
    paged()
    paging([0, 1, 2, 3])
    let call = 0
    const { host, puts } = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        call += 1
        if (call === 1) {
          return Response.json(
            {
              positions: [
                { edition: 'en', slot: 1, updated: 't2', save: 's-screen-1' },
              ] satisfies ServerPosition[],
            },
            { status: 409 },
          )
        }
        return Response.json(
          { positions: [] satisfies ServerPosition[] },
          { status: 409 },
        )
      },
    })

    // First turn onto slot 1 gets 409 with slot 1 (already on screen) -> no banner, records id.
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(statusBanner(host)).toBeNull()
    expect(puts).toHaveLength(1)

    // Second turn sends recorded id in knew, gets empty 409s -> resends automatically capped at 2 retries (3 PUTs).
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(statusBanner(host)).toBeNull()
    expect(puts).toHaveLength(4)
    expect(puts[1].knew).toEqual({ en: ['s-screen-1'] })
    expect(puts[2].knew).toEqual({})
    expect(puts[3].knew).toEqual({})
  })

  it('sends book end without knew on first attempt and includes knew after 409 overtaken', async () => {
    paged()
    paging([0, 1, 2, 3])
    let attempt = 0
    const { host, puts } = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 3, updated: 't1', save: 's-en-3' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        attempt += 1
        if (attempt === 1) {
          return Response.json(
            {
              positions: [
                { edition: 'en', slot: 3, updated: 't1', save: 's-en-3' },
              ] satisfies ServerPosition[],
            },
            { status: 409 },
          )
        }
        return new Response(null, { status: 204 })
      },
    })
    layoutEnding(host)
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('PageDown')
    await savedProgress()

    expect(puts).toHaveLength(2)
    expect(puts[0]).toMatchObject({
      edition: 'en',
      slot: 3,
      end: { kind: 'epub', revision: 'rev-en' },
    })
    expect(puts[0].save).toMatch(SAVE_ID)
    expect('knew' in puts[0]).toBe(false)

    expect(puts[1]).toMatchObject({
      edition: 'en',
      slot: 3,
      end: { kind: 'epub', revision: 'rev-en' },
      knew: { en: ['s-en-3'] },
    })
    expect(puts[1].save).toMatch(SAVE_ID)
    expect(statusBanner(host)).toBeNull()
  })

  it('shows Continue from 75% on 409, cancels pending debounce, suppresses saves, and jumping sends 0 PUTs', async () => {
    paged()
    paging([0, 1, 2, 3])
    const pendingPut = deferred<Response>()
    onTestFinished(() =>
      pendingPut.resolve(new Response(null, { status: 204 })),
    )
    let callCount = 0
    const { host, puts } = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        callCount += 1
        return callCount === 1
          ? pendingPut.promise
          : new Response(null, { status: 204 })
      },
    })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(puts).toHaveLength(1)

    // Arm a second debounced save while the first save is still in flight.
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await act(() => new Promise((done) => requestAnimationFrame(done)))
    expect(puts).toHaveLength(1)

    await act(async () => {
      pendingPut.resolve(
        Response.json(
          {
            positions: [
              { edition: 'en', slot: 3, updated: 't2', save: 's-other-75' },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
      )
      await Promise.resolve()
    })
    await act(async () => {
      await Promise.resolve()
      await Promise.resolve()
    })

    expect(statusBanner(host)).not.toBeNull()
    expect(offerButton(host)?.textContent).toBe('Continue from 75%')

    // Pending debounce was cancelled and nothing saves while the banner stays open, even on resize reflow.
    act(() => window.dispatchEvent(new Event('resize')))
    await act(async () => vi.advanceTimersByTime(1500))
    vi.useRealTimers()
    await land()
    expect(puts).toHaveLength(1)

    // Clicking Continue jumps to block 3 without sending a PUT.
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    act(() => offerButton(host)!.click())
    await act(async () => {
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(statusBanner(host)).toBeNull()
    expect(host.querySelector('.book-text')?.scrollLeft).toBe(3 * 600)
    await act(async () => vi.advanceTimersByTime(1500))
    vi.useRealTimers()
    await land()
    expect(puts).toHaveLength(1)
  })

  it('opens finished offer in another book edition on last block with 0 PUTs and seeds restoreEnd', async () => {
    paged()
    paging([0, 1, 2, [3, 4]])
    const origRangeRects = Range.prototype.getClientRects
    const { host, puts } = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () =>
        Response.json(
          {
            positions: [
              {
                edition: 'ko',
                slot: 3,
                updated: 't2',
                save: 's-ko-fin',
                end: { kind: 'epub', revision: 'rev-ko' },
              },
              { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
    })
    const text = host.querySelector<HTMLElement>('.book-text')!
    Object.defineProperty(text, 'clientHeight', { value: 800 })
    Object.defineProperty(Range.prototype, 'getClientRects', {
      configurable: true,
      value(this: Range) {
        const block = this.startContainer.parentElement?.closest('[data-block]')
        const rects = block?.getClientRects()
        const line =
          rects && rects.length > 0 ? rects[rects.length - 1] : undefined
        return line ? [new DOMRect(line.left, 40, 10, 20)] : []
      },
    })
    onTestFinished(() => {
      Object.defineProperty(Range.prototype, 'getClientRects', {
        configurable: true,
        value: origRangeRects,
      })
    })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()

    expect(offerButton(host)?.textContent).toBe(
      'Finished on another device. Go to the last page',
    )

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    act(() => offerButton(host)!.click())
    await act(async () => {
      await Promise.resolve()
      await Promise.resolve()
    })

    expect(statusBanner(host)).toBeNull()
    expect(text.dataset.edition).toBe('ko')
    expect(text.scrollLeft).toBe(4 * 600)

    // Trigger resize reflow and pagehide; seeded restoreEnd keeps end page at 2400 with 0 extra PUTs.
    act(() => window.dispatchEvent(new Event('resize')))
    await act(async () => vi.advanceTimersByTime(1500))
    vi.useRealTimers()
    await land()
    expect(text.scrollLeft).toBe(4 * 600)
    act(() => window.dispatchEvent(new Event('pagehide')))
    await progressSaved()
    expect(puts).toHaveLength(1)
  })

  it('handles cross-kind comic finish and unavailable edition safely without crashing or saving', async () => {
    const comicFin = await openCheckedBook({
      withRouter: true,
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () =>
        Response.json(
          {
            positions: [
              {
                edition: 'raw-cbz',
                slot: 12,
                updated: 't2',
                save: 's-comic-fin',
                end: {
                  kind: 'comic',
                  at: { sha256: 'raw', nth: 0, page: 12 },
                },
              },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
    })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    scrolledPast(1)
    const text = comicFin.host.querySelector<HTMLElement>('.book-text')!
    act(() => {
      text.scrollTop = 100
      text.dispatchEvent(new Event('scroll'))
    })
    await savedProgress()

    expect(offerButton(comicFin.host)?.textContent).toBe(
      'Finished on another device. Go to the last page',
    )
    act(() => offerButton(comicFin.host)!.click())
    await land()
    expect(statusBanner(comicFin.host)).toBeNull()
    expect(comicFin.location()).toBe('/read/w')
    expect(comicFin.puts).toHaveLength(1)
    unmount(comicFin.host)

    const deletedFin = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () =>
        Response.json(
          {
            positions: [
              {
                edition: 'missing-epub',
                slot: 5,
                updated: 't2',
                save: 's-missing',
                end: { kind: 'epub', revision: 'rev-missing' },
              },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    scrolledPast(1)
    const deletedText =
      deletedFin.host.querySelector<HTMLElement>('.book-text')!
    act(() => {
      deletedText.scrollTop = 100
      deletedText.dispatchEvent(new Event('scroll'))
    })
    await savedProgress()
    act(() => offerButton(deletedFin.host)!.click())
    await land()
    expect(statusBanner(deletedFin.host)).toBeNull()
    expect(deletedText.dataset.edition).toBe('en')
    expect(deletedFin.puts).toHaveLength(1)
  })

  it('clicking Close sends current on-screen position with updated knew', async () => {
    paged()
    paging([0, 1, 2, 3])
    let call = 0
    const { host, puts } = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        call += 1
        return call === 1
          ? Response.json(
              {
                positions: [
                  { edition: 'en', slot: 3, updated: 't2', save: 's-other-75' },
                ] satisfies ServerPosition[],
              },
              { status: 409 },
            )
          : new Response(null, { status: 204 })
      },
    })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(offerButton(host)?.textContent).toBe('Continue from 75%')

    act(() => closeButton(host)!.click())
    await land()
    expect(statusBanner(host)).toBeNull()
    expect(puts).toHaveLength(2)
    expect(puts[1]).toMatchObject({
      edition: 'en',
      slot: 1,
      knew: { en: ['s-other-75'] },
    })
  })

  it('ignores held repeat keys while banner is open and closes and saves on a fresh key turn', async () => {
    paged()
    paging([0, 1, 2, 3])
    let call = 0
    const { host, puts } = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        call += 1
        return call === 1
          ? Response.json(
              {
                positions: [
                  { edition: 'en', slot: 3, updated: 't2', save: 's-other-75' },
                ] satisfies ServerPosition[],
              },
              { status: 409 },
            )
          : new Response(null, { status: 204 })
      },
    })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(statusBanner(host)).not.toBeNull()
    expect(host.querySelector('.book-text')?.scrollLeft).toBe(600)

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const repeat = press('ArrowRight', { repeat: true })
    expect(repeat.defaultPrevented).toBe(true)
    await act(async () => vi.advanceTimersByTime(1500))
    vi.useRealTimers()
    await land()
    expect(statusBanner(host)).not.toBeNull()
    expect(host.querySelector('.book-text')?.scrollLeft).toBe(600)
    expect(puts).toHaveLength(1)

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    expect(statusBanner(host)).toBeNull()
    expect(host.querySelector('.book-text')?.scrollLeft).toBe(1200)
    await savedProgress()
    expect(puts).toHaveLength(2)
    expect(puts[1]).toMatchObject({
      edition: 'en',
      slot: 2,
      knew: { en: ['s-other-75'] },
    })
  })

  it('moving to next volume closes banner and sends outgoing finish, and drops 409 settling after handoff or unmount silently', async () => {
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const pendingHandoff = deferred<Response>()
    onTestFinished(() =>
      pendingHandoff.resolve(new Response(null, { status: 204 })),
    )
    const { host, transition, puts, fetch } = await handoffReader({}, {
      edition: 'en',
      slot: 5,
      save: 's-en-5',
    } as StoredProgress)
    layoutEnding(host)

    // Make the first save stay in flight with a 409 conflict while turning off the end.
    fetch.mockImplementation(async (url, init) => {
      if (url === '/api/works/w/progress' && init?.method === 'PUT') {
        puts.push(JSON.parse(String(init.body)))
        if (puts.length === 1) {
          return Response.json(
            {
              positions: [
                { edition: 'en', slot: 0, updated: 't2', save: 's-other-0' },
              ] satisfies ServerPosition[],
            },
            { status: 409 },
          )
        }
        return new Response(null, { status: 204 })
      }
      return new Response(null, { status: 204 })
    })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('PageUp')
    await savedProgress()
    expect(statusBanner(host)).not.toBeNull()

    // Turning forward back to the end closes the banner, then arms and promotes the next volume cleanly.
    press('PageDown')
    press('PageDown')
    act(() => boundaryPill(host)?.click())
    expect(transition).toHaveBeenCalledTimes(1)
    act(() => transition.mock.calls[0][0].commitOutgoing())
    await progressSaved()
    expect(statusBanner(host)).toBeNull()
    expect(puts).toHaveLength(2)
    expect(puts[1]).toMatchObject({
      edition: 'en',
      slot: 4,
      end: { kind: 'epub', revision: 'the-served-revision' },
    })
    expect('knew' in (puts[1] as object)).toBe(false)
    unmount(host)

    // A pending debounced save armed before 409 offer is cancelled so arming boundary and promoting while the banner is still open does not flush it.
    clearBookPreload()
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const pendingBeforeFlush = deferred<Response>()
    onTestFinished(() =>
      pendingBeforeFlush.resolve(new Response(null, { status: 204 })),
    )
    const cancelFlush = await handoffReader({}, {
      edition: 'en',
      slot: 0,
      save: 's-en-0',
    } as StoredProgress)
    cancelFlush.fetch.mockImplementation(async (url, init) => {
      if (url === '/api/works/w/progress' && init?.method === 'PUT') {
        cancelFlush.puts.push(JSON.parse(String(init.body)))
        if (cancelFlush.puts.length === 1) return pendingBeforeFlush.promise
        return new Response(null, { status: 204 })
      }
      return new Response(null, { status: 204 })
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('PageDown')
    await savedProgress()
    expect(cancelFlush.puts).toHaveLength(1)

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('PageDown')
    await act(() => new Promise((done) => requestAnimationFrame(done)))
    await act(async () => {
      pendingBeforeFlush.resolve(
        Response.json(
          {
            positions: [
              { edition: 'en', slot: 0, updated: 't2', save: 's-other-cancel' },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
      )
      await Promise.resolve()
    })
    await act(async () => {
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(statusBanner(cancelFlush.host)).not.toBeNull()
    layoutEnding(cancelFlush.host)
    press('PageDown')
    act(() => boundaryPill(cancelFlush.host)?.click())
    act(() => cancelFlush.transition.mock.calls[0][0].commitOutgoing())
    await progressSaved()
    expect(cancelFlush.puts).toHaveLength(2)
    expect(cancelFlush.puts[1]).toMatchObject({
      edition: 'en',
      slot: 4,
      end: { kind: 'epub', revision: 'the-served-revision' },
    })
    unmount(cancelFlush.host)

    // 409 settling after handoff commit is dropped silently.
    clearBookPreload()
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const handoff2 = await handoffReader({}, {
      edition: 'en',
      slot: 5,
      save: 's-en-5',
    } as StoredProgress)
    layoutEnding(handoff2.host)
    handoff2.fetch.mockImplementation(async (url, init) => {
      if (url === '/api/works/w/progress' && init?.method === 'PUT') {
        handoff2.puts.push(JSON.parse(String(init.body)))
        if (handoff2.puts.length === 1) return pendingHandoff.promise
        return new Response(null, { status: 204 })
      }
      return new Response(null, { status: 204 })
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('PageUp')
    await savedProgress()
    expect(handoff2.puts).toHaveLength(1)
    press('PageDown')
    press('PageDown')
    act(() => boundaryPill(handoff2.host)?.click())
    act(() => handoff2.transition.mock.calls[0][0].commitOutgoing())
    await land()
    await act(async () => {
      pendingHandoff.resolve(
        Response.json(
          {
            positions: [
              { edition: 'en', slot: 0, updated: 't3', save: 's-late-handoff' },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
      )
      await Promise.resolve()
    })
    await progressSaved()
    expect(statusBanner(handoff2.host)).toBeNull()
    expect(handoff2.puts).toHaveLength(2)
    expect(handoff2.puts[1]).toMatchObject({
      edition: 'en',
      slot: 4,
      end: { kind: 'epub', revision: 'the-served-revision' },
    })
    unmount(handoff2.host)

    // 409 settling after unmount is dropped silently.
    paged()
    paging([0, 1, 2, 3])
    const pendingUnmount = deferred<Response>()
    onTestFinished(() =>
      pendingUnmount.resolve(new Response(null, { status: 204 })),
    )
    const unmounting = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => pendingUnmount.promise,
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(unmounting.puts).toHaveLength(1)
    unmount(unmounting.host)
    await act(async () => {
      pendingUnmount.resolve(
        Response.json(
          {
            positions: [
              { edition: 'en', slot: 3, updated: 't3', save: 's-late-unmount' },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
      )
      await Promise.resolve()
    })
    await land()
    expect(unmounting.puts).toHaveLength(1)
  })

  it('closing flush via pagehide or visibilitychange after an unanswered save includes its id in knew', async () => {
    paged()
    paging([0, 1, 2, 3])
    const unanswered1 = deferred<Response>()
    onTestFinished(() =>
      unanswered1.resolve(new Response(null, { status: 204 })),
    )
    let call = 0
    const first = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        call += 1
        return call === 1
          ? unanswered1.promise
          : new Response(null, { status: 204 })
      },
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(first.puts).toHaveLength(1)
    const firstId = first.puts[0].save as string

    press('ArrowRight')
    await act(() => new Promise((done) => requestAnimationFrame(done)))
    act(() => window.dispatchEvent(new Event('pagehide')))
    await land()
    expect(first.puts).toHaveLength(2)
    expect(first.puts[1].knew).toEqual({
      en: ['s-en-0', firstId],
    })
    unanswered1.resolve(new Response(null, { status: 204 }))
    await progressSaved()
    unmount(first.host)

    paging([0, 1, 2, 3])
    const unanswered2 = deferred<Response>()
    onTestFinished(() =>
      unanswered2.resolve(new Response(null, { status: 204 })),
    )
    let call2 = 0
    const second = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        call2 += 1
        return call2 === 1
          ? unanswered2.promise
          : new Response(null, { status: 204 })
      },
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(second.puts).toHaveLength(1)
    const secondFirstId = second.puts[0].save as string

    press('ArrowRight')
    await act(() => new Promise((done) => requestAnimationFrame(done)))
    const visSpy = vi
      .spyOn(document, 'visibilityState', 'get')
      .mockReturnValue('hidden')
    try {
      act(() => document.dispatchEvent(new Event('visibilitychange')))
    } finally {
      visSpy.mockRestore()
    }
    await land()
    expect(second.puts).toHaveLength(2)
    expect(second.puts[1].knew).toEqual({
      en: ['s-en-0', secondFirstId],
    })
  })

  it('ongoing scroll does not dismiss banner, while fresh scroll after settling closes it and saves', async () => {
    const pending409 = deferred<Response>()
    onTestFinished(() =>
      pending409.resolve(new Response(null, { status: 204 })),
    )
    let call = 0
    const { host, puts } = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        call += 1
        return call === 1
          ? pending409.promise
          : new Response(null, { status: 204 })
      },
    })
    const text = host.querySelector<HTMLElement>('.book-text')!
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    scrolledPast(1)
    act(() => {
      text.scrollTop = 100
      text.dispatchEvent(new Event('scroll'))
    })
    await savedProgress()
    expect(puts).toHaveLength(1)

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    scrolledPast(2)
    act(() => {
      text.scrollTop = 200
      text.dispatchEvent(new Event('scroll'))
    })
    await act(async () => {
      pending409.resolve(
        Response.json(
          {
            positions: [
              { edition: 'en', slot: 3, updated: 't2', save: 's-other-75' },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
      )
      await Promise.resolve()
    })
    await act(async () => {
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(statusBanner(host)).not.toBeNull()

    // Coasting scroll before settling does not dismiss banner or save.
    act(() => {
      text.scrollTop = 220
      text.dispatchEvent(new Event('scroll'))
    })
    await act(async () => vi.advanceTimersByTime(50))
    expect(statusBanner(host)).not.toBeNull()
    expect(puts).toHaveLength(1)

    // Settle scroll, then start a fresh scroll to block 2.
    act(() => text.dispatchEvent(new Event('scrollend')))
    await act(async () => {
      await Promise.resolve()
    })
    expect(statusBanner(host)).not.toBeNull()

    act(() => {
      text.scrollTop = 260
      text.dispatchEvent(new Event('scroll'))
    })
    expect(statusBanner(host)).toBeNull()
    await savedProgress()
    expect(puts).toHaveLength(2)
    expect(puts[1]).toMatchObject({
      edition: 'en',
      slot: 2,
      knew: { en: ['s-other-75'] },
    })
  })

  it('handles 409 acceptOnScreen on book end, ignore on later own save, drop on stale finish, and capped finish resends', async () => {
    // 1. acceptOnScreen when p.end matches book end on screen: no banner, seeds restoreEnd, records id.
    paged()
    paging([0, 1, 2, 3])
    let step = 0
    const endScreen = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 3, updated: 't1', save: 's-en-3' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        step += 1
        if (step === 1) {
          return Response.json(
            {
              positions: [
                {
                  edition: 'en',
                  slot: 3,
                  updated: 't2',
                  save: 's-other-end',
                  end: { kind: 'epub', revision: 'rev-en' },
                },
              ] satisfies ServerPosition[],
            },
            { status: 409 },
          )
        }
        return new Response(null, { status: 204 })
      },
    })
    layoutEnding(endScreen.host)
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('PageDown')
    await savedProgress()
    expect(statusBanner(endScreen.host)).toBeNull()
    expect(endScreen.puts).toHaveLength(1)

    // Seeded restoreEnd keeps resize and pagehide from re-saving.
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    act(() => window.dispatchEvent(new Event('resize')))
    await act(async () => vi.advanceTimersByTime(1500))
    vi.useRealTimers()
    await land()
    act(() => window.dispatchEvent(new Event('pagehide')))
    await progressSaved()
    expect(endScreen.puts).toHaveLength(1)

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowLeft')
    await savedProgress()
    expect(endScreen.puts).toHaveLength(2)
    expect(endScreen.puts[1].knew).toEqual({ en: ['s-other-end'] })
    unmount(endScreen.host)

    // 2. ignore when 409 returns a later own save id, and drop on a non-newest finish.
    paging([0, 1, 2, 3])
    const pendingFirst = deferred<Response>()
    const pendingFinish = deferred<Response>()
    onTestFinished(() => {
      pendingFirst.resolve(new Response(null, { status: 204 }))
      pendingFinish.resolve(new Response(null, { status: 204 }))
    })
    let callIdx = 0
    const ordering = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        callIdx += 1
        if (callIdx === 1) return pendingFirst.promise
        if (callIdx === 3) return pendingFinish.promise
        return new Response(null, { status: 204 })
      },
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    const firstOwnId = ordering.puts[0].save as string

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    const secondOwnId = ordering.puts[1].save as string

    await act(async () => {
      pendingFirst.resolve(
        Response.json(
          {
            positions: [
              { edition: 'en', slot: 2, updated: 't2', save: secondOwnId },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
      )
      await Promise.resolve()
    })
    await land()
    expect(statusBanner(ordering.host)).toBeNull()

    layoutEnding(ordering.host)
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('PageDown')
    await savedProgress()
    expect(ordering.puts).toHaveLength(3)
    expect(firstOwnId).toMatch(SAVE_ID)

    // Supersede the in-flight finish with another turn, then settle the finish with empty 409 -> drop.
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowLeft')
    await savedProgress()
    expect(ordering.puts).toHaveLength(4)

    await act(async () => {
      pendingFinish.resolve(
        Response.json(
          { positions: [] satisfies ServerPosition[] },
          { status: 409 },
        ),
      )
      await Promise.resolve()
    })
    await land()
    expect(statusBanner(ordering.host)).toBeNull()
    expect(ordering.puts).toHaveLength(4)
    unmount(ordering.host)

    // 3. Capped resends on overtaken finish clear unconfirmed finish after MAX_CONFLICT_RESENDS (2).
    paging([0, 1, 2, 3])
    const capped = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () =>
        Response.json(
          {
            positions: [
              { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
    })
    layoutEnding(capped.host)
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('PageDown')
    await savedProgress()
    expect(capped.puts).toHaveLength(3)
    expect(statusBanner(capped.host)).toBeNull()
  })

  it('deduplicates identical 409 offers, recovers from PUT errors, dismisses finish banner with end, and opens comic finish via detail.editions', async () => {
    const errSpy = vi.spyOn(console, 'error').mockImplementation(() => {})
    onTestFinished(() => errSpy.mockRestore())

    // 1. Two in-flight saves return the same 409 offer -> deduplicated banner, then Close at book end sends end + hits 503 catch.
    paged()
    paging([0, 1, 2, 3])
    const dup1 = deferred<Response>()
    const dup2 = deferred<Response>()
    onTestFinished(() => {
      dup1.resolve(new Response(null, { status: 204 }))
      dup2.resolve(new Response(null, { status: 204 }))
    })
    let putNum = 0
    const dup = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        putNum += 1
        if (putNum === 1) return dup1.promise
        if (putNum === 2) return dup2.promise
        return new Response('down', { status: 503 })
      },
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(dup.puts).toHaveLength(2)

    const dupAnswer: ServerPosition[] = [
      { edition: 'en', slot: 0, updated: 't2', save: 's-other-dup' },
    ]
    await act(async () => {
      dup1.resolve(Response.json({ positions: dupAnswer }, { status: 409 }))
      await Promise.resolve()
    })
    await act(async () => {
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(offerButton(dup.host)?.textContent).toBe('Continue from 0%')

    await act(async () => {
      dup2.resolve(Response.json({ positions: dupAnswer }, { status: 409 }))
      await Promise.resolve()
    })
    await act(async () => {
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(dup.host.querySelectorAll('.position-conflict-banner')).toHaveLength(
      1,
    )

    act(() => closeButton(dup.host)!.click())
    await land()
    expect(statusBanner(dup.host)).toBeNull()
    expect(dup.puts).toHaveLength(3)
    expect(dup.puts[2]).toMatchObject({
      edition: 'en',
      slot: 2,
      knew: { en: ['s-other-dup'] },
    })
    expect(errSpy).toHaveBeenCalledTimes(1)
    unmount(dup.host)

    // 2. Dismissing banner at book end includes end in the retry PUT.
    paging([0, 1, 2, 3])
    let finDismissStep = 0
    const finDismiss = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 3, updated: 't1', save: 's-en-3' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        finDismissStep += 1
        if (finDismissStep === 1) {
          return Response.json(
            {
              positions: [
                {
                  edition: 'en',
                  slot: 1,
                  updated: 't2',
                  save: 's-other-end-dismiss',
                },
              ] satisfies ServerPosition[],
            },
            { status: 409 },
          )
        }
        return new Response(null, { status: 204 })
      },
    })
    layoutEnding(finDismiss.host)
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('PageDown')
    await savedProgress()
    expect(offerButton(finDismiss.host)?.textContent).toBe('Continue from 25%')
    act(() => closeButton(finDismiss.host)!.click())
    await land()
    expect(statusBanner(finDismiss.host)).toBeNull()
    expect(finDismiss.puts).toHaveLength(2)
    expect(finDismiss.puts[1]).toMatchObject({
      edition: 'en',
      slot: 3,
      end: { kind: 'epub', revision: 'rev-en' },
      knew: { en: ['s-other-end-dismiss'] },
    })
    unmount(finDismiss.host)

    // 3. Non-book edition detected from detail.editions navigates to /read/w cleanly.
    const detailComic = await openCheckedBook({
      withRouter: true,
      detail: {
        series: null,
        editions: [
          {
            key: 'raw-cbz',
            label: 'Raw',
            members: 1,
            pages: 12,
            missing: 0,
            book: false,
            cover: null,
          },
        ],
      },
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () =>
        Response.json(
          {
            positions: [
              {
                edition: 'raw-cbz',
                slot: 12,
                updated: 't2',
                save: 's-cbz-detail',
                end: { kind: 'epub', revision: 'rev-other' },
              },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
    })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    scrolledPast(1)
    const text = detailComic.host.querySelector<HTMLElement>('.book-text')!
    act(() => {
      text.scrollTop = 100
      text.dispatchEvent(new Event('scroll'))
    })
    await savedProgress()
    act(() => offerButton(detailComic.host)!.click())
    await land()
    expect(detailComic.location()).toBe('/read/w')
  })

  it('finish refused with acceptOnScreen against a non-finish server position clears unconfirmed finish so confirmVolume sends outgoing finish', async () => {
    clearBookPreload()
    paged()
    paging([0, 0, 1, 1, 2, 2])
    const { host, transition, puts, fetch } = await handoffReader({}, {
      edition: 'en',
      slot: 2,
      save: 's-en-2',
    } as StoredProgress)
    layoutEnding(host)

    fetch.mockImplementation(async (url, init) => {
      if (url === '/api/works/w/progress' && init?.method === 'PUT') {
        puts.push(JSON.parse(String(init.body)))
        if (puts.length === 1) {
          return Response.json(
            {
              positions: [
                {
                  edition: 'en',
                  slot: 4,
                  updated: 't2',
                  save: 's-nonfinish-4',
                },
              ] satisfies ServerPosition[],
            },
            { status: 409 },
          )
        }
        return new Response(null, { status: 204 })
      }
      return new Response(null, { status: 204 })
    })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('PageDown')
    await savedProgress()
    expect(statusBanner(host)).toBeNull()
    expect(puts).toHaveLength(1)
    expect(puts[0]).toMatchObject({
      edition: 'en',
      slot: 4,
      end: { kind: 'epub', revision: 'the-served-revision' },
    })

    press('PageDown')
    act(() => boundaryPill(host)?.click())
    expect(transition).toHaveBeenCalledTimes(1)
    act(() => transition.mock.calls[0][0].commitOutgoing())
    await progressSaved()
    expect(puts).toHaveLength(2)
    expect(puts[1]).toMatchObject({
      edition: 'en',
      slot: 4,
      end: { kind: 'epub', revision: 'the-served-revision' },
    })
    expect('knew' in (puts[1] as object)).toBe(false)
  })

  it('activating Accept or Close on the conflict banner restores focus to .book-text rather than dropping to body', async () => {
    paged()
    paging([0, 1, 2, 3])
    let step = 0
    const { host } = await openCheckedBook({
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        step += 1
        if (step <= 2) {
          return Response.json(
            {
              positions: [
                {
                  edition: 'en',
                  slot: step === 1 ? 3 : 1,
                  updated: `t${step + 1}`,
                  save: `s-other-${step}`,
                },
              ] satisfies ServerPosition[],
            },
            { status: 409 },
          )
        }
        return new Response(null, { status: 204 })
      },
    })
    const bookText = host.querySelector<HTMLElement>('.book-text')!

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    const accept = offerButton(host)!
    expect(accept).not.toBeNull()
    act(() => accept.focus())
    expect(document.activeElement).toBe(accept)
    act(() => accept.click())
    await land()
    expect(statusBanner(host)).toBeNull()
    expect(document.activeElement).toBe(bookText)
    expect(document.activeElement).not.toBe(document.body)

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowLeft')
    await savedProgress()
    const close = closeButton(host)!
    expect(close).not.toBeNull()
    act(() => close.focus())
    expect(document.activeElement).toBe(close)
    act(() => close.click())
    await land()
    expect(statusBanner(host)).toBeNull()
    expect(document.activeElement).toBe(bookText)
    expect(document.activeElement).not.toBe(document.body)
  })

  it('shows cross-edition non-finish book offer with label, jumps with 0 extra PUTs, and carries refused id on dismiss', async () => {
    const labeledBook = {
      ...percentBook,
      editions: {
        en: percentBook.editions.en,
        raw: { ...percentBook.editions.ko, label: 'Japanese' },
      },
      alignments: [{ ...percentBook.alignments[0], to: 'raw' }],
    }
    paged()
    paging([0, 1, 2, 3])
    const acceptRun = await openCheckedBook({
      bookData: labeledBook,
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () =>
        Response.json(
          {
            positions: [
              { edition: 'raw', slot: 3, updated: 't2', save: 's-raw-75' },
              { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
    })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(offerButton(acceptRun.host)?.textContent).toBe(
      'Continue from 75% (Japanese)',
    )
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    act(() => offerButton(acceptRun.host)!.click())
    await act(async () => {
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(statusBanner(acceptRun.host)).toBeNull()
    const acceptText = acceptRun.host.querySelector<HTMLElement>('.book-text')!
    expect(acceptText.dataset.edition).toBe('raw')
    expect(acceptText.scrollLeft).toBe(3 * 600)
    await act(async () => vi.advanceTimersByTime(1500))
    vi.useRealTimers()
    await land()
    expect(acceptRun.puts).toHaveLength(1)
    unmount(acceptRun.host)

    paged()
    paging([0, 1, 2, 3])
    let putCount = 0
    const dismissRun = await openCheckedBook({
      bookData: labeledBook,
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () => {
        putCount += 1
        if (putCount === 1) {
          return Response.json(
            {
              positions: [
                { edition: 'raw', slot: 3, updated: 't2', save: 's-raw-75' },
                { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
              ] satisfies ServerPosition[],
            },
            { status: 409 },
          )
        }
        return new Response(null, { status: 204 })
      },
    })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(offerButton(dismissRun.host)?.textContent).toBe(
      'Continue from 75% (Japanese)',
    )
    act(() => closeButton(dismissRun.host)!.click())
    await progressSaved()
    expect(statusBanner(dismissRun.host)).toBeNull()
    expect(dismissRun.puts).toHaveLength(2)
    expect(dismissRun.puts[1]).toMatchObject({
      edition: 'en',
      knew: {
        en: ['s-en-0'],
        raw: ['s-raw-75'],
      },
    })
  })

  it('shows Continue in <label> for non-finish comic offer and navigates to /read/<work>', async () => {
    const comicOffer = await openCheckedBook({
      withRouter: true,
      detail: {
        series: null,
        editions: [
          {
            key: 'en',
            label: 'English',
            members: 1,
            pages: 4,
            missing: 0,
            book: true,
            cover: null,
          },
          {
            key: 'comic',
            label: 'Manga',
            members: 1,
            pages: 20,
            missing: 0,
            book: false,
            cover: null,
          },
        ],
      },
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
          ] satisfies ServerPosition[],
        }),
      onPut: () =>
        Response.json(
          {
            positions: [
              { edition: 'comic', slot: 8, updated: 't2', save: 's-comic-8' },
              { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
    })

    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    scrolledPast(1)
    const text = comicOffer.host.querySelector<HTMLElement>('.book-text')!
    act(() => {
      text.scrollTop = 100
      text.dispatchEvent(new Event('scroll'))
    })
    await savedProgress()

    expect(offerButton(comicOffer.host)?.textContent).toBe('Continue in Manga')
    act(() => offerButton(comicOffer.host)!.click())
    await land()
    expect(statusBanner(comicOffer.host)).toBeNull()
    expect(comicOffer.location()).toBe('/read/w')
    expect(comicOffer.puts).toHaveLength(1)
  })

  it('seeds positions[0] as known when carriedEdition resumes via counterpart', async () => {
    const labeledBook = {
      ...percentBook,
      editions: {
        en: percentBook.editions.en,
        raw: { ...percentBook.editions.ko, label: 'Japanese' },
      },
      alignments: [{ ...percentBook.alignments[0], to: 'raw' }],
    }
    paged()
    paging([0, 1, 2, 3])
    const { host, puts } = await openCheckedBook({
      bookData: labeledBook,
      props: { handoff: { carriedEdition: 'en' } },
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'raw', slot: 2, updated: 't1', save: 'r2' },
          ] satisfies ServerPosition[],
        }),
    })

    expect(host.querySelector<HTMLElement>('.book-text')?.dataset.edition).toBe(
      'en',
    )
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(statusBanner(host)).toBeNull()
    expect(puts).toHaveLength(1)
    expect(puts[0]).toMatchObject({
      edition: 'en',
      knew: { raw: ['r2'] },
    })
  })

  it('does not seed positions[0] as known when unaligned carriedEdition falls back to block 0', async () => {
    const unalignedBook = {
      ...percentBook,
      editions: {
        en: percentBook.editions.en,
        raw: { ...percentBook.editions.ko, label: 'Japanese' },
      },
      alignments: [],
    }
    paged()
    paging([0, 1, 2, 3])
    const { host, puts } = await openCheckedBook({
      bookData: unalignedBook,
      props: { handoff: { carriedEdition: 'en' } },
      getPositions: async () =>
        Response.json({
          positions: [
            { edition: 'raw', slot: 2, updated: 't1', save: 'r2' },
          ] satisfies ServerPosition[],
        }),
      onPut: () =>
        Response.json(
          {
            positions: [
              { edition: 'raw', slot: 2, updated: 't1', save: 'r2' },
            ] satisfies ServerPosition[],
          },
          { status: 409 },
        ),
    })

    expect(host.querySelector<HTMLElement>('.book-text')?.dataset.edition).toBe(
      'en',
    )
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
    expect(puts).toHaveLength(1)
    expect(puts[0]).toMatchObject({
      edition: 'en',
      knew: {},
    })
    expect(offerButton(host)?.textContent).toBe('Continue from 50% (Japanese)')
  })

  const place = (edition: string, slot: number): ServerPosition => ({
    edition,
    slot,
    updated: 't',
    save: `s-${edition}-${slot}`,
  })
  const answering = (positions: ServerPosition[]) => async () =>
    Response.json({ positions })
  const bookText = (host: HTMLElement) =>
    host.querySelector<HTMLElement>('.book-text')!
  /** Turn a page and let its save go out. */
  const turn = async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    press('ArrowRight')
    await savedProgress()
  }

  it('opens the asked edition at its own place, knows it, and offers the newer one on the first turn', async () => {
    paged()
    paging([0, 1, 2, 3])
    const positions = [place('en', 3), place('ko', 1)]
    const { host, puts } = await openCheckedBook({
      props: { handoff: { startEdition: 'ko' } },
      getPositions: answering(positions),
      onPut: (_, count) =>
        count === 1
          ? Response.json({ positions }, { status: 409 })
          : new Response(null, { status: 204 }),
    })
    expect(bookText(host).dataset.edition).toBe('ko')
    expect(bookText(host).scrollLeft).toBe(600)
    expect(statusBanner(host)).toBeNull()

    await turn()
    expect(puts[0]).toMatchObject({ edition: 'ko', slot: 2 })
    expect(puts[0].knew).toEqual({ ko: ['s-ko-1'] })
    expect(puts).toHaveLength(1)
    expect(offerButton(host)?.textContent).toBe('Continue from 75% (English)')

    act(() => closeButton(host)!.click())
    await land()
    expect(puts).toHaveLength(2)
    expect(puts[1]).toMatchObject({ edition: 'ko', slot: 2 })
    expect(puts[1].knew).toEqual({ en: ['s-en-3'], ko: ['s-ko-1'] })
  })

  it('opens at its own place though a page edition was read last', async () => {
    paged()
    paging([0, 1, 2, 3])
    const { host } = await openCheckedBook({
      props: { handoff: { startEdition: 'ko' } },
      getPositions: answering([place('raw', 4), place('ko', 1)]),
    })
    expect(bookText(host).dataset.edition).toBe('ko')
    expect(bookText(host).scrollLeft).toBe(600)
  })

  it('opens the asked edition at its start where it has no place, not at the counterpart', async () => {
    paged()
    paging([0, 1, 2, 3])
    const elsewhere = await openCheckedBook({
      props: { handoff: { startEdition: 'ko' } },
      getPositions: answering([place('en', 3)]),
    })
    expect(bookText(elsewhere.host).dataset.edition).toBe('ko')
    expect(bookText(elsewhere.host).scrollLeft).toBe(0)
    await turn()
    expect(elsewhere.puts).toHaveLength(1)
    expect(elsewhere.puts[0]).toMatchObject({ edition: 'ko', slot: 1 })
    expect(elsewhere.puts[0].knew).toEqual({})
    unmount(elsewhere.host)

    paging([0, 1, 2, 3])
    const nowhere = await openCheckedBook({
      props: { handoff: { startEdition: 'ko' } },
      getPositions: answering([]),
    })
    expect(bookText(nowhere.host).dataset.edition).toBe('ko')
    expect(bookText(nowhere.host).scrollLeft).toBe(0)
  })

  it('opens an asked edition with no place at the figures before its first block', async () => {
    const covered = {
      ...percentBook,
      editions: {
        en: percentBook.editions.en,
        ko: {
          ...percentBook.editions.ko,
          figures: [{ before: 0, image: 3, alt: 'the cover' }],
        },
      },
    }
    paged()
    // The cover on page 0, block 0 on the page after it.
    paging([1, 2, 3, 4], 0, [0])
    const { host } = await openCheckedBook({
      bookData: covered,
      props: { handoff: { startEdition: 'ko' } },
      getPositions: answering([place('en', 3)]),
    })
    expect(bookText(host).dataset.edition).toBe('ko')
    expect(host.querySelector('[data-figure] img')).not.toBeNull()
    expect(bookText(host).scrollLeft).toBe(0)
  })

  it('resumes the newest place when the book does not hold the asked edition', async () => {
    paged()
    paging([0, 1, 2, 3])
    const { host } = await openCheckedBook({
      props: { handoff: { startEdition: 'gone' } },
      getPositions: answering([place('en', 3), place('gone', 1)]),
    })
    expect(bookText(host).dataset.edition).toBe('en')
    expect(bookText(host).scrollLeft).toBe(3 * 600)
  })

  it('compared, knows a newer place beside the text opened at, and no other', async () => {
    paged('compare')
    for (const [slot, knew] of [
      [1, { en: ['s-en-1'], ko: ['s-ko-1'] }],
      [3, { ko: ['s-ko-1'] }],
    ] as const) {
      paging([0, 1, 2, 3])
      const { host, puts } = await openCheckedBook({
        props: { handoff: { startEdition: 'ko' } },
        getPositions: answering([place('en', slot), place('ko', 1)]),
      })
      expect(bookText(host).dataset.edition).toBe('ko')
      await turn()
      expect(puts).toHaveLength(1)
      expect(puts[0].edition).toBe('ko')
      expect(puts[0].knew).toEqual(knew)
      unmount(host)
    }
  })

  it('compared, knows a place beside the start of an asked edition with none of its own', async () => {
    paged('compare')
    paging([0, 1, 2, 3])
    const { host, puts } = await openCheckedBook({
      props: { handoff: { startEdition: 'ko' } },
      getPositions: answering([place('en', 0)]),
    })
    expect(bookText(host).dataset.edition).toBe('ko')
    await turn()
    expect(puts).toHaveLength(1)
    expect(puts[0]).toMatchObject({ edition: 'ko', slot: 1 })
    expect(puts[0].knew).toEqual({ en: ['s-en-0'] })
  })

  it('compared, with no edition asked for and not opened at the stored place, knows a place beside the text and no other', async () => {
    paged('compare')
    for (const [slot, knew] of [
      [0, { ko: ['s-ko-0'] }],
      [2, {}],
    ] as const) {
      paging([0, 1, 2, 3])
      // The newest place is in an edition of pages, which no book holds.
      const { host, puts } = await openCheckedBook({
        getPositions: answering([place('raw', 4), place('ko', slot)]),
      })
      expect(bookText(host).dataset.edition).toBe('en')
      await turn()
      expect(puts).toHaveLength(1)
      expect(puts[0]).toMatchObject({ edition: 'en', slot: 1 })
      expect(puts[0].knew).toEqual(knew)
      unmount(host)
    }
  })

  it('compared, goes by the columns kept for the book, not the next edition', async () => {
    const threeEditions = {
      ...percentBook,
      editions: { ...percentBook.editions, zh: percentBook.editions.ko },
      alignments: [
        ...percentBook.alignments,
        { ...percentBook.alignments[0], to: 'zh' },
      ],
    }
    paged('compare')
    localStorage.setItem('taiyaku.book-columns.w', JSON.stringify(['en']))
    paging([0, 1, 2, 3])
    const { puts } = await openCheckedBook({
      bookData: threeEditions,
      props: { handoff: { startEdition: 'ko' } },
      getPositions: answering([place('zh', 1), place('en', 1), place('ko', 1)]),
    })
    await turn()
    expect(puts).toHaveLength(1)
    expect(puts[0].knew).toEqual({ en: ['s-en-1'], ko: ['s-ko-1'] })
  })

  it('saves no finish on opening an asked edition whose end is on the first screen, with a place elsewhere', async () => {
    paged()
    paging([0, 0, 0, 0])
    // Laid out before the reader mounts: it looks for the end one frame after
    // it opens, and not again once it could not tell.
    vi.spyOn(Element.prototype, 'clientHeight', 'get').mockImplementation(
      function (this: Element) {
        return this.classList.contains('book-text') ? 800 : 0
      },
    )
    const measured = Object.getOwnPropertyDescriptor(
      Range.prototype,
      'getClientRects',
    )
    Object.defineProperty(Range.prototype, 'getClientRects', {
      configurable: true,
      value: () => [new DOMRect(24, 40, 10, 20)],
    })
    onTestFinished(() => {
      if (measured)
        Object.defineProperty(Range.prototype, 'getClientRects', measured)
      else Reflect.deleteProperty(Range.prototype, 'getClientRects')
    })
    const opening = async (positions: ServerPosition[]) => {
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      const reader = await openCheckedBook({
        props: { handoff: { startEdition: 'ko' } },
        getPositions: answering(positions),
      })
      await savedProgress()
      expect(bookText(reader.host).dataset.edition).toBe('ko')
      unmount(reader.host)
      return reader.puts
    }

    // The control: with no place at all, this opening is a finish.
    expect(await opening([])).toEqual([
      expect.objectContaining({
        edition: 'ko',
        end: { kind: 'epub', revision: 'rev-ko' },
      }),
    ])
    expect(await opening([place('en', 0)])).toEqual([])
  })
})
