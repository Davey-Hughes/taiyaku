import { beforeEach, expect, it, onTestFinished, vi } from 'vitest'
import { page } from 'vitest/browser'
import * as aboutApi from '../src/about'
import type { Me } from '../src/api'
import '../src/index.css'
import * as library from '../src/library'
import { ABOUT } from './support/about'
import { settleUntil } from './support/async'
import { byHand } from './support/byHand'
import { inProgress, seriesCard } from './support/continueRow'
import { homePage } from './support/homePage'
import { mouse } from './support/mouse'
import { areaOf, pointerRulesAs } from './support/pointer'
import { serveFeed } from './support/scanFeed'
import { seriesPage } from './support/seriesPage'
import { tapAt } from './support/touch'
import { topLevel } from './support/arrangement'

vi.mock('../src/about', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/about')>()),
  about: vi.fn(),
}))

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  status: vi.fn(),
  home: vi.fn(),
  grid: vi.fn(),
  oneSeries: vi.fn(),
}))

const BOOKS = inProgress(10)
const READER: Me = {
  user_id: 2,
  admin: false,
  can_download: false,
  can_stream: true,
  can_stamp: false,
}

beforeEach(() => {
  serveFeed({ ended: 0, libraries: [] })
  vi.mocked(aboutApi.about).mockResolvedValue(ABOUT)
  vi.mocked(library.status).mockResolvedValue({
    libraries: [{ id: 1, name: 'Volumes', scanned: true }],
    arrangement: topLevel(1),
    restricted: false,
  })
  vi.mocked(library.home).mockResolvedValue({
    continuing: [],
    added: [],
    read: [],
  })
  vi.mocked(library.grid).mockResolvedValue({
    series: [],
    unfiled: BOOKS.map((book) => ({ ...book, volume: null })),
  })
  vi.mocked(library.oneSeries).mockResolvedValue({
    series: { ...seriesCard(7), works: BOOKS.length, titles: [] },
    works: BOOKS,
  })
})

const button = (name: string) => page.getByRole('button', { name, exact: true })
const area = (el: Element) => areaOf(el.getBoundingClientRect())

// The normal browser project hides scrollbars; here the document really
// loses width to one. The toolbar has to fit what's left, as its head does.
it.each([
  { kind: 'Library', width: 320, available: 273, pointer: 'mouse' },
  { kind: 'Library', width: 304, available: 257, pointer: 'phone' },
  { kind: 'Series', width: 320, available: 273, pointer: 'mouse' },
  { kind: 'Series', width: 304, available: 257, pointer: 'phone' },
] as const)(
  'keeps the $kind head and covers still with $available px beside a classic scrollbar ($pointer)',
  async ({ kind, width, available, pointer }) => {
    onTestFinished(pointerRulesAs(pointer))
    const host =
      kind === 'Library'
        ? await homePage({ width, browse: { panel: 'button' } })
        : await seriesPage({
            width,
            panel: 'button',
            layout: 'grid',
            who: READER,
          })
    const main = host.querySelector('main') as HTMLElement
    const cover =
      kind === 'Library' ? '.grid .cover-box' : '.volumes .cover-box'
    await settleUntil(
      `the ${kind} grid`,
      () => main.querySelectorAll(cover).length === BOOKS.length,
      2000,
    )
    await document.fonts.ready
    const root = document.documentElement
    const head = main.querySelector('.page-head') as HTMLElement
    expect(root.scrollHeight).toBeGreaterThan(root.clientHeight)
    expect(window.innerWidth - root.clientWidth).toBeGreaterThan(0)
    expect(area(head).width, 'available width inside the page padding').toBe(
      available,
    )
    const geometry = () => ({
      head: area(head),
      title: area(head.querySelector('h1') as HTMLElement),
      firstCover: area(main.querySelector(cover) as HTMLElement),
    })
    const noSidewaysScroll = () => {
      expect.soft(root.scrollWidth).toBe(root.clientWidth)
      expect.soft(main.scrollWidth).toBe(main.clientWidth)
    }
    const idleControls = () =>
      [button('Select').element(), button('View').element()].map(area)
    const idle = geometry()
    const idleActions = idleControls()
    noSidewaysScroll()

    const [toggle] = idleActions
    const x = toggle.left + toggle.width / 2
    const y = toggle.top + toggle.height / 2
    const sameClick = () =>
      pointer === 'phone'
        ? tapAt(x, y)
        : byHand(async () => {
            await mouse.moveTo(x, y)
            await mouse.press()
            await mouse.release()
          })
    await sameClick()
    expect(button('Select').element().getAttribute('aria-pressed')).toBe('true')
    expect.soft(area(button('Select').element())).toEqual(toggle)
    await sameClick()
    expect(button('Select').element().getAttribute('aria-pressed')).toBe(
      'false',
    )
    expect.soft(geometry(), 'after cancelling empty selection').toEqual(idle)

    await sameClick()
    expect.soft(geometry(), 'on entry').toEqual(idle)
    const count = page.getByRole('status').element()
    const actions = [
      button('Select').element(),
      button('Mark as read').element(),
      button('Mark as unread').element(),
    ]
    const controls = () => [count, ...actions].map(area)
    const active = controls()
    const keepActionsInHead = () => {
      for (const box of controls()) {
        expect.soft(box.left).toBeGreaterThanOrEqual(idle.head.left)
        expect.soft(box.right).toBeLessThanOrEqual(idle.head.right)
        expect.soft(box.top).toBeGreaterThanOrEqual(idle.head.top)
        expect.soft(box.bottom).toBeLessThanOrEqual(idle.head.bottom)
      }
      noSidewaysScroll()
    }
    expect(count.textContent).toBe('0 selected')
    keepActionsInHead()
    for (const action of actions.slice(1)) {
      const label = document.createRange()
      label.selectNodeContents(action)
      expect
        .soft(label.getClientRects().length, action.textContent ?? '')
        .toBeLessThanOrEqual(2)
    }
    if (pointer === 'phone') {
      for (const action of actions) {
        const box = area(action)
        expect.soft(box.width).toBeGreaterThanOrEqual(44)
        expect.soft(box.height).toBeGreaterThanOrEqual(44)
      }
    }

    for (const selected of [1, 9, 10]) {
      await byHand(async () => {
        await button(BOOKS[selected - 1].title).click(
          selected === 1 ? {} : { modifiers: ['Shift'] },
        )
        window.scrollTo(0, 0)
      })
      expect(count.textContent).toBe(`${selected} selected`)
      expect.soft(geometry(), `at ${selected} selected`).toEqual(idle)
      expect.soft(controls(), `at ${selected} selected`).toEqual(active)
      keepActionsInHead()
    }

    await sameClick()
    expect(button('Select').element().getAttribute('aria-pressed')).toBe(
      'false',
    )
    expect.soft(geometry(), 'on exit').toEqual(idle)
    expect(idleControls(), 'idle actions on exit').toEqual(idleActions)
    expect(button('Select').element()).toBe(document.activeElement)
    noSidewaysScroll()
  },
)
