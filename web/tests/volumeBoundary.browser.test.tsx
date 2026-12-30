import { act } from 'react'
import { BrowserRouter } from 'react-router'
import { beforeEach, expect, it, onTestFinished, vi } from 'vitest'
import { cdp, page, userEvent } from 'vitest/browser'
import type { StoredProgress } from '../src/api'
import { BENEATH, BENEATH_ADDRESS } from '../src/back'
import type { Book } from '../src/book'
import { showsBookEnd } from '../src/bookPages'
import '../src/index.css'
import type { SeriesDetail, WorkDetail } from '../src/library'
import { AppRoutes } from '../src/Routes'
import { deferred, settleUntil } from './support/async'
import { intercept } from './support/intercept'
import { mouse } from './support/mouse'
import { mount } from './support/mount'
import { landRouteChunks } from './support/routeChunks'

await landRouteChunks()

const nativeFetch = window.fetch.bind(window)
const rawHash = 'a'.repeat(64)
const translatedHash = 'b'.repeat(64)
const series: SeriesDetail = {
  id: 7,
  title: 'Boundary series',
  works: 2,
  editions: 2,
  aligned: 0,
  added: 2,
  unread: 2,
  cover: null,
  titles: [],
}
const paragraph = 'Reading across the boundary takes two deliberate turns. '
const lastBlock = 31

function book(
  volume: number,
  figures: Book['editions'][string]['figures'] = [],
): Book {
  return {
    title: `Boundary book ${volume}`,
    hub: 'raw',
    editions: {
      raw: {
        label: 'Original',
        language: 'ja',
        image_version: crypto.randomUUID(),
        progress_revision: `book-${volume}`,
        blocks: Array.from({ length: lastBlock + 1 }, (_, index) => {
          const text = `Volume ${volume}, block ${index}. ${paragraph.repeat(10)}`
          return { text, heading: false, sentences: [[0, text.length]] }
        }),
        figures,
      },
    },
    alignments: [],
  }
}

beforeEach(async () => {
  localStorage.clear()
  await page.viewport(900, 620)
})

