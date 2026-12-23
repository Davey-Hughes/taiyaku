import { Route, useParams } from 'react-router'
import { beforeEach, expect, it, onTestFinished, vi } from 'vitest'
import { cdp, page, userEvent } from 'vitest/browser'
import * as aboutApi from '../src/about'
import type { Me } from '../src/api'
import '../src/index.css'
import * as library from '../src/library'
import { ABOUT } from './support/about'
import { deferred, flush, settleUntil } from './support/async'
import { byHand, pointAt } from './support/byHand'
import { channels } from './support/colour'
import { inProgress, seriesCard } from './support/continueRow'
import { apart, drawn as pixelsOf, pixelAt } from './support/drawn'
import { besideGutter } from './support/gutter'
import { homePage } from './support/homePage'
import {
  eachFrame,
  frames,
  reducedMotion,
  scrollerOf,
  scripted,
  sizeFrame,
} from './support/motion'
import { mouse } from './support/mouse'
import { areaOf, pointerRulesAs, pressArea } from './support/pointer'
import { serveFeed } from './support/scanFeed'
import { rootFontAt } from './support/rootFont'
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
  markCovers: vi.fn(),
}))

vi.mock('../src/curation', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/curation')>()),
  listProposals: async () => ({ proposals: [], counts: {} }),
}))

const READER: Me = {
  user_id: 2,
  admin: false,
  can_download: false,
  can_stream: true,
  can_stamp: false,
}
const ADMIN: Me = {
  ...READER,
  user_id: 1,
  admin: true,
}
const LONG_TITLE =
  'The chronicles of a distant library, its travelling readers and the stories they left behind'
const CONTINUING = inProgress(12)
const BOOKS = inProgress(3).map((work, i) => ({
  ...work,
  id: 200 + i,
  slug: `book-${i + 1}`,
  title: [`A book: ${LONG_TITLE}`, 'Middle book', 'Z book'][i],
  volume: null,
}))
const SERIES = [
  { ...seriesCard(7), title: `B series: ${LONG_TITLE}` },
  { ...seriesCard(8), title: 'Y series' },
]
const REFUSAL = 'The mark was refused. Try again.'

beforeEach(() => {
  vi.resetAllMocks()
  serveFeed({ ended: 0, libraries: [] })
  vi.mocked(aboutApi.about).mockResolvedValue(ABOUT)
  vi.mocked(library.status).mockResolvedValue({
    libraries: [{ id: 1, name: 'Volumes', scanned: true }],
    arrangement: topLevel(1),
    restricted: false,
  })
  vi.mocked(library.home).mockResolvedValue(homeWith(CONTINUING))
  vi.mocked(library.grid).mockResolvedValue({ series: SERIES, unfiled: BOOKS })
  vi.mocked(library.oneSeries).mockResolvedValue({
    series: { ...SERIES[0], titles: [] },
    works: BOOKS,
  })
})

function homeWith(continuing: library.WorkCard[]): library.HomeLists {
  return { continuing, added: [], read: [] }
}

function openedReader() {
  function Opened() {
    return <h1>Opened {useParams().slug}</h1>
  }
  return <Opened />
}

function need<T extends Element = HTMLElement>(
  host: ParentNode,
  selector: string,
): T {
  const el = host.querySelector<T>(selector)
  if (el === null) throw new Error(`Missing ${selector}`)
  return el
}

async function drawn(
  kind: 'Library' | 'Series',
  width: number,
  who = READER,
  books: readonly library.WorkCard[] = BOOKS,
) {
  await mouse.moveTo(0, 0)
  const host =
    kind === 'Library'
      ? await homePage({
          width,
          who,
          browse: {
            seriesAndBooks: 'apart',
            panel: 'off',
            showFullGridTitles: true,
          },
          routes: <Route path="/read/:slug" element={openedReader()} />,
        })
      : await seriesPage({
          width,
          height: 1000,
          who,
          panel: 'off',
          layout: 'grid',
        })
  const grid = kind === 'Library' ? '.grid' : '.volumes'
  await settleUntil(
    `${kind} covers`,
    () =>
      host.querySelectorAll(`${grid} .cover-box`).length ===
        books.length + (kind === 'Library' ? SERIES.length : 0) &&
      (kind === 'Series' ||
        host.querySelectorAll('.continue > ul > li').length ===
          CONTINUING.length),
    2000,
  )
  await document.fonts.ready
  await frames(2)
  return host
}

const button = (name: string) => page.getByRole('button', { name, exact: true })
const click = (name: string) => byHand(() => button(name).click())
const keys = (sequence: string) => byHand(() => userEvent.keyboard(sequence))

function center(box: Pick<DOMRect, 'left' | 'top' | 'width' | 'height'>) {
  return [box.left + box.width / 2, box.top + box.height / 2]
}

