import { Activity, act } from 'react'
import {
  MemoryRouter,
  Route,
  Routes,
  useLocation,
  useNavigate,
} from 'react-router'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { page, userEvent } from 'vitest/browser'
import '../src/index.css'
import * as library from '../src/library'
import { Library } from '../src/Library.tsx'
import { barLine } from '../src/phoneBar'
import { invalidate } from '../src/reads'
import { SEARCH_BOX_ID } from '../src/searchHits'
import { Series } from '../src/Series'
import { Shell } from '../src/Shell.tsx'
import { withoutAct } from './support/act'
import { topLevel } from './support/arrangement'
import { beforeUnmount, mount, rerender } from './support/mount'
import { mouse } from './support/mouse'

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  status: vi.fn(),
  home: vi.fn(),
  grid: vi.fn(),
  oneSeries: vi.fn(),
  search: vi.fn(),
}))

vi.mock('../src/about', async (importOriginal) => {
  const { ABOUT } = await import('./support/about')
  return {
    ...(await importOriginal<typeof import('../src/about')>()),
    about: vi.fn().mockResolvedValue(ABOUT),
  }
})

const series = (id: number, title: string): library.SeriesCard => ({
  id,
  title,
  works: 3,
  editions: 3,
  aligned: 0,
  added: id,
  unread: 3,
  cover: null,
})

const SERIES = Array.from({ length: 48 }, (_, i) =>
  series(i + 1, `Oshi no Ko ${i + 1}`),
)

/** Navigates the router `locationProbe` is drawn under, as Back or a link would. */
let go: (to: string) => void = () => {}

function locationProbe() {
  function Probe() {
    const { pathname, search } = useLocation()
    const navigate = useNavigate()
    go = (to) => void navigate(to)
    return <output data-testid="location">{pathname + search}</output>
  }
  return <Probe />
}

async function waitFor(check: () => boolean, ms = 3000): Promise<void> {
  const deadline = performance.now() + ms
  while (!check()) {
    if (performance.now() > deadline) throw new Error('waitFor timed out')
    await new Promise((r) => setTimeout(r, 20))
  }
}

async function at(
  path: string,
  width: number,
  height = 800,
): Promise<HTMLElement> {
  await page.viewport(width, height)
  let host: HTMLElement | undefined
  await act(async () => {
    host = mount(
      <MemoryRouter initialEntries={[path]}>
        <Routes>
          <Route
            path="/"
            element={
              <Shell>
                <Library />
                {locationProbe()}
              </Shell>
            }
          />
          <Route
            path="/series/:id"
            element={
              <Shell>
                <Series />
                {locationProbe()}
              </Shell>
            }
          />
        </Routes>
      </MemoryRouter>,
    )
  })
  if (!host) throw new Error('nothing mounted')
  if (width >= 900 && height >= 500) {
    host.style.height = '100%'
  }
  if (path.includes('q=')) {
    await waitFor(
      () =>
        host?.querySelector(`#${SEARCH_BOX_ID}`) !== null &&
        (host?.querySelectorAll('.search-hits .grid > li').length ?? 0) > 0,
    )
  } else if (path === '/' || path.startsWith('/?')) {
    await waitFor(
      () =>
        host?.querySelector(`#${SEARCH_BOX_ID}`) !== null &&
        (host?.querySelectorAll('.grid > li').length ?? 0) >= SERIES.length,
    )
  } else {
    await waitFor(() => host?.querySelector('.page-head') !== null)
  }
  return host
}