async function open({
  kind = 'book',
  volume = 1,
  slot = 0,
  books = [book(1), book(2)],
  paged = true,
  vertical = false,
  stem = 'boundary',
  compare = false,
  twoPages = false,
  detailFails = false,
  mixed = false,
  savedNeighbor,
  peek = false,
  issues = false,
}: {
  kind?: 'book' | 'read'
  volume?: 1 | 2
  slot?: number
  books?: Book[]
  paged?: boolean
  vertical?: boolean
  stem?: string
  compare?: boolean
  twoPages?: boolean
  detailFails?: boolean
  mixed?: boolean
  savedNeighbor?: string
  peek?: boolean
  /** Two issues of a run and an annual, in place of the two volumes. */
  issues?: boolean
} = {}) {
  const previousAddress = location.href
  onTestFinished(() => {
    history.replaceState(null, '', previousAddress)
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
    localStorage.clear()
  })
  localStorage.setItem(
    'taiyaku.prefs.book-layout',
    JSON.stringify({ paged, mode: compare ? 'compare' : 'scroll' }),
  )
  localStorage.setItem(
    'taiyaku.prefs.book-text',
    JSON.stringify({
      writingDirection: vertical ? 'vertical' : 'horizontal',
      ...(compare && { textSize: 12 }),
    }),
  )
  localStorage.setItem(
    'taiyaku.prefs.layout',
    JSON.stringify({ mode: twoPages ? 'two' : 'single' }),
  )
  const pages = twoPages ? 4 : 3
  const issue = (number: number) => {
    const annual = number === 3
    const title = annual ? 'Batman Annual' : 'Batman'
    const label = annual ? '1' : String(48 + number)
    return {
      title: `${title} #${label}`,
      volume: null,
      issue: { number: label, title, track: annual ? 1 : 0, tag: null },
    }
  }
  const works = (issues ? [1, 2, 3] : [1, 2]).map(
    (number): WorkDetail => ({
      id: number,
      slug: `${stem}-${number}`,
      ...(issues
        ? issue(number)
        : { title: `Boundary ${number}`, volume: number }),
      aligned: false,
      pages,
      editions: [
        {
          key: mixed && number === 2 ? 'translated' : 'raw',
          label: 'Original',
          members: 1,
          pages,
          missing: 0,
          cover: null,
          book: kind === 'book',
        },
        ...(mixed && number === 2
          ? [
              {
                key: 'en',
                label: 'EPUB',
                members: 1,
                pages: 20,
                missing: 0,
                cover: null,
                book: true,
              },
            ]
          : []),
        ...(peek
          ? [
              {
                key: 'translated',
                label: 'Translated',
                members: 1,
                pages,
                missing: 0,
                cover: null,
                book: false,
              },
            ]
          : []),
      ],
      opens: mixed && number === 2 ? (savedNeighbor ?? 'en') : 'raw',
      unread: false,
      alignments: [],
      series,
    }),
  )
  const writes: { slug: string; progress: StoredProgress }[] = []
  const reads: string[] = []
  const address = (number: number) => `/${kind}/${stem}-${number}`
  const prior = '/series/7?library=4'
  history.replaceState({ idx: 0, key: 'prior' }, '', prior)
  history.pushState(
    {
      idx: 1,
      key: 'reader',
      usr: { [BENEATH]: '/series/7', [BENEATH_ADDRESS]: prior },
    },
    '',
    address(volume),
  )
  let detailAnswered = false
  vi.stubGlobal('fetch', async (input: string | URL, init?: RequestInit) => {
    const { pathname, search } = new URL(input, location.origin)
    if (pathname.endsWith('.wasm')) return nativeFetch(input, init)
    if (pathname === '/api/library/series/7') {
      reads.push(pathname + search)
      return Response.json({ series, works })
    }
    const work = works.find(({ slug }) => pathname.includes(`/${slug}`))
    if (work) {
      if (pathname.startsWith('/api/library/works/')) {
        detailAnswered = true
        return detailFails
          ? new Response(null, { status: 503 })
          : Response.json(work)
      }
      if (pathname.endsWith('/book')) return Response.json(books[work.id - 1])
      if (pathname.endsWith('/notes')) {
        return Response.json({ work: work.slug, notes: [] })
      }
      if (pathname.endsWith('/progress')) {
        if (init?.method === 'PUT') {
          writes.push({
            slug: work.slug,
            progress: JSON.parse(String(init.body)),
          })
          return new Response(null, { status: 204 })
        }
        const positions =
          work.id === volume
            ? [{ edition: 'raw', slot, updated: 'now' }]
            : savedNeighbor
              ? [{ edition: savedNeighbor, slot: 1, updated: 'now' }]
              : []
        return Response.json({ positions })
      }
      if (kind === 'read') {
        return Response.json({
          taiyaku: 1,
          work: { title: work.title, reading: 'ltr' },
          editions: Object.fromEntries(
            work.editions.map(({ key, label, pages, book }) => [
              key,
              {
                label,
                members: [
                  {
                    path: `${key}.${book ? 'epub' : 'cbz'}`,
                    sha256: key === 'raw' ? rawHash : translatedHash,
                    pages,
                  },
                ],
                spreads: [],
              },
            ]),
          ),
          hub: mixed && work.id === 2 ? 'en' : 'raw',
          alignments: peek
            ? [
                {
                  from: 'raw',
                  to: 'translated',
                  by: 'hand',
                  runs: [{ a: '0-2', b: '0-2' }],
                },
              ]
            : [],
        })
      }
    }
    return new Response(null, { status: 404 })
  })
  const host = mount(
    <BrowserRouter>
      <AppRoutes />
    </BrowserRouter>,
  )
  host.style.height = '100%'
  const areaSelector = kind === 'book' ? '.book-text' : '.page-area'
  const active = () =>
    [...host.querySelectorAll<HTMLElement>(areaSelector)].find(
      (area) => !area.closest('.reader-stage-hidden'),
    )
  const stage = () => host.querySelector<HTMLElement>('.reader-stage-hidden')
  const armed = () =>
    host.querySelector<HTMLButtonElement>('.volume-boundary-pill-armed')
  const loading = () =>
    host.querySelector<HTMLElement>('.volume-boundary-loading')
  const url = () => location.pathname + location.search
  await settleUntil(
    'reader and scoped series request',
    () =>
      !!active() &&
      (detailFails
        ? detailAnswered
        : reads.includes('/api/library/series/7?library=4')),
    4000,
  )
  await frames()
  return { host, active, stage, armed, loading, writes, address, url, prior }
}

const click = (target: HTMLElement) => act(() => userEvent.click(target))
const press = (key: string) => act(() => userEvent.keyboard(`{${key}}`))

async function frames() {
  await act(async () => {
    await new Promise(requestAnimationFrame)
    await new Promise(requestAnimationFrame)
  })
}

async function artwork(
  pattern: string,
  status: (url: string) => Promise<number> | number,
) {
  const session = cdp()
  const answered = deferred<void>()
  const respond = async ({
    requestId,
    request,
  }: {
    requestId: string
    request: { url: string }
  }) => {
    const responseCode = await status(request.url)
    const svg =
      '<svg xmlns="http://www.w3.org/2000/svg" width="300" height="450"><rect width="300" height="450" fill="teal"/></svg>'
    await session
      .send('Fetch.fulfillRequest', {
        requestId,
        responseCode,
        responseHeaders: [
          {
            name: 'Content-Type',
            value: responseCode === 200 ? 'image/svg+xml' : 'text/plain',
          },
          { name: 'Cache-Control', value: 'no-store' },
        ],
        body: btoa(responseCode === 200 ? svg : 'missing artwork'),
      })
      .catch(() => {})
    answered.resolve()
  }
  onTestFinished(await intercept([pattern], respond))
  return { answered: answered.promise }
}