async function tap(el: Element) {
  const { x, y, width, height } = el.getBoundingClientRect()
  await tapAt(x + width / 2, y + height / 2)
}

function geometry(host: HTMLElement) {
  return {
    head: need(host, '.page-head').getBoundingClientRect().height,
    covers: Array.from(host.querySelectorAll('.cover-box'), (cover) =>
      areaOf(cover.getBoundingClientRect()),
    ),
    continueLeft: host.querySelector('.continue > ul')?.scrollLeft,
  }
}

function textRange(el: Element) {
  const range = document.createRange()
  range.selectNodeContents(el)
  return range
}

it.each([
  { kind: 'Library', width: 390 },
  { kind: 'Library', width: 1280 },
  { kind: 'Series', width: 390 },
  { kind: 'Series', width: 1280 },
] as const)(
  '$kind holds its head and covers in place at $width px through entry, a failed mark and cancel',
  async ({ kind, width }) => {
    onTestFinished(pointerRulesAs(width === 390 ? 'phone' : 'mouse'))
    const host = await drawn(kind, width)
    if (kind === 'Library') {
      const row = need(host, '.continue > ul')
      row.scrollLeft = 80
      expect(row.scrollLeft).toBe(80)
      expect(host.querySelectorAll('.grid')).toHaveLength(2)
    }
    const before = geometry(host)
    const response = deferred<void>()
    vi.mocked(library.markCovers).mockReturnValueOnce(response.promise)

    await click('Select')
    expect(geometry(host), 'after entry').toEqual(before)
    if (kind === 'Series') {
      await expect
        .element(page.getByRole('heading', { level: 1 }))
        .toHaveTextContent(SERIES[0].title)
    }
    // Select an in-view cover without moving the page or the Continue strip.
    await click(kind === 'Library' ? CONTINUING[1].title : BOOKS[0].title)
    await click('Mark as read')
    await expect.element(button('Mark as read')).toBeDisabled()
    expect(geometry(host), 'while waiting for the mark').toEqual(before)

    await flush(() => response.reject(new Error(REFUSAL)))
    await expect.element(page.getByRole('alert')).toHaveTextContent(REFUSAL)
    await expect.element(button('Mark as read')).toBeEnabled()
    await expect.element(button('Mark as unread')).toBeEnabled()
    expect(geometry(host), 'with the retry alert drawn').toEqual(before)

    await click('Select')
    await expect.element(page.getByRole('alert')).not.toBeInTheDocument()
    expect(document.activeElement).toBe(need(host, '.select-entry'))
    expect(geometry(host), 'after cancel').toEqual(before)
  },
)

it.each([390, 1280])(
  'Series holds its admin head and covers in place at %d px through Select entry, a failed mark and cancel',
  async (width) => {
    onTestFinished(pointerRulesAs(width === 390 ? 'phone' : 'mouse'))
    const host = await drawn('Series', width, ADMIN)
    expect(host.querySelector('.series-cover-button')).not.toBeNull()
    const before = geometry(host)
    const response = deferred<void>()
    vi.mocked(library.markCovers).mockReturnValueOnce(response.promise)

    await click('Select')
    expect(host.querySelector('.series-cover-button')).toBeNull()
    expect(geometry(host), 'after entry').toEqual(before)

    await click(BOOKS[0].title)
    await click('Mark as read')
    await expect.element(button('Mark as read')).toBeDisabled()
    expect(geometry(host), 'while waiting for the mark').toEqual(before)

    await flush(() => response.reject(new Error(REFUSAL)))
    await expect.element(page.getByRole('alert')).toHaveTextContent(REFUSAL)
    expect(geometry(host), 'with the retry alert drawn').toEqual(before)

    await click('Select')
    await expect.element(page.getByRole('alert')).not.toBeInTheDocument()
    expect(host.querySelector('.series-cover-button')).not.toBeNull()
    expect(document.activeElement).toBe(need(host, '.select-entry'))
    expect(geometry(host), 'after cancel').toEqual(before)
  },
)