describe('floating search hotkey in a browser', () => {
  beforeEach(() => {
    invalidate()
    localStorage.clear()
    vi.mocked(library.status).mockResolvedValue({
      libraries: [
        { id: 1, name: 'Manga', scanned: true },
        { id: 2, name: 'Comics', scanned: true },
      ],
      arrangement: topLevel(1, 2),
      restricted: false,
    })
    vi.mocked(library.home).mockResolvedValue({
      continuing: [],
      added: [],
      read: [],
    })
    vi.mocked(library.grid).mockResolvedValue({
      series: SERIES,
      unfiled: [],
    })
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: { ...series(1, 'Oshi no Ko 1'), titles: [] },
      works: [],
    })
    vi.mocked(library.search).mockImplementation(async (q) => {
      const matched = SERIES.filter((s) =>
        s.title.toLowerCase().includes(q.toLowerCase()),
      )
      return {
        query: q,
        series: matched,
        unfiled: [],
        order: matched.map((s) => ({ kind: 'series' as const, id: s.id })),
      }
    })
  })

  afterEach(() => {
    window.scrollTo(0, 0)
  })

  it('focuses #library-search inline at the top on desktop and blurs on Escape without clearing text', async () => {
    const host = await at('/', 1280, 800)
    const main = host.querySelector<HTMLElement>('main')
    const box = host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
    if (!main || !box) throw new Error('expected main and search box')

    expect(main.scrollTop).toBe(0)
    await withoutAct(() => userEvent.keyboard('/'))

    expect(document.activeElement).toBe(box)
    expect(host.querySelector('label.search-box[data-floating]')).toBeNull()
    expect(main.scrollTop).toBe(0)

    await withoutAct(() => userEvent.keyboard('Oshi no Ko 12'))
    expect(box.value).toBe('Oshi no Ko 12')

    await withoutAct(() => userEvent.keyboard('{Escape}'))
    expect(document.activeElement).not.toBe(box)
    expect(box.value).toBe('Oshi no Ko 12')
  })

  it('floats the same #library-search on desktop when scrolled down without moving scroll, and unfloats on Escape', async () => {
    const host = await at('/', 1280, 800)
    const main = host.querySelector<HTMLElement>('main')
    const box = host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
    if (!main || !box) throw new Error('expected main and search box')

    main.scrollTop = 600
    await new Promise((r) => requestAnimationFrame(() => r(undefined)))
    expect(main.scrollTop).toBe(600)

    await withoutAct(() => userEvent.keyboard('/'))

    const floating = host.querySelector<HTMLLabelElement>(
      'label.search-box[data-floating]',
    )
    expect(floating?.contains(box)).toBe(true)
    expect(document.activeElement).toBe(box)
    expect(main.scrollTop).toBe(600)
    expect(box.getBoundingClientRect().top).toBeGreaterThanOrEqual(0)

    await withoutAct(() => userEvent.keyboard('{Escape}'))

    expect(host.querySelector('label.search-box[data-floating]')).toBeNull()
    expect(document.activeElement).not.toBe(box)
    expect(main.scrollTop).toBe(600)
  })

  it('does not show the floating bar when scrolling without a query', async () => {
    const host = await at('/', 1280, 800)
    const main = host.querySelector<HTMLElement>('main')
    if (!main) throw new Error('expected main')
    main.scrollTop = 600
    await new Promise((r) => requestAnimationFrame(() => r(undefined)))
    expect(main.scrollTop).toBe(600)
    expect(host.querySelector('label.search-box[data-floating]')).toBeNull()
  })

  it('follows scroll when #library-search is focused at the top, even with an empty query', async () => {
    const host = await at('/', 1280, 800)
    const main = host.querySelector<HTMLElement>('main')
    const box = host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
    if (!main || !box) throw new Error('expected main and search box')

    await withoutAct(() => userEvent.keyboard('/'))
    expect(document.activeElement).toBe(box)
    expect(host.querySelector('label.search-box[data-floating]')).toBeNull()

    main.scrollTop = 600
    await waitFor(
      () =>
        host.querySelector('label.search-box[data-floating]')?.contains(box) ===
        true,
    )
    expect(document.activeElement).toBe(box)
    expect(main.scrollTop).toBe(600)

    await withoutAct(() => userEvent.keyboard('{Escape}'))
    expect(host.querySelector('label.search-box[data-floating]')).toBeNull()
    expect(document.activeElement).not.toBe(box)
    expect(main.scrollTop).toBe(600)
  })

  it('docks smoothly without vertical or width jump when scrolling back to the top', async () => {
    const host = await at('/', 960, 800)
    const main = host.querySelector<HTMLElement>('main')
    const box = host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
    if (!main || !box) throw new Error('expected main and search box')

    const inlineRect = box.getBoundingClientRect()
    await withoutAct(() => userEvent.keyboard('/'))
    main.scrollTop = 400
    await waitFor(
      () =>
        host.querySelector('label.search-box[data-floating]')?.contains(box) ===
        true,
    )
    const floatingRect = box.getBoundingClientRect()
    expect(Math.abs(floatingRect.top - inlineRect.top)).toBeLessThanOrEqual(2)
    expect(Math.abs(floatingRect.width - inlineRect.width)).toBeLessThanOrEqual(
      2,
    )

    // Scrolling partway back up (scrollTop=8) must keep it floating at the dock
    // line instead of snapping up prematurely.
    main.scrollTop = 8
    await new Promise((r) => requestAnimationFrame(() => r(undefined)))
    expect(
      host.querySelector('label.search-box[data-floating]')?.contains(box),
    ).toBe(true)
    expect(
      Math.abs(box.getBoundingClientRect().top - inlineRect.top),
    ).toBeLessThanOrEqual(2)

    // Reaching scrollTop=0 docks in place with zero jump.
    main.scrollTop = 0
    await waitFor(
      () => host.querySelector('label.search-box[data-floating]') === null,
    )
    expect(
      Math.abs(box.getBoundingClientRect().top - inlineRect.top),
    ).toBeLessThanOrEqual(2)
  })

  it.each([
    ['focused on / at 1280px', '/', 1280, true],
    ['focused on / at 960px', '/', 960, true],
    ['unfocused on /?q=Oshi at 1280px', '/?q=Oshi', 1280, false],
  ] as const)(
    'does not bump vertically or horizontally on the first scroll down (%s)',
    async (_label, path, width, focusFirst) => {
      const host = await at(path, width, 800)
      const main = host.querySelector<HTMLElement>('main')
      const box = host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
      if (!main || !box) throw new Error('expected main and search box')

      const before = box.getBoundingClientRect()
      if (focusFirst) {
        await withoutAct(() => userEvent.keyboard('/'))
        expect(document.activeElement).toBe(box)
      }
      const afterFocus = box.getBoundingClientRect()
      expect(Math.abs(afterFocus.top - before.top)).toBeLessThanOrEqual(0.5)
      expect(Math.abs(afterFocus.left - before.left)).toBeLessThanOrEqual(0.5)
      expect(Math.abs(afterFocus.width - before.width)).toBeLessThanOrEqual(0.5)

      const samples: Array<{
        scrollTop: number
        top: number
        left: number
        width: number
      }> = []
      const record = () => {
        const r = box.getBoundingClientRect()
        samples.push({
          scrollTop: main.scrollTop,
          top: r.top,
          left: r.left,
          width: r.width,
        })
      }
      main.addEventListener('scroll', record, { capture: true })
      await mouse.moveTo(Math.round(width / 2), 400)
      await mouse.wheel(120)
      await waitFor(
        () =>
          main.scrollTop > 0 &&
          host
            .querySelector('label.search-box[data-floating]')
            ?.contains(box) === true,
      )
      record()
      main.removeEventListener('scroll', record, { capture: true })

      expect(samples.length).toBeGreaterThan(0)
      for (const sample of samples) {
        expect(
          Math.abs(sample.top - before.top),
          `${path} @ ${width}px scrollTop=${sample.scrollTop}: top=${sample.top} vs before=${before.top}`,
        ).toBeLessThanOrEqual(0.5)
        expect(
          Math.abs(sample.left - before.left),
          `${path} @ ${width}px scrollTop=${sample.scrollTop}: left=${sample.left} vs before=${before.left}`,
        ).toBeLessThanOrEqual(0.5)
        expect(
          Math.abs(sample.width - before.width),
          `${path} @ ${width}px scrollTop=${sample.scrollTop}: width=${sample.width} vs before=${before.width}`,
        ).toBeLessThanOrEqual(0.5)
      }
    },
  )

  it('keeps a pinned search bar aligned across desktop resize and releases pin on phone width', async () => {
    const host = await at('/?q=Oshi', 1280, 800)
    const box = host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
    const selectButton = host.querySelector<HTMLButtonElement>('.select-entry')
    if (!box || !selectButton)
      throw new Error('expected search box and Select button')

    await waitFor(
      () => host.querySelector('label.search-box[data-pinned]') !== null,
    )

    await page.viewport(920, 800)
    await waitFor(() => {
      const boxRect = box.getBoundingClientRect()
      const selectRect = selectButton.getBoundingClientRect()
      return boxRect.right < selectRect.left
    })
    expect(box.getBoundingClientRect().right).toBeLessThan(
      selectButton.getBoundingClientRect().left,
    )

    // Crossing into phone layout releases data-pinned so inline flow takes over.
    await page.viewport(390, 844)
    await waitFor(
      () => host.querySelector('label.search-box[data-pinned]') === null,
    )
    expect(box.getBoundingClientRect().right).toBeLessThan(
      selectButton.getBoundingClientRect().left,
    )
  })

  it('layers the floating bar below the phone drawer and re-pins after exiting Select mode', async () => {
    const host = await at('/?q=Oshi', 1280, 800)
    const selectButton = host.querySelector<HTMLButtonElement>('.select-entry')
    if (!selectButton) throw new Error('expected Select button')

    await waitFor(
      () => host.querySelector('label.search-box[data-pinned]') !== null,
    )

    // Enter Select mode (unmounts SearchBar), press / then Escape, then exit Select mode.
    await withoutAct(() => userEvent.click(selectButton))
    expect(host.querySelector(`#${SEARCH_BOX_ID}`)).toBeNull()
    await withoutAct(() => userEvent.keyboard('/'))
    expect(host.querySelector('label.search-box[data-floating]')).not.toBeNull()
    await withoutAct(() => userEvent.keyboard('{Escape}'))
    expect(host.querySelector('label.search-box[data-floating]')).toBeNull()

    await withoutAct(() => userEvent.click(selectButton))
    await waitFor(
      () => host.querySelector('label.search-box[data-pinned]') !== null,
    )

    // On phone layout while floating, z-index sits below the phone bar and drawer scrim.
    const main = host.querySelector<HTMLElement>('main')
    if (!main) throw new Error('expected main')
    main.scrollTop = 400
    await waitFor(
      () => host.querySelector('label.search-box[data-floating]') !== null,
    )
    const floating = host.querySelector<HTMLElement>(
      'label.search-box[data-floating]',
    )
    if (!floating) throw new Error('expected floating search box')
    expect(Number(getComputedStyle(floating).zIndex)).toBeLessThan(10)
  })

  it('auto-floats while searching and scrolling down, and hides on Escape until /', async () => {
    const host = await at('/?q=Oshi', 1280, 800)
    const main = host.querySelector<HTMLElement>('main')
    const box = host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
    if (!main || !box) throw new Error('expected main and search box')

    main.scrollTop = 600
    await waitFor(
      () =>
        host.querySelector('label.search-box[data-floating]')?.contains(box) ===
        true,
    )
    expect(document.activeElement).not.toBe(box)
    expect(main.scrollTop).toBe(600)

    // Pressing Escape hides the floating bar without moving scroll.
    await withoutAct(() => userEvent.keyboard('{Escape}'))
    expect(host.querySelector('label.search-box[data-floating]')).toBeNull()
    expect(main.scrollTop).toBe(600)

    // Scrolling further down keeps it hidden.
    main.scrollTop = 750
    await new Promise((r) => requestAnimationFrame(() => r(undefined)))
    expect(host.querySelector('label.search-box[data-floating]')).toBeNull()

    // Pressing / brings it back focused without scrolling.
    await withoutAct(() => userEvent.keyboard('/'))
    expect(
      host.querySelector('label.search-box[data-floating]')?.contains(box),
    ).toBe(true)
    expect(document.activeElement).toBe(box)
    expect(main.scrollTop).toBe(750)
  })

  it('shows search results from the top when typing from a scrolled grid, and restores grid scroll when cleared', async () => {
    const host = await at('/', 1280, 800)
    const main = host.querySelector<HTMLElement>('main')
    const box = host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
    if (!main || !box) throw new Error('expected main and search box')

    main.scrollTop = 600
    await new Promise((r) => requestAnimationFrame(() => r(undefined)))
    expect(main.scrollTop).toBe(600)

    await withoutAct(() => userEvent.keyboard('/'))
    expect(
      host.querySelector('label.search-box[data-floating]')?.contains(box),
    ).toBe(true)

    await withoutAct(() => userEvent.keyboard('Oshi no Ko 48'))
    await waitFor(
      () =>
        host
          .querySelector('.search-hits .grid li')
          ?.textContent?.includes('Oshi no Ko 48') === true,
    )
    expect(main.scrollTop).toBe(0)
    expect(host.querySelector('label.search-box[data-floating]')).toBeNull()
    expect(document.activeElement).toBe(box)

    // Clearing the query restores the saved grid scroll and re-floats the focused box.
    await withoutAct(() => userEvent.clear(box))
    await waitFor(
      () =>
        host.querySelector('.search-hits') === null &&
        host.querySelectorAll('.grid > li').length >= SERIES.length,
    )
    expect(main.scrollTop).toBe(600)
    expect(
      host.querySelector('label.search-box[data-floating]')?.contains(box),
    ).toBe(true)
    expect(document.activeElement).toBe(box)

    await withoutAct(() => userEvent.keyboard('{Escape}'))
    expect(host.querySelector('label.search-box[data-floating]')).toBeNull()
    expect(document.activeElement).not.toBe(box)
    expect(main.scrollTop).toBe(600)
  })

  it('draws the focused box at the top in every frame as clearing the query restores the grid scroll', async () => {
    const host = await at('/', 1280, 800)
    const main = host.querySelector<HTMLElement>('main')
    const box = host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
    if (!main || !box) throw new Error('expected main and search box')
    const inlineTop = box.getBoundingClientRect().top

    main.scrollTop = 600
    await new Promise((r) => requestAnimationFrame(() => r(undefined)))
    await withoutAct(() => userEvent.keyboard('/'))
    await withoutAct(() => userEvent.keyboard('Oshi no Ko 48'))
    await waitFor(() => host.querySelector('.search-hits .grid li') !== null)
    expect(main.scrollTop).toBe(0)

    // Read in the frame callback, which runs after the frame's scroll events
    // and before it is drawn. React commits what a scroll handler sets in a
    // later task, so a box only that handler floats is still missing here.
    const frames: Array<{ scrollTop: number; floating: boolean; top: number }> =
      []
    let next = 0
    const sample = () => {
      if (host.querySelector('.search-hits') === null) {
        frames.push({
          scrollTop: main.scrollTop,
          floating: box.closest('label[data-floating]') !== null,
          top: Math.round(box.getBoundingClientRect().top - inlineTop),
        })
      }
      next = requestAnimationFrame(sample)
    }
    next = requestAnimationFrame(sample)
    beforeUnmount(() => cancelAnimationFrame(next))

    await withoutAct(() => userEvent.clear(box))
    await waitFor(() => frames.length >= 5)

    expect(frames).toEqual(
      frames.map(() => ({ scrollTop: 600, floating: true, top: 0 })),
    )
    expect(document.activeElement).toBe(box)
  })

  it('opens the matching floating bar on /series/1?library=2 and submits to /?library=2&q=…', async () => {
    const host = await at('/series/1?library=2', 1280, 800)

    await withoutAct(() => userEvent.keyboard('/'))
    const input = host.querySelector<HTMLInputElement>(
      'label.search-box[data-floating] input[type="search"]',
    )
    expect(input?.placeholder).toBe('Search Comics')
    expect(document.activeElement).toBe(input)

    await withoutAct(() => userEvent.keyboard('Oshi no Ko 7{Enter}'))
    await waitFor(
      () =>
        host.querySelector('[data-testid="location"]')?.textContent ===
        '/?library=2&q=Oshi+no+Ko+7',
    )
    expect(host.querySelector('label.search-box[data-floating]')).toBeNull()
  })

  describe('on a group’s page', () => {
    beforeEach(() => {
      vi.mocked(library.status).mockResolvedValue({
        libraries: [
          { id: 1, name: 'Manga', scanned: true },
          { id: 2, name: 'Comics', scanned: true },
        ],
        arrangement: [
          { kind: 'group', id: 7, name: 'Shelves', libraries: [1] },
          { kind: 'group', id: 8, name: 'Long boxes', libraries: [2] },
        ],
        restricted: false,
      })
    })

    /** `/?group=7` scrolled to 600, with a search typed into its floating box. */
    async function searchedFromScrolled() {
      const host = await at('/?group=7', 1280, 800)
      const main = host.querySelector<HTMLElement>('main')
      const box = host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
      if (!main || !box) throw new Error('expected main and search box')
      expect(box.placeholder).toBe('Search Shelves')
      main.scrollTop = 600
      await new Promise((r) => requestAnimationFrame(() => r(undefined)))
      await withoutAct(() => userEvent.keyboard('/'))
      expect(
        host.querySelector('label.search-box[data-floating]')?.contains(box),
      ).toBe(true)
      await withoutAct(() => userEvent.keyboard('Oshi no Ko 4'))
      await waitFor(
        () =>
          host.querySelector('.search-hits .grid li') !== null &&
          main.scrollTop === 0,
      )
      expect(host.querySelector('[data-testid="location"]')?.textContent).toBe(
        '/?group=7&q=Oshi+no+Ko+4',
      )
      return { host, main, box }
    }

    it('restores the grid scroll when the search is cleared', async () => {
      const { host, main, box } = await searchedFromScrolled()

      await withoutAct(() => userEvent.clear(box))
      await waitFor(
        () =>
          host.querySelector('.search-hits') === null &&
          host.querySelectorAll('.grid > li').length >= SERIES.length,
      )

      expect(main.scrollTop).toBe(600)
      expect(host.querySelector('[data-testid="location"]')?.textContent).toBe(
        '/?group=7',
      )
    })

    it('does not restore one group’s scroll to another whose search is cleared', async () => {
      const { host, main } = await searchedFromScrolled()

      await withoutAct(() => go('/?group=8&q=Oshi'))
      const box = () =>
        host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
      await waitFor(
        () =>
          box()?.placeholder === 'Search Long boxes' &&
          box()?.value === 'Oshi' &&
          host.querySelectorAll('.search-hits .grid > li').length ===
            SERIES.length,
      )
      const there = box()
      if (!there) throw new Error('expected the other group’s search box')
      await withoutAct(() => userEvent.clear(there))
      await waitFor(
        () =>
          host.querySelector('.search-hits') === null &&
          host.querySelectorAll('.grid > li').length >= SERIES.length,
      )
      await new Promise((r) => requestAnimationFrame(() => r(undefined)))

      expect(host.querySelector('[data-testid="location"]')?.textContent).toBe(
        '/?group=8',
      )
      expect(main.scrollTop).toBe(0)
    })
  })

  it('floats #library-search on phone layout when scrolled past it without changing window.scrollY', async () => {
    const host = await at('/', 390, 844)
    const box = host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
    if (!box) throw new Error('expected search box')

    window.scrollTo(0, 600)
    await new Promise((r) => requestAnimationFrame(() => r(undefined)))
    const scrolledY = window.scrollY
    expect(scrolledY).toBeGreaterThanOrEqual(500)

    await withoutAct(() => userEvent.keyboard('/'))

    expect(
      host.querySelector('label.search-box[data-floating]')?.contains(box),
    ).toBe(true)
    expect(document.activeElement).toBe(box)
    expect(window.scrollY).toBe(scrolledY)

    await withoutAct(() => userEvent.keyboard('{Escape}'))

    expect(host.querySelector('label.search-box[data-floating]')).toBeNull()
    expect(document.activeElement).not.toBe(box)
    expect(window.scrollY).toBe(scrolledY)
  })

  it('floats #library-search below the sticky phone bar when partially occluded behind it', async () => {
    const host = await at('/', 390, 844)
    const box = host.querySelector<HTMLInputElement>(`#${SEARCH_BOX_ID}`)
    if (!box) throw new Error('expected search box')

    await mouse.moveTo(200, 400)
    await mouse.wheel(300)
    await waitFor(() => window.scrollY >= 200)
    await mouse.wheel(-(window.scrollY - 26))
    await waitFor(() => {
      const line = barLine()
      const boxRect = box.getBoundingClientRect()
      return (
        line !== null &&
        line > 0 &&
        boxRect.top > 0 &&
        boxRect.top < line &&
        boxRect.bottom > line
      )
    })

    const line = barLine()
    const scrollBefore = window.scrollY
    await withoutAct(() => userEvent.keyboard('/'))

    const floating = host.querySelector<HTMLLabelElement>(
      'label.search-box[data-floating]',
    )
    expect(floating?.contains(box)).toBe(true)
    expect(document.activeElement).toBe(box)
    expect(window.scrollY).toBe(scrollBefore)
    if (line !== null) {
      expect(floating?.getBoundingClientRect().top).toBeGreaterThanOrEqual(line)
    }
  })

  it('does not steal / while Shell is hidden in Activity mode="hidden"', async () => {
    await page.viewport(1280, 800)
    const siblingKeys: string[] = []
    const onSiblingKey = (event: KeyboardEvent) => {
      if (event.key === '/') siblingKeys.push(event.key)
    }
    window.addEventListener('keydown', onSiblingKey)
    try {
      const tree = (mode: 'visible' | 'hidden') => (
        <MemoryRouter initialEntries={['/']}>
          <Activity mode={mode}>
            <Shell>
              <Library />
            </Shell>
          </Activity>
        </MemoryRouter>
      )
      let host: HTMLElement | undefined
      await act(async () => {
        host = mount(tree('visible'))
      })
      if (!host) throw new Error('nothing mounted')
      await waitFor(() => host?.querySelector(`#${SEARCH_BOX_ID}`) !== null)

      await act(async () => {
        rerender(tree('hidden'))
      })
      await new Promise((r) => requestAnimationFrame(() => r(undefined)))

      await withoutAct(() => userEvent.keyboard('/'))

      expect(siblingKeys).toEqual(['/'])
      expect(host.querySelector('label.search-box[data-floating]')).toBeNull()
    } finally {
      window.removeEventListener('keydown', onSiblingKey)
    }
  })
})