/** Sample the two slots at paint time, including the first visible incoming frame. */
function watchSwap(
  outgoing: HTMLElement,
  incoming: HTMLElement,
  openingShown: () => boolean,
) {
  const badFrames: string[] = []
  let sawIncoming = false
  let id = requestAnimationFrame(function sample() {
    const shown = (element: HTMLElement) =>
      element.isConnected && getComputedStyle(element).visibility === 'visible'
    if (!shown(outgoing) && !shown(incoming))
      badFrames.push('neither reader visible')
    if (shown(incoming)) {
      sawIncoming = true
      if (shown(outgoing) || !openingShown())
        badFrames.push('incoming reader shown before placement')
    }
    id = requestAnimationFrame(sample)
  })
  onTestFinished(() => cancelAnimationFrame(id))
  return () => {
    cancelAnimationFrame(id)
    expect(sawIncoming).toBe(true)
    expect(badFrames).toEqual([])
  }
}

it.each([
  ['horizontal paged', true, false, 'ArrowLeft'],
  ['vertical-rl paged', true, true, 'ArrowRight'],
  ['scroll', false, false, 'ArrowUp'],
] as const)(
  'places a backward EPUB handoff at its final %s view before paint',
  async (_, paged, vertical, key) => {
    const cover = deferred<number>()
    await artwork('*/boundary-1/*/book/images/*', () => cover.promise)
    const view = await open({
      volume: 2,
      paged,
      vertical,
      books: [
        book(1, [
          { before: lastBlock + 1, image: 0, alt: 'Final illustration' },
        ]),
        book(2),
      ],
    })
    const outgoing = view.active()!
    if (!paged) {
      await act(() => {
        outgoing.scrollTop = 0
      })
      await frames()
      expect(outgoing.scrollTop).toBe(0)
    }
    await press(key)
    expect(view.armed()?.textContent).toContain(
      'Start of Vol. 2 · Press again for Vol. 1',
    )
    await click(view.armed()!)
    await settleUntil(
      'staged ending',
      () => !!view.stage()?.querySelector('.book-text img'),
      4000,
    )
    const incoming = view.stage()!.querySelector<HTMLElement>('.book-text')!
    expect(getComputedStyle(incoming).writingMode).toBe(
      vertical ? 'vertical-rl' : 'horizontal-tb',
    )
    expect(incoming.hasAttribute('data-paged')).toBe(paged)
    expect(getComputedStyle(incoming).visibility).toBe('hidden')
    expect(getComputedStyle(outgoing).visibility).toBe('visible')
    expect(view.url()).toBe(view.address(2))
    const atEnd = () => showsBookEnd(incoming, 'raw')
    const verifySwap = watchSwap(outgoing, incoming, atEnd)
    await act(async () => cover.resolve(200))
    await settleUntil(
      'previous volume promoted',
      () => view.url() === view.address(1),
      4000,
    )
    await frames()
    expect(view.active()).toBe(incoming)
    expect(atEnd()).toBe(true)
    verifySwap()
  },
)

async function clickAt(x: number, y: number) {
  let releaseY: number | undefined
  const heard = (event: PointerEvent) => {
    releaseY = event.clientY
  }
  window.addEventListener('pointerup', heard, { capture: true, once: true })
  await act(async () => {
    await mouse.moveTo(x, y)
    await mouse.click()
  })
  window.removeEventListener('pointerup', heard, true)
  return releaseY
}

async function pillBounds(pill: HTMLElement) {
  await act(async () => {
    await Promise.all(pill.getAnimations().map(({ finished }) => finished))
  })
  return pill.getBoundingClientRect()
}

it('flips a top-anchored offer and clamps offers inside both horizontal margins and above open controls', async () => {
  await artwork('*/geometry-*/*/pages/*', () => 200)
  const view = await open({ kind: 'read', volume: 2, stem: 'geometry' })
  const area = view.active()!
  const bounds = area.getBoundingClientRect()
  const top = bounds.top + 4
  const releaseY = await clickAt(bounds.left + 4, top)
  expect(view.armed()?.textContent).toContain(
    'Start of Vol. 2 · Click again for Vol. 1',
  )
  const leftOffer = await pillBounds(view.armed()!)
  expect(leftOffer.top - releaseY!).toBeGreaterThanOrEqual(72)
  expect(leftOffer.left).toBeGreaterThanOrEqual(16)

  await press('Escape')
  await press('Tab')
  const hud = view.host.querySelector<HTMLElement>('.reader-bottom-bar')!
  expect(hud).not.toBeNull()
  const hudTop = hud.getBoundingClientRect().top
  await clickAt(bounds.left + 4, hudTop - 4)
  const bottomOffer = await pillBounds(view.armed()!)
  expect(bottomOffer.bottom).toBeLessThan(hudTop)

  await press('Escape')
  await press('ArrowRight')
  await press('ArrowRight')
  const right = bounds.right - 4
  expect(view.armed()).toBeNull()
  // At the final volume, the non-interactive end-of-series pill uses the same
  // anchored layout, including the opposite horizontal clamp.
  await clickAt(right, bounds.top + bounds.height / 2)
  const notice = view.host.querySelector<HTMLElement>('.volume-boundary-pill')!
  expect(notice.textContent).toContain('End of Vol. 2 · End of series')
  const rightOffer = await pillBounds(notice)
  expect(rightOffer.right).toBeLessThanOrEqual(innerWidth - 16)
})