it.each(['Library', 'Series'] as const)(
  '%s can enter empty by touch and exits on the final tap',
  async (kind) => {
    onTestFinished(pointerRulesAs('phone'))
    const host = await drawn(kind, 390)
    const entry = need(host, '.select-entry')
    const tile = need(host, kind === 'Library' ? '.continue li' : '.volumes li')
    const dot = () => need(tile, '.cover-dot')
    const checkHidden = () =>
      expect(dot().checkVisibility({ opacityProperty: true })).toBe(false)

    // A finger can leave a compatibility hover behind. Even a hovered
    // cover must keep its shortcut out of the way on a touch-only device.
    await pointAt(need(tile, '.cover-missing'))
    expect(tile.matches(':hover')).toBe(true)
    checkHidden()
    await tap(entry)
    const toggle = need(tile, '.cover-toggle')
    expect(need(host, '.select-count').textContent).toBe('0 selected')
    await expect.element(button('Mark as read')).toBeDisabled()
    await tap(need(tile, '.cover-missing'))
    expect(toggle.getAttribute('aria-pressed')).toBe('true')
    await tap(need(tile, '.cover-missing'))
    expect(host.querySelector('.select-row')).toBeNull()
    expect(document.activeElement).toBe(need(host, '.select-entry'))
    expect(vi.mocked(library.markCovers)).not.toHaveBeenCalled()
    expect(tile.querySelector('a')).not.toBeNull()
    checkHidden()
    const [x, y] = center(entry.getBoundingClientRect())
    await tapAt(x, y)
    expect(button('Select').element().getAttribute('aria-pressed')).toBe('true')
    await tapAt(x, y)
    expect(button('Select').element().getAttribute('aria-pressed')).toBe(
      'false',
    )
    expect(document.activeElement).toBe(entry)
    expect(host.querySelector('.select-row')).toBeNull()
    checkHidden()
  },
)

it.each(['Library', 'Series'] as const)(
  '%s cancels empty and populated selection at the original mouse position',
  async (kind) => {
    onTestFinished(pointerRulesAs('mouse'))
    if (kind === 'Series') {
      vi.mocked(library.oneSeries).mockResolvedValue({
        series: { ...SERIES[0], title: 'A short series', titles: [] },
        works: BOOKS,
      })
    }
    const host = await drawn(kind, 1280)
    const select = button('Select').element()
    const [x, y] = center(select.getBoundingClientRect())
    const background = () => getComputedStyle(select).backgroundColor
    const idleBackground = background()
    const sameClick = () =>
      byHand(async () => {
        await mouse.moveTo(x, y)
        await mouse.press()
        await mouse.release()
      })
    const pressed = (value: boolean) => {
      const visible = button('Select').element()
      expect(visible).toBe(select)
      expect(visible.getAttribute('aria-pressed')).toBe(String(value))
      expect(document.activeElement).toBe(select)
      expect(document.elementFromPoint(x, y)).toBe(select)
    }

    await sameClick()
    pressed(true)
    expect(background()).not.toBe(idleBackground)
    const count = need(host, '.select-count')
    expect(count.textContent).toBe('0 selected')
    expect(center(count.getBoundingClientRect())[1]).toBeCloseTo(y, 1)
    expect(
      page.getByRole('button', { name: 'Cancel selection' }).query(),
    ).toBeNull()
    await sameClick()
    pressed(false)
    expect(background()).toBe(idleBackground)
    expect(host.querySelector('.select-row')).toBeNull()

    await sameClick()
    await click(BOOKS[0].title)
    await click(BOOKS[1].title)
    expect(host.querySelector('.select-count')?.textContent).toBe('2 selected')
    scrollerOf(host).scrollTo(0, 0)
    await frames(2)
    await sameClick()
    pressed(false)
    expect(host.querySelector('.select-row')).toBeNull()
    expect(host.querySelector('.cover-toggle')).toBeNull()
    await sameClick()
    await byHand(() => button(BOOKS[2].title).click({ modifiers: ['Shift'] }))
    expect(host.querySelector('.select-count')?.textContent).toBe('1 selected')
    expect(vi.mocked(library.markCovers)).not.toHaveBeenCalled()
  },
)

it.each(['Library', 'Series'] as const)(
  '%s keeps keyboard focus and a focus ring on Select across Space and Enter',
  async (kind) => {
    const host = await drawn(kind, 1280)
    const select = button('Select').element() as HTMLButtonElement
    const before = select.getBoundingClientRect().toJSON()
    select.focus()
    await keys(' ')
    expect(button('Select').element().getAttribute('aria-pressed')).toBe('true')
    expect(document.activeElement).toBe(select)
    expect(select.matches(':focus-visible')).toBe(true)
    const focus = getComputedStyle(select)
    expect(focus.outlineStyle).not.toBe('none')
    expect(Number.parseFloat(focus.outlineWidth)).toBeGreaterThan(0)
    expect(select.getBoundingClientRect().toJSON()).toEqual(before)
    await keys('{Enter}')
    expect(button('Select').element().getAttribute('aria-pressed')).toBe(
      'false',
    )
    expect(document.activeElement).toBe(select)
    expect(host.querySelector('.select-row')).toBeNull()
    expect(vi.mocked(library.markCovers)).not.toHaveBeenCalled()
  },
)

it.each([
  { width: 606, available: 559, stacked: true },
  { width: 607, available: 560, stacked: true },
  { width: 718, available: 671, stacked: true },
  { width: 719, available: 672, stacked: false },
])(
  'Series gives the idle title room with $available px for the heading and controls',
  async ({ width, available, stacked }) => {
    onTestFinished(pointerRulesAs('mouse'))
    const host = await drawn('Series', besideGutter(width))
    const head = need(host, '.page-head')
    const title = need(head, 'h1')
    const select = button('Select').element()
    const view = button('View').element()
    const area = (element: Element) => areaOf(element.getBoundingClientRect())
    expect(area(head).width).toBe(available)
    expect(
      area(title).width,
      'room for the idle Series title',
    ).toBeGreaterThanOrEqual(268)
    expect(getComputedStyle(title).fontSize).toBe(
      available < 560 ? '24px' : '32px',
    )
    const idleView = area(view)
    expect(area(select).right).toBeLessThan(idleView.left)
    expect(center(select.getBoundingClientRect())[1]).toBeCloseTo(
      center(view.getBoundingClientRect())[1],
      1,
    )

    const layout = () => ({
      ...geometry(host),
      title: area(title),
      titleLines: [...textRange(title).getClientRects()].map(areaOf),
      toggle: area(select),
    })
    const idle = layout()
    const sameClick = () =>
      byHand(async () => {
        await mouse.press()
        await mouse.release()
      })
    await pointAt(select)
    await sameClick()
    expect(select.getAttribute('aria-pressed')).toBe('true')
    expect(layout()).toEqual(idle)
    const read = button('Mark as read').element()
    const unread = button('Mark as unread').element()
    if (stacked) {
      expect(area(read).bottom).toBeLessThan(area(unread).top)
    } else {
      for (const action of [read, unread]) {
        expect(textRange(action).getClientRects()).toHaveLength(1)
        expect(
          Number.parseFloat(getComputedStyle(action).paddingInlineStart),
        ).toBeGreaterThanOrEqual(8)
      }
    }
    await sameClick()
    expect(select.getAttribute('aria-pressed')).toBe('false')
    expect(document.activeElement).toBe(select)
    expect(area(button('View').element())).toEqual(idleView)
    expect(layout()).toEqual(idle)
  },
)

/** A hundred books, on the Library page and on a series page, and which. */
function serveHundred() {
  const books = inProgress(100).map((book, i) => ({
    ...book,
    id: 1000 + i,
    slug: `collected-${i + 1}`,
    title: `The collected works ${String(i + 1).padStart(3, '0')}`,
  }))
  vi.mocked(library.grid).mockResolvedValue({
    series: SERIES,
    unfiled: books.map((book) => ({ ...book, volume: null })),
  })
  vi.mocked(library.oneSeries).mockResolvedValue({
    series: { ...SERIES[0], works: books.length, titles: [] },
    works: books,
  })
  return books
}

it.each(
  (['Library', 'Series'] as const).flatMap((kind) =>
    [390, 1280].flatMap((width) =>
      ['16px', '20px', '24px'].map((root) => ({ kind, width, root })),
    ),
  ),
)(
  '$kind draws the count over none of the Select buttons, in the room the head has, at $width px and a $root root',
  async ({ kind, width, root }) => {
    onTestFinished(pointerRulesAs(width < 600 ? 'phone' : 'mouse'))
    rootFontAt(root)
    const books = serveHundred()
    const host = await drawn(kind, width, READER, books)
    const head = need(host, '.page-head')
    const idle = head.getBoundingClientRect().height
    await click('Select')
    await byHand(() => button(books[0].title).click())
    await byHand(() => button(books[99].title).click({ modifiers: ['Shift'] }))
    document.scrollingElement?.scrollTo(0, 0)
    need(host, 'main').scrollTo(0, 0)
    await frames(2)
    const row = need(host, '.select-row')
    const status = need(row, '[role="status"]')
    expect(status.textContent).toBe('100 selected')
    const words = [...textRange(status).getClientRects()]
    const covered = [
      ...row.querySelectorAll('.select-entry, .select-read, .select-unread'),
    ].flatMap((el) => {
      const box = el.getBoundingClientRect()
      return words
        .filter(
          (line) =>
            Math.min(line.right, box.right) - Math.max(line.left, box.left) >
              0.5 &&
            Math.min(line.bottom, box.bottom) - Math.max(line.top, box.top) >
              0.5,
        )
        .map((line) => `${el.className} by ${line.width} px of words`)
    })
    expect(covered).toEqual([])
    // On a phone's width the actions' own labels wrap further at a larger
    // root font, and make the head taller by themselves.
    if (width >= 600) {
      expect(head.getBoundingClientRect().height, 'the head').toBe(idle)
    }
  },
)