it('leads from an issue to the next, and at the last of a run says nothing of the series, as an annual follows', async () => {
  await artwork('*/issues-*/*/pages/*', () => 200)
  const view = await open({
    kind: 'read',
    stem: 'issues',
    slot: 2,
    issues: true,
  })
  const pill = () =>
    view.host.querySelector<HTMLElement>('.volume-boundary-pill')
  const said = () =>
    view.host.querySelector('.volume-boundary-overlay [role="status"]')
      ?.textContent
  await press('ArrowRight')
  expect(view.armed()?.textContent).toContain(
    'End of Batman #49 · Press again for Batman #50',
  )
  expect(view.armed()?.getAttribute('aria-label')).toBe(
    'End of Batman #49. Next issue: Batman #50. Activate to open.',
  )
  await click(view.armed()!)
  await settleUntil(
    'next issue promoted',
    () => view.url() === view.address(2) && !view.stage(),
    4000,
  )
  await frames()
  await press('ArrowRight')
  await press('ArrowRight')
  expect(pill()).toBeNull()
  await press('ArrowRight')
  expect(view.armed()).toBeNull()
  expect(pill()?.textContent).toBe('End of Batman #50')
  expect(said()).toBe('End of Batman #50')
})

it.each(['Escape', 'Back'] as const)(
  'keeps a staged book inert and ignores late artwork after %s',
  async (cancel) => {
    const cover = deferred<number>()
    let asked = false
    const { answered } = await artwork('*/boundary-2/*/book/images/*', () => {
      asked = true
      return cover.promise
    })
    const view = await open({
      slot: lastBlock,
      paged: false,
      books: [
        book(1),
        book(2, [{ before: 0, image: 0, alt: 'Opening cover' }]),
      ],
    })
    const outgoing = view.active()!
    // Move to the physical bottom without writing a completion for this return
    // to the already-saved last block.
    await act(() => {
      outgoing.scrollTop = outgoing.scrollHeight
    })
    await frames()
    await press('Tab')
    const hud = view.host.querySelector<HTMLElement>('.reader-bottom-bar')!
    expect(hud).not.toBeNull()
    const hudTop = hud.getBoundingClientRect().top
    await press('ArrowDown')
    expect(view.armed()?.textContent).toContain(
      'End of Vol. 1 · Press again for Vol. 2',
    )
    const title = document.title
    await click(view.armed()!)
    expect(view.loading()).toBeNull()
    await settleUntil(
      'held artwork and delayed loading pill',
      () => asked && !!view.loading(),
      4000,
    )
    const staged = view.stage()!
    expect(staged.inert).toBe(true)
    expect(outgoing.closest('[inert]')).not.toBeNull()
    expect(view.loading()!.getBoundingClientRect().bottom).toBeLessThan(hudTop)
    const cancelButton = view.loading()!.querySelector('button')
    await press('Tab')
    expect(document.activeElement).toBe(cancelButton)
    await press('Tab')
    expect(staged.contains(document.activeElement)).toBe(false)
    expect(outgoing.contains(document.activeElement)).toBe(false)
    await press('ArrowDown')
    expect(view.url()).toBe(view.address(1))
    expect(view.active()).toBe(outgoing)
    expect(document.title).toBe(title)
    expect(view.writes.filter(({ progress }) => progress.end)).toEqual([])

    if (cancel === 'Escape') await press('Escape')
    else await act(() => history.back())
    const expected = cancel === 'Escape' ? view.address(1) : view.prior
    await settleUntil(
      'staging cancelled',
      () => !view.stage() && view.url() === expected,
      3000,
    )
    await act(async () => {
      cover.resolve(200)
      await answered
    })
    await frames()
    expect(view.url()).toBe(expected)
    expect(view.active()).toBe(cancel === 'Escape' ? outgoing : undefined)
    expect(
      view.writes.filter(
        ({ slug, progress }) => slug === 'boundary-2' || !!progress.end,
      ),
    ).toEqual([])
  },
)

it('promotes readable text when the staged EPUB opening figure returns 404', async () => {
  let requested = false
  await artwork('*/boundary-2/*/book/images/*', () => {
    requested = true
    return 404
  })
  const view = await open({
    slot: lastBlock,
    paged: false,
    books: [book(1), book(2, [{ before: 0, image: 0, alt: 'Missing cover' }])],
  })
  const outgoing = view.active()!
  await act(() => {
    outgoing.scrollTop = outgoing.scrollHeight
  })
  await frames()
  await press('ArrowDown')
  await click(view.armed()!)
  await settleUntil(
    'readable incoming book',
    () => view.url() === view.address(2),
    4000,
  )
  const active = view.active()!
  const image = active.querySelector('img')!
  expect(requested).toBe(true)
  expect([image.complete, image.naturalWidth]).toEqual([true, 0])
  const text = active.querySelector('[data-block="0"] [data-text]')!
  expect(text.textContent).toContain('Volume 2, block 0.')
  const words = text.getBoundingClientRect()
  const port = active.getBoundingClientRect()
  expect(words.top).toBeLessThan(port.bottom)
  expect(words.bottom).toBeGreaterThan(port.top)
  expect(view.host.querySelector('[role="alert"]')).toBeNull()
  expect(view.writes).toContainEqual(
    expect.objectContaining({
      slug: 'boundary-1',
      progress: expect.objectContaining({
        end: { kind: 'epub', revision: 'book-1' },
      }),
    }),
  )
})