it.each([
  { kind: 'Library', width: 320, pointer: 'phone' },
  { kind: 'Library', width: 320, pointer: 'mouse' },
  { kind: 'Library', width: 390, pointer: 'phone' },
  { kind: 'Library', width: 960, pointer: 'mouse' },
  { kind: 'Library', width: 1280, pointer: 'mouse' },
  { kind: 'Series', width: 320, pointer: 'phone' },
  { kind: 'Series', width: 320, pointer: 'mouse' },
  { kind: 'Series', width: 390, pointer: 'phone' },
  { kind: 'Series', width: 960, pointer: 'mouse' },
  { kind: 'Series', width: 1280, pointer: 'mouse' },
] as const)(
  '$kind keeps the Select buttons still across digit changes at $width px ($pointer)',
  async ({ kind, width, pointer }) => {
    onTestFinished(pointerRulesAs(pointer))
    const books = serveHundred()
    const host = await drawn(kind, width, READER, books)
    const scroller = scrollerOf(host)
    const head = need(host, '.page-head')
    const neighbours =
      kind === 'Library'
        ? [need(host, '.library-chips')]
        : [need(host, '.page-back'), need(host, '.edition-selector')]
    const rectangles = (elements: Element[]) =>
      elements.map((element) => areaOf(element.getBoundingClientRect()))
    const fixed = [head, need(head, 'h1'), ...neighbours]
    const resting = () =>
      rectangles([
        ...fixed,
        need(head, '.select-entry'),
        need(head, '.view-button'),
      ])
    const before = resting()
    const beforeCovers = geometry(host)
    await click('Select')
    const row = need(head, '.select-row')
    const status = need(row, '[role="status"]')
    const buttons = [
      ...row.querySelectorAll('.select-entry, .select-read, .select-unread'),
    ]
    const controls = [...fixed, status, ...buttons]
    const active = rectangles(controls)
    expect(rectangles(fixed)).toEqual(before.slice(0, fixed.length))
    expect(rectangles([button('Select').element()])[0]).toEqual(before.at(-2))
    expect(geometry(host)).toEqual(beforeCovers)
    expect(document.activeElement).toBe(buttons[0])
    expect(status.textContent).toBe('0 selected')
    if (width >= 600) {
      const { y, height } = head.getBoundingClientRect()
      for (const action of buttons) {
        const box = action.getBoundingClientRect()
        const label = action.getAttribute('aria-label') ?? action.textContent
        expect.soft(box.height, label ?? '').toBeGreaterThanOrEqual(30)
        expect.soft(box.height, label ?? '').toBeLessThanOrEqual(32)
        expect.soft(box.y + box.height / 2).toBeCloseTo(y + height / 2, 1)
        if (action !== buttons[0]) {
          expect.soft(textRange(action).getClientRects()).toHaveLength(1)
          expect
            .soft(
              Number.parseFloat(getComputedStyle(action).paddingInlineStart),
            )
            .toBeGreaterThanOrEqual(8)
        }
      }
    }
    for (const count of [1, 9, 10, 99, 100]) {
      const cover = button(books[count - 1].title)
      await byHand(() =>
        cover.click(count === 1 ? {} : { modifiers: ['Shift'] }),
      )
      document.scrollingElement?.scrollTo(0, 0)
      need(host, 'main').scrollTo(0, 0)
      await frames(2)
      expect(status.textContent).toBe(`${count} selected`)
      expect.soft(rectangles(controls), `at ${count} selected`).toEqual(active)
      expect
        .soft(scroller.scrollWidth)
        .toBeLessThanOrEqual(scroller.clientWidth)
      expect.soft(row.scrollWidth).toBeLessThanOrEqual(row.clientWidth)
      expect.soft(status.scrollWidth).toBe(status.clientWidth)
      if (count === 1 && pointer === 'phone') {
        for (const action of buttons) {
          const area = pressArea(action)
          expect.soft(area.width).toBeGreaterThanOrEqual(44)
          expect.soft(area.height).toBeGreaterThanOrEqual(44)
        }
      }
    }
    if (width >= 600) {
      const label = textRange(status)
      const lines = new Set([...label.getClientRects()].map(({ top }) => top))
      expect.soft(lines.size).toBe(1)
      expect
        .soft(
          status.getBoundingClientRect().width -
            label.getBoundingClientRect().width,
        )
        .toBeLessThanOrEqual(14)
    }
    await click('Select')
    expect(resting()).toEqual(before)
    expect(geometry(host)).toEqual(beforeCovers)
  },
)