it('repositions the hidden scroll ending after its trailing figure breaks', async () => {
  const missing = deferred<number>()
  let requested = false
  await artwork('*/boundary-1/*/book/images/*', () => {
    requested = true
    return missing.promise
  })
  const view = await open({
    volume: 2,
    paged: false,
    books: [
      book(1, [
        { before: lastBlock + 1, image: 0, alt: 'Missing final illustration' },
      ]),
      book(2),
    ],
  })
  const outgoing = view.active()!
  await act(() => {
    outgoing.scrollTop = 0
  })
  await frames()
  await press('ArrowUp')
  await click(view.armed()!)
  await settleUntil(
    'held trailing figure',
    () => requested && !!view.stage()?.querySelector('img'),
    4000,
  )
  const incoming = view.stage()!.querySelector<HTMLElement>('.book-text')!
  const trailing = incoming.querySelector('img')!
  const initialHeight = trailing.getBoundingClientRect().height
  const last = incoming.querySelector(`[data-block="${lastBlock}"]`)!
  const endingInView = () => {
    const port = incoming.getBoundingClientRect()
    const end = trailing.getBoundingClientRect()
    return (
      trailing.complete &&
      !trailing.naturalWidth &&
      end.bottom <= port.bottom &&
      last.getBoundingClientRect().bottom > port.top
    )
  }
  const verifySwap = watchSwap(outgoing, incoming, endingInView)
  await act(async () => missing.resolve(404))
  await settleUntil(
    'relaid ending promoted',
    () => view.url() === view.address(1),
    4000,
  )
  await frames()
  expect(view.active()).toBe(incoming)
  expect(trailing.getBoundingClientRect().height).not.toBe(initialHeight)
  expect(endingInView()).toBe(true)
  verifySwap()
})

it('keeps the fullscreen comic visible through the next volume’s fetch and decode, then replaces its URL', async () => {
  const fetchImage = deferred<number>()
  const allowDecode = deferred<void>()
  let requested = false
  let decoded = false
  const decode = HTMLImageElement.prototype.decode
  vi.spyOn(HTMLImageElement.prototype, 'decode').mockImplementation(
    async function (this: HTMLImageElement) {
      await decode.call(this)
      if (this.src.includes('/boundary-2/')) {
        decoded = true
        await allowDecode.promise
      }
    },
  )
  await artwork('*/boundary-*/*/pages/*', (url) => {
    if (!url.includes('/boundary-2/')) return 200
    requested = true
    return fetchImage.promise
  })
  const view = await open({ kind: 'read', slot: 2 })
  const outgoing = view.active()!
  await settleUntil(
    'outgoing comic artwork',
    () => !!outgoing.querySelector<HTMLImageElement>('img')?.naturalWidth,
    4000,
  )
  await act(() => userEvent.keyboard('f'))
  await settleUntil(
    'comic entered fullscreen',
    () => document.fullscreenElement === document.documentElement,
    4000,
  )
  await press('ArrowRight')
  expect(view.armed()?.textContent).toContain(
    'End of Vol. 1 · Press again for Vol. 2',
  )
  const historyLength = history.length
  await click(view.armed()!)
  await settleUntil(
    'held incoming comic artwork',
    () => requested && !!view.stage()?.querySelector('.page-area img'),
    4000,
  )
  const incoming = view.stage()!.querySelector<HTMLElement>('.page-area')!
  const image = incoming.querySelector('img')!
  const verifySwap = watchSwap(
    outgoing,
    incoming,
    () => image.complete && image.naturalWidth > 0,
  )
  expect(getComputedStyle(outgoing).visibility).toBe('visible')
  expect(getComputedStyle(incoming).visibility).toBe('hidden')
  await act(async () => fetchImage.resolve(200))
  await settleUntil('incoming decode held', () => decoded, 4000)
  await frames()
  expect(view.active()).toBe(outgoing)
  expect(view.url()).toBe(view.address(1))
  expect(document.fullscreenElement).toBe(document.documentElement)
  expect(view.writes.filter(({ progress }) => progress.end)).toEqual([])
  await act(async () => allowDecode.resolve())
  await settleUntil(
    'incoming comic promoted',
    () => view.url() === view.address(2),
    4000,
  )
  await frames()
  expect(view.active()).toBe(incoming)
  expect(document.fullscreenElement).toBe(document.documentElement)
  verifySwap()
  expect(history.length).toBe(historyLength)
  expect(view.writes).toContainEqual(
    expect.objectContaining({
      slug: 'boundary-1',
      progress: expect.objectContaining({
        end: { kind: 'comic', at: { sha256: rawHash, nth: 0, page: 2 } },
      }),
    }),
  )
  await act(() => history.back())
  await settleUntil(
    'Back skips the replaced reader entry',
    () => view.url() === view.prior,
    3000,
  )
  await settleUntil(
    'leaving the reader exited fullscreen',
    () => document.fullscreenElement === null,
    4000,
  )
})