function expectHollow(target: Element, label: string) {
  const mark = need(target, '.cover-indicator')
  const rim = getComputedStyle(mark, '::after')
  for (const [layer, style] of [
    ['button', getComputedStyle(target)],
    ['indicator', getComputedStyle(mark)],
    ['indicator rim', rim],
  ] as const) {
    expect
      .soft(channels(style.backgroundColor).a, `${label}: ${layer} fill`)
      .toBe(0)
    expect.soft(style.backgroundImage, `${label}: ${layer} image`).toBe('none')
  }
  const stroke = channels(rim.borderTopColor)
  expect.soft(stroke.r, `${label}: light stroke`).toBeGreaterThan(220)
  expect.soft(stroke.a, `${label}: translucent stroke`).toBeGreaterThan(0.4)
  expect.soft(stroke.a, `${label}: translucent stroke`).toBeLessThan(0.85)
  const edges = rim.boxShadow.match(/(?:rgba?|color)\([^)]+\)/g) ?? []
  expect.soft(edges.length, `${label}: contrast edge`).toBeGreaterThan(0)
  for (const colour of edges) {
    const edge = channels(colour)
    expect.soft(edge.r, `${label}: dark edge`).toBeLessThan(40)
    expect.soft(edge.a, `${label}: translucent edge`).toBeGreaterThan(0.15)
    expect.soft(edge.a, `${label}: translucent edge`).toBeLessThan(0.6)
  }
  expect(mark.querySelector('svg')).toBeNull()
  return mark
}

function expectArtThroughMark(art: ImageData, ring: ImageData, label: string) {
  const x = Math.floor(art.width / 2)
  const y = Math.floor(art.height / 2)
  const difference = (column: number) =>
    apart(pixelAt(art, column, y), pixelAt(ring, column, y))
  expect.soft(difference(x), `${label}: painted centre`).toBe(0)
  expect
    .soft(
      Math.max(...Array.from({ length: x }, (_, i) => difference(i))),
      `${label}: painted rim`,
    )
    .toBeGreaterThan(60)
}

it.each(['paper', 'ink'])(
  '%s draws hollow hover and active rings over light, dark and busy covers',
  async (theme) => {
    onTestFinished(pointerRulesAs('mouse'))
    const host = await drawn('Series', 1280)
    const root = document.documentElement
    root.setAttribute('data-theme', theme)
    onTestFinished(() => root.removeAttribute('data-theme'))
    const artwork = [
      'white',
      'black',
      'repeating-conic-gradient(#162812 0% 25%, #f5df97 0% 50%) 0 0 / 5px 7px',
    ]
    const tiles = [...host.querySelectorAll('.volumes > li')]
    tiles.forEach((tile, i) => {
      need(tile, '.cover-missing').style.background = artwork[i]
    })
    const unmarked = []
    for (const [i, tile] of tiles.entries()) {
      const dot = need(tile, '.cover-dot')
      const mark = need(dot, '.cover-indicator')
      const pixels = await pixelsOf(mark)
      unmarked[i] = { pixels, corner: areaOf(mark.getBoundingClientRect()) }
      await pointAt(need(tile, '.cover-box'))
      expect(dot.checkVisibility({ opacityProperty: true })).toBe(true)
      expectHollow(dot, `hover cover ${i + 1}`)
      expectArtThroughMark(pixels, await pixelsOf(mark), `hover cover ${i + 1}`)
      const box = areaOf(dot.getBoundingClientRect())
      expect(box.width).toBe(24)
      expect(box.height).toBe(24)
      const hit = pressArea(dot)
      expect(Math.abs(hit.width - box.width)).toBeLessThan(1)
      expect(Math.abs(hit.height - box.height)).toBeLessThan(1)
    }
    await click('Select')
    tiles.forEach((tile, i) => {
      need(tile, '.cover-missing').style.background = artwork[i]
    })
    for (const [i, book] of BOOKS.entries()) {
      const cover = button(book.title)
      const tile = tiles[i]
      const target = need(tile, '.cover-toggle')
      const mark = expectHollow(target, `active cover ${i + 1}`)
      const corner = areaOf(mark.getBoundingClientRect())
      expect(corner).toEqual(unmarked[i].corner)
      expectArtThroughMark(
        unmarked[i].pixels,
        await pixelsOf(mark),
        `active cover ${i + 1}`,
      )
      const hit = pressArea(target)
      const body = need(tile, '.tile-body').getBoundingClientRect()
      expect(Math.abs(hit.width - body.width)).toBeLessThan(1)
      expect(Math.abs(hit.height - body.height)).toBeLessThan(1)
      await byHand(() => cover.click())
      const checked = getComputedStyle(mark)
      expect(checked.backgroundColor).not.toBe('rgba(0, 0, 0, 0)')
      expect(checked.borderTopColor).toBe(checked.backgroundColor)
      expect(checked.boxShadow).toContain('inset')
      expect(checked.boxShadow.match(/(?:rgba?|color)\([^)]+\)/g)).toHaveLength(
        2,
      )
      expect(mark.querySelector('path')?.getAttribute('stroke-linecap')).toBe(
        'round',
      )
      const disk = mark.getBoundingClientRect()
      // The hollow ring is 12 px inside, with two 2 px borders and two
      // 1 px outside edges.
      expect.soft([disk.width, disk.height]).toEqual([18, 18])
      expect.soft(center(disk)).toEqual(center(corner))
      const glyph = need<SVGElement>(mark, 'svg').getBoundingClientRect()
      expect.soft([glyph.width, glyph.height]).toEqual([14, 14])
      expect.soft(center(glyph)).toEqual(center(disk))
      expect(document.activeElement).toBe(target)
      expect(pressArea(target)).toEqual(hit)
    }
  },
)