it.each(['held', 'half drawn'] as const)(
  'hands off without finishing a comic while one half of its last pair has not come, the pair %s',
  async (pair) => {
    const stem = pair === 'held' ? 'held-pair' : 'half-pair'
    if (pair === 'half drawn') {
      // Pages paint as they arrive with the Prefetch module off.
      localStorage.setItem(
        'taiyaku.prefs.prefetch',
        JSON.stringify({ enabled: false }),
      )
    }
    const last = deferred<number>()
    let otherAsked = false
    const { answered } = await artwork(`*/${stem}-*/*/pages/*`, (url) => {
      if (url.includes(`/${stem}-1/raw/pages/2?`)) otherAsked = true
      return url.includes(`/${stem}-1/raw/pages/3?`) ? last.promise : 200
    })
    const view = await open({ kind: 'read', slot: 3, twoPages: true, stem })
    const images = () => [...view.active()!.querySelectorAll('img')]
    const drawn = () =>
      images().map((image) => [image.alt, image.naturalWidth > 0])
    if (pair === 'held') {
      await settleUntil(
        'the other page of the final pair was asked for',
        () => otherAsked,
        4000,
      )
      await frames()
    } else {
      await settleUntil(
        'one page of the final pair has drawn',
        () => images().some((image) => image.naturalWidth > 0),
        4000,
      )
    }
    expect(drawn()).toEqual([
      ['page 3', pair === 'half drawn'],
      ['page 4', false],
    ])
    await press('ArrowRight')
    await click(view.armed()!)
    await settleUntil(
      'next comic promoted',
      () => view.url() === view.address(2),
      4000,
    )
    expect(view.writes.filter(({ slug }) => slug === `${stem}-1`)).toEqual([])
    last.resolve(200)
    await answered
  },
)

it('reports a next volume whose opening pair has a page that cannot be loaded', async () => {
  await artwork('*/broken-pair-*/*/pages/*', (url) =>
    url.includes('/broken-pair-2/raw/pages/1?') ? 404 : 200,
  )
  const view = await open({
    kind: 'read',
    slot: 3,
    twoPages: true,
    stem: 'broken-pair',
  })
  await press('ArrowRight')
  await click(view.armed()!)
  const dialog = () => view.host.querySelector('[role="dialog"]')
  await settleUntil(
    'the failed opening was reported',
    () => !!dialog()?.textContent?.includes('Could not open'),
    4000,
  )
  expect(dialog()?.textContent).toContain('The first page could not be loaded.')
  expect(view.url()).toBe(view.address(1))
})

it('hands off without finishing an EPUB with a broken trailing illustration', async () => {
  await artwork('*/broken-end-1/*/book/images/*', () => 404)
  const view = await open({
    stem: 'broken-end',
    slot: lastBlock,
    paged: false,
    books: [
      book(1, [{ before: lastBlock + 1, image: 0, alt: 'Missing ending' }]),
      book(2),
    ],
  })
  const area = view.active()!
  // Scrolled only once it is broken: its alternative text then takes a line,
  // which moves the end.
  await settleUntil(
    'ending image is broken',
    () => {
      const img = area.querySelector('img')
      return img?.complete === true && img.naturalWidth === 0
    },
    4000,
  )
  await act(() => {
    area.scrollTop = area.scrollHeight
  })
  await press('ArrowDown')
  await click(view.armed()!)
  await settleUntil(
    'next book promoted',
    () => view.url() === view.address(2),
    4000,
  )
  expect(view.writes.filter(({ progress }) => progress.end)).toEqual([])
})

it('finishes a fully drawn comic on an explicit Next after a passive backward landing', async () => {
  await artwork('*/reverse-*/*/pages/*', () => 200)
  const view = await open({ kind: 'read', volume: 2, stem: 'reverse' })
  await press('ArrowLeft')
  await click(view.armed()!)
  await settleUntil(
    'previous comic promoted',
    () => view.url() === view.address(1),
    4000,
  )
  const last = view
    .active()!
    .querySelector<HTMLImageElement>('img[alt="page 3"]')
  expect(last?.naturalWidth).toBeGreaterThan(0)
  await act(() => {
    window.dispatchEvent(new Event('pagehide'))
  })
  expect(view.writes).toEqual([])
  await press('ArrowRight')
  await click(view.armed()!)
  await settleUntil(
    'next comic promoted',
    () => view.url() === view.address(2),
    4000,
  )
  const at = { sha256: rawHash, nth: 0, page: 2 }
  expect(view.writes).toContainEqual({
    slug: 'reverse-1',
    progress: {
      edition: 'raw',
      slot: 2,
      at,
      end: { kind: 'comic', at },
      save: expect.any(String),
      knew_clear: null,
    },
  })
})