it('reveals the idle dot on hover and tab focus and keeps it attached through a cover glide', async () => {
  onTestFinished(pointerRulesAs('mouse'))
  const host = await drawn('Series', 1280)
  const list = need(host, '.volumes')
  const tile = need(list, 'li:nth-child(3)')
  const link = need(tile, 'a')
  const dot = need(tile, '.cover-dot')
  const cover = need(link, '.cover-box')
  const visible = () => dot.checkVisibility({ opacityProperty: true })

  expect(visible()).toBe(false)
  await pointAt(cover)
  expect(visible()).toBe(true)
  // Press the link, but release outside it to leave mouse focus without
  // following the link.
  await byHand(async () => {
    await mouse.press()
    await pointAt(need(host, '.select-entry'))
    await mouse.release()
  })
  expect(document.activeElement).toBe(link)
  expect(visible(), 'mouse focus alone').toBe(false)
  await keys('{Shift>}{Tab}{/Shift}{Tab}')
  expect(document.activeElement).toBe(link)
  expect(link.matches(':focus-visible')).toBe(true)
  const focus = getComputedStyle(link)
  expect(focus.outlineStyle).not.toBe('none')
  expect(Number.parseFloat(focus.outlineWidth)).toBeGreaterThan(0)
  expect(visible(), 'keyboard focus').toBe(true)

  const offset = () => {
    const { x, y } = cover.getBoundingClientRect()
    const mark = dot.getBoundingClientRect()
    return [mark.x - x, mark.y - y]
  }
  const corner = offset()
  const columns = () => getComputedStyle(list).gridTemplateColumns
  const before = columns().split(' ').length
  const left = () => cover.getBoundingClientRect().left
  const start = left()
  let glide: Animation | undefined
  // Catch the actual reseat in the resize observer's frame. Seek the live
  // animation to sample its motion without depending on browser frame rate.
  eachFrame(() => {
    if (glide !== undefined) return
    glide = tile.getAnimations({ subtree: true }).find(scripted)
    glide?.pause()
  })
  sizeFrame({ width: 1050 })
  await settleUntil('the third cover to glide', () => glide !== undefined, 2000)
  const animation = glide
  if (!animation?.effect) throw new Error('no cover glide to measure')
  expect(columns().split(' ').length).toBeLessThan(before)
  const duration = animation.effect.getComputedTiming().activeDuration
  if (typeof duration !== 'number' || duration <= 0) {
    throw new Error('cover glide has no positive duration')
  }
  const samples = [0.25, 0.5, 0.75].map((fraction) => {
    animation.currentTime = duration * fraction
    return { left: left(), offset: offset() }
  })
  animation.finish()
  const end = left()
  expect(Math.abs(end - start)).toBeGreaterThan(1)
  const positions = new Set(samples.map((sample) => sample.left))
  expect(positions.size).toBe(samples.length)
  for (const sample of samples) {
    expect(sample.left).toBeGreaterThan(Math.min(start, end))
    expect(sample.left).toBeLessThan(Math.max(start, end))
  }
  for (const sample of samples) {
    const [x, y] = sample.offset
    expect(x, 'dot horizontal offset during glide').toBeCloseTo(corner[0], 1)
    expect(y, 'dot vertical offset during glide').toBeCloseTo(corner[1], 1)
  }

  await byHand(() => page.viewport(390, 800))
  expect(visible()).toBe(true)
  expect(offset()).toEqual(corner)
  await click(`Select ${BOOKS[2].title}`)
  await expect
    .element(button(BOOKS[2].title))
    .toHaveAttribute('aria-pressed', 'true')
  await expect.element(button('Select')).toHaveAttribute('aria-pressed', 'true')
  await keys(' ')
  await expect
    .element(button('Select'))
    .toHaveAttribute('aria-pressed', 'false')
  await expect.element(button('Select')).toHaveFocus()
})

it('Shift-clicks across the apart grid without opening a window and navigates after cancel', async () => {
  const host = await drawn('Library', 1280)
  const session = cdp()
  const opened = vi.fn()
  await session.send('Page.enable')
  session.on('Page.windowOpen', opened)
  onTestFinished(() => {
    session.off('Page.windowOpen', opened)
  })
  await click('Select')
  await click(SERIES[1].title)
  await byHand(() => button(BOOKS[1].title).click({ modifiers: ['Shift'] }))
  const selected = () =>
    Array.from(host.querySelectorAll('.grid [aria-pressed="true"]'), (el) =>
      el.getAttribute('aria-label'),
    )
  expect(selected()).toEqual([SERIES[1].title, BOOKS[0].title, BOOKS[1].title])
  expect(opened).not.toHaveBeenCalled()
  await click('Select')
  await byHand(() => page.getByRole('link', { name: /Middle book/ }).click())
  await expect
    .element(page.getByRole('heading', { name: 'Opened book-2' }))
    .toBeVisible()
})