it('carries a fully shown peek and saves its ending only on promotion', async () => {
  const held = deferred<number>()
  await artwork('*/peek-*/*/pages/*', (url) =>
    url.includes('/peek-2/') ? held.promise : 200,
  )
  const view = await open({ kind: 'read', stem: 'peek', slot: 2, peek: true })
  await press('2')
  await settleUntil(
    'translated ending drawn',
    () => {
      const image = view.active()!.querySelector('img')
      return !!image?.naturalWidth && image.src.includes('/translated/pages/2')
    },
    4000,
  )
  await press('ArrowRight')
  expect(view.armed()).not.toBeNull()
  await click(view.armed()!)
  await settleUntil(
    'incoming translated opening',
    () => !!view.stage()?.querySelector('img[src*="/translated/pages/0"]'),
    4000,
  )
  await act(() => {
    window.dispatchEvent(new Event('pagehide'))
  })
  expect(view.writes).toEqual([])
  await act(async () => held.resolve(200))
  await settleUntil(
    'next comic promoted',
    () => view.url() === view.address(2),
    4000,
  )
  const at = { sha256: translatedHash, nth: 0, page: 2 }
  expect(view.writes).toEqual([
    {
      slug: 'peek-1',
      progress: {
        edition: 'translated',
        slot: 2,
        at,
        end: { kind: 'comic', at },
        save: expect.any(String),
      },
    },
  ])
})

it.each(['read', 'book'] as const)(
  'saves a resumed %s ending even when work detail fails',
  async (kind) => {
    if (kind === 'read') await artwork('*/detail-failed-*/*/pages/*', () => 200)
    const view = await open({
      kind,
      stem: 'detail-failed',
      slot: kind === 'read' ? 2 : lastBlock,
      detailFails: true,
      paged: false,
    })
    const area = view.active()!
    if (kind === 'read') {
      await settleUntil(
        'comic ending drawn',
        () => !!area.querySelector('img')?.naturalWidth,
        4000,
      )
    } else {
      await act(() => {
        area.scrollTop = area.scrollHeight
      })
      await frames()
      expect(showsBookEnd(area, 'raw')).toBe(true)
    }
    expect(view.writes).toEqual([])
    await press(kind === 'read' ? 'ArrowRight' : 'ArrowDown')
    await frames()
    await act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    const end =
      kind === 'read'
        ? { kind: 'comic', at: { sha256: rawHash, nth: 0, page: 2 } }
        : { kind: 'epub', revision: 'book-1' }
    expect(view.writes.map(({ progress }) => progress.end)).toContainEqual(end)
  },
)

it.each(['layout', 'direct activation'] as const)(
  'invalidates a stale scroll offer after reflow via %s',
  async (check) => {
    const view = await open({ paged: false })
    const area = view.active()!
    await act(() => {
      area.scrollTop = area.scrollHeight
    })
    await frames()
    await press('ArrowDown')
    const offer = view.armed()!
    expect(offer).not.toBeNull()
    await act(() => {
      const offset = area.scrollTop
      area.style.maxHeight = `${area.clientHeight - 100}px`
      expect(area.scrollTop).toBe(offset)
      expect(area.scrollHeight - area.clientHeight - offset).toBeGreaterThan(2)
      if (check === 'direct activation') offer.click()
    })
    await frames()
    expect(view.armed()).toBeNull()
    expect(view.stage()).toBeNull()
    expect(view.url()).toBe(view.address(1))
  },
)

it('disarms a scroll offer when a late illustration extends the ending', async () => {
  const held = deferred<number>()
  await artwork('*/late-figure-1/*/book/images/*', () => held.promise)
  const view = await open({
    stem: 'late-figure',
    slot: lastBlock,
    paged: false,
    books: [
      book(1, [
        { before: lastBlock + 1, image: 0, alt: 'Closing illustration' },
      ]),
      book(2),
    ],
  })
  const area = view.active()!
  const image = area.querySelector('img')!
  await act(() => {
    area.scrollTop = area.scrollHeight
  })
  await frames()
  expect(image.complete).toBe(false)
  await press('ArrowDown')
  expect(view.armed()).not.toBeNull()
  const offset = area.scrollTop
  await act(async () => held.resolve(200))
  await settleUntil(
    'closing illustration drawn',
    () => image.naturalWidth > 0,
    4000,
  )
  await frames()
  expect(area.scrollTop).toBe(offset)
  expect(area.scrollHeight - area.clientHeight - offset).toBeGreaterThan(2)
  expect(view.armed()).toBeNull()
  expect(view.url()).toBe(view.address(1))
})

it.each([undefined, 'en', 'translated'])(
  'opens the comic in a mixed neighbor with saved edition %s',
  async (savedNeighbor) => {
    await artwork('*/mixed-*/*/pages/*', () => 200)
    const view = await open({
      kind: 'read',
      stem: 'mixed',
      slot: 2,
      mixed: true,
      savedNeighbor,
    })
    await press('ArrowRight')
    await click(view.armed()!)
    await settleUntil(
      'mixed neighbor promoted',
      () => view.url() === view.address(2),
      4000,
    )
    const img = view.active()!.querySelector('img')!
    expect(img.src).toContain(
      `/translated/pages/${savedNeighbor === 'translated' ? 1 : 0}`,
    )
    expect(img.naturalWidth).toBeGreaterThan(0)
  },
)

it('keeps the loading pill above the comic HUD when the viewport crosses its breakpoint', async () => {
  const held = deferred<number>()
  await artwork('*/resize-hud-*/*/pages/*', (url) =>
    url.includes('/resize-hud-2/') ? held.promise : 200,
  )
  await page.viewport(800, 620)
  const view = await open({ kind: 'read', stem: 'resize-hud', slot: 2 })
  await press('Tab')
  await press('ArrowRight')
  await click(view.armed()!)
  await settleUntil('loading pill', () => !!view.loading(), 4000)
  const hud = view.host.querySelector<HTMLElement>('.reader-bottom-bar')!
  const narrow = hud.getBoundingClientRect()
  expect(view.loading()!.getBoundingClientRect().bottom).toBeLessThan(
    narrow.top,
  )
  await page.viewport(1000, 620)
  await frames()
  const wide = hud.getBoundingClientRect()
  expect(wide.height).toBeGreaterThan(narrow.height)
  expect(view.loading()!.getBoundingClientRect().bottom).toBeLessThan(wide.top)
  held.resolve(200)
  await settleUntil(
    'comic promoted',
    () => view.url() === view.address(2),
    4000,
  )
})

it('scrolls into the physical bottom without arming, then requires two idle-separated overscroll bursts', async () => {
  const view = await open({ paged: false })
  const area = view.active()!
  const size = area.getBoundingClientRect()
  const max = area.scrollHeight - area.clientHeight
  expect(max).toBeGreaterThan(80)
  const now = vi.spyOn(Date, 'now').mockReturnValue(1000)
  await mouse.moveTo(size.x + size.width / 2, size.y + size.height / 2)
  await act(() => mouse.wheel(max + 160))
  await settleUntil(
    'native wheel scroll reached the bottom',
    () => area.scrollTop >= max - 2,
    4000,
  )
  now.mockReturnValue(1249)
  await act(() => mouse.wheel(160))
  expect(view.armed()).toBeNull()
  now.mockReturnValue(1499)
  await act(() => mouse.wheel(79))
  expect(view.armed()).toBeNull()
  now.mockReturnValue(1500)
  await act(() => mouse.wheel(1))
  expect(view.armed()?.textContent).toContain(
    'End of Vol. 1 · Scroll again for Vol. 2',
  )
  now.mockReturnValue(1749)
  await act(() => mouse.wheel(160))
  expect(view.armed()).not.toBeNull()
  expect(view.url()).toBe(view.address(1))
  now.mockReturnValue(1999)
  await act(() => mouse.wheel(80))
  await settleUntil(
    'third gesture promotes the next book',
    () => view.url() === view.address(2),
    4000,
  )
})

it('counts a vertical-dominant native wheel tick toward idle time in paged compare', async () => {
  const comparedBook = (volume: number): Book => {
    const base = book(volume)
    const raw = base.editions.raw
    return {
      ...base,
      editions: { raw, en: { ...raw, label: 'English', language: 'en' } },
      alignments: [
        {
          to: 'en',
          links: raw.blocks.map((_, i) => [i, i + 1, i, i + 1]),
          sentences: [],
          pins: [],
        },
      ],
    }
  }
  const view = await open({
    compare: true,
    books: [comparedBook(1), comparedBook(2)],
  })
  const area = view.active()!
  expect(area.hasAttribute('data-compared')).toBe(true)
  const max = area.scrollWidth - area.clientWidth
  expect(max).toBeGreaterThan(80)
  await act(() => {
    area.scrollLeft = max
  })
  await frames()
  expect(area.scrollLeft).toBe(max)
  const size = area.getBoundingClientRect()
  await mouse.moveTo(size.x + size.width / 2, size.y + size.height / 2)
  const now = vi.spyOn(Date, 'now').mockReturnValue(1000)
  await act(() => mouse.wheel(0, 80))
  expect(view.armed()?.textContent).toContain(
    'End of Vol. 1 · Scroll again for Vol. 2',
  )
  now.mockReturnValue(1240)
  await act(() => mouse.wheel(100, 20))
  now.mockReturnValue(1250)
  await act(() => mouse.wheel(0, 80))
  expect(view.armed()).not.toBeNull()
  expect(view.url()).toBe(view.address(1))
  now.mockReturnValue(1500)
  await act(() => mouse.wheel(0, 80))
  await settleUntil(
    'idle-separated sideways confirmation',
    () => view.url() === view.address(2),
    4000,
  )
})