it('gives each Escape to just the topmost of More, the drawer and Select', async () => {
  const host = await drawn('Library', 390, { ...READER, admin: true })
  const menu = need<HTMLButtonElement>(
    host,
    'button[aria-controls="library-menu"]',
  )
  const more = need<HTMLButtonElement>(host, '.account-button')
  await click('Select')
  await byHand(() => userEvent.click(menu))
  await byHand(() => userEvent.click(more))
  const layers = () => [
    more.getAttribute('aria-expanded'),
    menu.getAttribute('aria-expanded'),
    host.querySelector('.select-row') !== null,
  ]
  expect(layers()).toEqual(['true', 'true', true])
  await keys('{Escape}')
  expect(layers()).toEqual(['false', 'true', true])
  await keys('{Escape}')
  expect(layers()).toEqual(['false', 'false', true])
  await keys('{Escape}')
  expect(layers()).toEqual(['false', 'false', false])
  expect(document.activeElement).toBe(menu)
})

it('toggles a focused Continue cover with Space without scrolling the page or strip', async () => {
  const host = await drawn('Library', 390)
  const row = need(host, '.continue > ul')
  const scroller = scrollerOf(host)
  expect(scroller.scrollHeight - scroller.clientHeight).toBeGreaterThan(100)
  await click('Select')
  await keys('{Tab}')
  const first = button(CONTINUING[0].title)
  await expect.element(first).toHaveFocus()
  const before = [scroller.scrollTop, row.scrollLeft]
  const positions: number[][] = []
  eachFrame(() => positions.push([scroller.scrollTop, row.scrollLeft]))
  await keys(' ')
  await expect.element(first).toHaveAttribute('aria-pressed', 'true')
  await keys(' ')
  expect(host.querySelector('.select-row')).toBeNull()
  expect(document.activeElement).toBe(need(host, '.select-entry'))
  expect(vi.mocked(library.markCovers)).not.toHaveBeenCalled()
  // Observe the next paints as well: a default Space scroll is animated.
  await frames(8)
  expect(positions.length).toBeGreaterThan(0)
  for (const position of positions) expect(position).toEqual(before)
})

it.each(['removal', 'next-volume replacement'] as const)(
  'uses the existing Continue scroll rule after a successful %s',
  async (change) => {
    await reducedMotion(true)
    onTestFinished(async () => {
      await reducedMotion(false)
    })
    const host = await drawn('Library', 1280)
    const row = need(host, '.continue > ul')
    const end = () => row.scrollWidth - row.clientWidth
    const gap = () => getComputedStyle(row).columnGap
    const atResize = (width: number) =>
      byHand(() => page.viewport(width, window.innerHeight))
    const originalEnd = end()
    const originalGap = gap()
    expect(originalEnd).toBeGreaterThan(80)
    row.scrollLeft = originalEnd
    await settleUntil(
      'the end of Continue',
      () => !row.hasAttribute('data-more-after'),
      2000,
    )
    // Once the strip fits, the visible offset is zero but O301 can still
    // carry its old end through a resize, unless the card count changes.
    await atResize(2600)
    await settleUntil('the row to fit', () => end() === 0, 2000)
    expect(row.scrollLeft).toBe(0)
    const next = {
      ...CONTINUING[1],
      id: 300,
      slug: 'next-volume',
      title: 'Next volume',
      unread: true,
    }
    const refreshed = CONTINUING.slice()
    refreshed.splice(1, 1, ...(change === 'removal' ? [] : [next]))
    vi.mocked(library.markCovers).mockImplementationOnce(async () => {
      vi.mocked(library.home).mockResolvedValue(homeWith(refreshed))
    })
    await click('Select')
    await click(CONTINUING[1].title)
    await click('Mark as read')
    await settleUntil(
      'refreshed Continue cards',
      () =>
        row.children.length === refreshed.length &&
        !row.textContent?.includes(CONTINUING[1].title) &&
        (change === 'removal' ||
          row.textContent?.includes(next.title) === true),
      2000,
    )
    await expect.element(button('Select')).toBeEnabled()
    await atResize(1280)
    await settleUntil(
      'the overflowing row to finish reflow',
      () => end() > 0 && gap() === originalGap,
      2000,
    )
    expect(row.scrollLeft).toBe(change === 'removal' ? 0 : originalEnd)
  },
)
