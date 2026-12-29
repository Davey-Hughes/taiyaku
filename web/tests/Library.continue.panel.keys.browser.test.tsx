import { beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { userEvent } from 'vitest/browser'
import * as aboutApi from '../src/about'
import type { Me } from '../src/api'
// **Required**, the same reason `Config.browser.test.tsx` gives.
import '../src/index.css'
import * as library from '../src/library'
import * as metadata from '../src/metadata'
import { inRowView } from '../src/tilePanel'
import { ABOUT } from './support/about'
import { deferred, settleUntil } from './support/async'
import { byHand, until } from './support/byHand'
import {
  ADMIN,
  cardsIn,
  iOf,
  need,
  openFor,
  panelIn,
  rect,
} from './support/continuePanel'
import { inProgress, seriesCard } from './support/continueRow'
import { homePage } from './support/homePage'
import { mouse } from './support/mouse'
import { pointerRulesAs } from './support/pointer'
import { topLevel } from './support/arrangement'
import { TO_TEXT_END } from './support/platform'

/**
 * The Continue row's panel by keyboard (O417). The panel lies after the
 * row's list in the document, away from its card, so Tab is joined across
 * the gap: from the card's last stop into the panel, from the panel's last
 * stop on to the next card, and from the row's last stop on past a panel
 * under an earlier card, Shift+Tab mirroring each. Escape closes the panel.
 * Real keys outside `act`, from a stop beside the row, as a keyboard reader
 * comes to it: View's button before it, or the first chip after it.
 */

// The build's label at the sidebar's foot asks for the build; answered here.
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
  search: vi.fn(),
  work: vi.fn(),
  markCovers: vi.fn(),
}))

vi.mock('../src/metadata', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/metadata')>()),
  patchWork: vi.fn(),
}))

/** The row's first card, the middle one whose panel the cases open, and the last. */
const ENTRIES = 3

/** Enough cards that the row overflows at 1280 px. */
const OVERFLOWING = 12

/** The cards' titles, in the row's order. */
const TITLES = inProgress(ENTRIES).map((w) => w.title)

/** A reader who may neither edit nor download: the panel's marks are its only stops. */
const READER: Me = {
  user_id: 2,
  admin: false,
  can_download: false,
  can_stream: true,
  can_stamp: false,
}

beforeEach(() => {
  vi.clearAllMocks()
  vi.mocked(aboutApi.about).mockResolvedValue(ABOUT)
  vi.mocked(library.status).mockResolvedValue({
    libraries: [{ id: 1, name: 'Volumes', scanned: true }],
    arrangement: topLevel(1),
    restricted: false,
  })
  vi.mocked(library.grid).mockResolvedValue({
    series: Array.from({ length: 8 }, (_, i) => seriesCard(i + 1)),
    unfiled: [],
  })
  // `curation: true`, so an administrator's panel draws `Chapters & copies →`
  // between its cover controls and ↓ Download.
  vi.mocked(library.work).mockImplementation(async (slug) => {
    const card = inProgress(OVERFLOWING).find((w) => w.slug === slug)
    if (card === undefined) throw new Error(`no card ${slug}`)
    return {
      ...card,
      series: null,
      alignments: [
        {
          from: 'raw',
          to: 'en',
          verdict: 'confident',
          slots: 180,
          paired: 178,
        },
      ],
      curation: true,
    }
  })
  vi.mocked(library.markCovers).mockResolvedValue(undefined)
  vi.mocked(metadata.patchWork).mockImplementation(async (_, fields) => ({
    taiyaku_library: 1,
    updated: '2026-11-22T00:00:00Z',
    title: fields.title ?? '',
    persisted: true,
  }))
})

/**
 * The home page at `width` px (1280 unless given) for `who`, `entries` cards in the row (`ENTRIES`
 * unless given) and the cover size `coverSize` where given, once the
 * row's cards are drawn and the fonts are in. The pointer is moved off
 * every card first: a card drawn under it would be hovered, and its `i`
 * shown by the pointer.
 */
async function drawn(
  who: Me,
  {
    width = 1280,
    height,
    coverSize,
    entries = ENTRIES,
  }: {
    width?: number
    height?: number
    coverSize?: number
    entries?: number
  } = {},
) {
  vi.mocked(library.home).mockResolvedValue({
    continuing: inProgress(entries),
    added: [],
    read: [],
  })
  await mouse.moveTo(0, 0)
  const host = await homePage({
    width,
    height,
    coverSize,
    who,
  })
  await settleUntil(
    'the Continue row',
    () => cardsIn(host).length === entries,
    2000,
  )
  await document.fonts.ready
  return {
    host,
    cards: cardsIn(host),
    row: need(host, 'section.continue > ul'),
  }
}

/**
 * Focus onto View's button, the stop before the row: a key pressed before
 * anything in the page has focus goes to the frame around the test.
 */
const fromView = (host: HTMLElement) =>
  byHand(async () => {
    need(host, '.view-button').focus()
  })

/** Real keys, as `userEvent.keyboard` spells them, outside `act`. */
const keys = (text: string) => byHand(() => userEvent.keyboard(text))

/** Waits, outside `act`, until `holds`. */
const waitFor = (what: string, holds: () => boolean) =>
  byHand(() => until(what, holds))

/**
 * A tenth of a second outside `act`, for a case that asserts something
 * did not happen: a panel opened again or closed.
 */
const awhile = () =>
  byHand(() => new Promise((resolve) => setTimeout(resolve, 100)))

/** Whether focus shows its ring. */
const ringed = () => document.activeElement?.matches(':focus-visible')

/** What has focus, named as the cases name it. */
function focusIn(host: HTMLElement): string {
  const at = document.activeElement
  if (at === null || at === document.body) return 'nothing'
  for (const [n, card] of cardsIn(host).entries()) {
    if (at === card.querySelector(':scope > a')) return `card ${n + 1}’s link`
    if (at === card.querySelector(':scope > .panel-open')) {
      return `card ${n + 1}’s i`
    }
  }
  const panel = panelIn(host)
  if (panel !== null && at === panel) return 'the panel'
  if (panel?.contains(at)) {
    return at.matches("textarea[name='title']")
      ? 'the panel’s Title field'
      : `the panel’s ${at.textContent?.trim()}`
  }
  if (at === host.querySelector('.library-chip-group > button')) {
    return 'the first chip'
  }
  return at.outerHTML.slice(0, 80)
}

/** `el`'s opacity once its transitions have run to their end. */
const opacityOf = (el: Element) => {
  for (const run of el.getAnimations()) run.finish()
  return getComputedStyle(el).opacity
}

/**
 * Each side's fade at its edge, as the row's computed mask draws it: 0 the
 * full fade, 1 none. A side's layer runs from that side's edge (`to right`
 * from the left, the side before).
 */
function edges(row: HTMLElement) {
  const layers = getComputedStyle(row).maskImage.split(
    /,\s*(?=linear-gradient)/,
  )
  const alpha = (direction: string) => {
    const layer = layers.find((each) => each.includes(direction))
    const parts = /rgba?\(([^)]*)\)/.exec(layer ?? '')?.[1].split(/[\s,/]+/)
    if (parts === undefined) return undefined
    return parts.length > 3 ? Number(parts[3]) : 1
  }
  return { before: alpha('to right'), after: alpha('to left') }
}

describe('Tab through the Continue row with no panel open (O417)', () => {
  it('stops on each card’s link, then its i, then the first chip, each i shown and the fade lifted while it has the ring (O303, O420)', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    // Three cards wider than the page area, so the row fades at rest.
    const { host, cards, row } = await drawn(ADMIN, {
      width: 960,
      coverSize: 240,
    })
    // The fixture tells: the row fades at its far side and every i waits.
    await expect
      .poll(() => edges(row), { timeout: 3000 })
      .toEqual({ before: 1, after: 0 })
    expect(cards.map((card) => opacityOf(iOf(card)))).toEqual(['0', '0', '0'])

    await fromView(host)
    const stops = cards.flatMap((_, n) => [
      `card ${n + 1}’s link`,
      `card ${n + 1}’s i`,
    ])
    for (const stop of stops) {
      await keys('{Tab}')
      const at = document.activeElement
      const card = cardsIn(host).find((each) => each.contains(at))
      expect(
        {
          focus: focusIn(host),
          ring: at?.matches(':focus-visible'),
          i: card === undefined ? undefined : opacityOf(iOf(card)),
          fade: edges(row),
        },
        stop,
      ).toEqual({
        focus: stop,
        ring: true,
        i: '1',
        fade: { before: 1, after: 1 },
      })
    }
    // With no panel open the row's order is the document's.
    await keys('{Tab}')
    expect(focusIn(host)).toBe('the first chip')
  })
})

describe('Tab between a Continue card and its panel (O417)', () => {
  it('goes from the card’s i to the panel’s first mark, the panel staying open, and Shift+Tab goes back to i', async () => {
    const { host, cards } = await drawn(ADMIN)
    await fromView(host)
    await keys('{Tab}{Tab}{Tab}{Tab}')
    // The fixture tells: four stops on, the second card's i.
    expect(focusIn(host)).toBe('card 2’s i')
    await keys('{Enter}')
    await waitFor('the panel', () => openFor(host, cards[1]))

    await keys('{Tab}')
    expect(
      {
        focus: focusIn(host),
        open: iOf(cards[1]).getAttribute('aria-expanded'),
        drawn: panelIn(host) !== null,
      },
      'Tab from i',
    ).toEqual({
      focus: 'the panel’s Mark as read',
      open: 'true',
      drawn: true,
    })

    await keys('{Shift>}{Tab}{/Shift}')
    expect(
      {
        focus: focusIn(host),
        open: iOf(cards[1]).getAttribute('aria-expanded'),
        drawn: panelIn(host) !== null,
      },
      'Shift+Tab from the first mark',
    ).toEqual({ focus: 'card 2’s i', open: 'true', drawn: true })
  })

  it('goes on from the panel’s last stop to the next card’s link, the panel closing once its save has landed, and from the last card’s panel to the first chip', async () => {
    const save = deferred<Awaited<ReturnType<typeof metadata.patchWork>>>()
    vi.mocked(metadata.patchWork).mockReturnValue(save.promise)
    const { host, cards } = await drawn(ADMIN)
    await fromView(host)
    await keys('{Tab}{Tab}{Tab}{Tab}{Enter}')
    await waitFor('card 2’s panel', () => openFor(host, cards[1]))
    // Into the panel, past the marks, a title typed, and on past the cover
    // control to its last stop; the Title field's save goes as focus leaves
    // it, and is held out.
    const typed = `${TITLES[1]} (2)`
    await keys(`{Tab}{Tab}{Tab}${TO_TEXT_END} (2){Tab}{Tab}{Tab}`)
    // The fixture tells: focus on the panel's last stop, a save out.
    expect({
      focus: focusIn(host),
      saves: vi.mocked(metadata.patchWork).mock.calls,
    }).toEqual({
      focus: 'the panel’s ↓ Download',
      saves: [['kagami-v02', { title: typed }]],
    })

    await keys('{Tab}')
    expect(
      { focus: focusIn(host), drawn: panelIn(host) !== null },
      'Tab from the last stop, the save out',
    ).toEqual({ focus: 'card 3’s link', drawn: true })
    save.resolve({
      taiyaku_library: 1,
      updated: '2026-11-22T00:00:00Z',
      title: typed,
      persisted: true,
    })
    await waitFor('the panel closed', () => panelIn(host) === null)
    expect(
      {
        focus: focusIn(host),
        saves: vi.mocked(metadata.patchWork).mock.calls.length,
      },
      'once the save has landed',
    ).toEqual({ focus: 'card 3’s link', saves: 1 })

    await keys('{Tab}{Enter}')
    await waitFor('card 3’s panel', () => openFor(host, cardsIn(host)[2]))
    await keys('{Tab}{Tab}{Tab}{Tab}{Tab}{Tab}')
    // The fixture tells: focus on the last card's panel's last stop.
    expect(focusIn(host)).toBe('the panel’s ↓ Download')
    await keys('{Tab}')
    await waitFor('the panel closed', () => panelIn(host) === null)
    expect(focusIn(host), 'Tab from the last card’s panel').toBe(
      'the first chip',
    )
  })

  it('goes back by Shift+Tab from the next card’s link to the panel’s last stop, while a save that failed holds the panel open', async () => {
    vi.mocked(metadata.patchWork).mockRejectedValue(
      new Error('the library is read-only'),
    )
    const { host, cards } = await drawn(ADMIN)
    await fromView(host)
    await keys('{Tab}{Tab}{Tab}{Tab}{Enter}')
    await waitFor('card 2’s panel', () => openFor(host, cards[1]))
    // A title typed, then on past the panel's end: the save sent as focus
    // leaves the field fails, and the panel stays open to say so.
    await keys(`{Tab}{Tab}{Tab}${TO_TEXT_END} (2){Tab}{Tab}{Tab}{Tab}`)
    await waitFor(
      'the failure',
      () => panelIn(host)?.querySelector('p.failure') != null,
    )
    // The fixture tells: focus on the next card's link, the panel open.
    expect({
      focus: focusIn(host),
      open: iOf(cards[1]).getAttribute('aria-expanded'),
      drawn: panelIn(host) !== null,
    }).toEqual({ focus: 'card 3’s link', open: 'true', drawn: true })

    await keys('{Shift>}{Tab}{/Shift}')
    expect(
      {
        focus: focusIn(host),
        open: iOf(cards[1]).getAttribute('aria-expanded'),
        drawn: panelIn(host) !== null,
      },
      'Shift+Tab from card 3’s link',
    ).toEqual({
      focus: 'the panel’s ↓ Download',
      open: 'true',
      drawn: true,
    })
  })

  // Held against the arm from the row's last stop left out: Tab from there
  // goes into the open panel again, and on round the row with no way out by
  // Tab.
  it('goes on from the row’s last stop to the first chip, not into the panel again, while a save that failed holds an earlier card’s panel open', async () => {
    vi.mocked(metadata.patchWork).mockRejectedValue(
      new Error('the library is read-only'),
    )
    const { host, cards } = await drawn(ADMIN)
    await fromView(host)
    await keys('{Tab}{Tab}{Tab}{Tab}{Enter}')
    await waitFor('card 2’s panel', () => openFor(host, cards[1]))
    await keys(`{Tab}{Tab}{Tab}${TO_TEXT_END} (2){Tab}{Tab}{Tab}{Tab}`)
    await waitFor(
      'the failure',
      () => panelIn(host)?.querySelector('p.failure') != null,
    )
    await keys('{Tab}')
    // The fixture tells: focus on the row's last stop, card 2's panel held
    // open by the save that failed.
    expect({
      focus: focusIn(host),
      open: iOf(cards[1]).getAttribute('aria-expanded'),
      drawn: panelIn(host) !== null,
    }).toEqual({ focus: 'card 3’s i', open: 'true', drawn: true })

    await keys('{Tab}')
    expect(focusIn(host), 'Tab from card 3’s i').toBe('the first chip')
  })

  it('goes through a reader’s panel, whose marks are its stops, to the next card’s link', async () => {
    const { host, cards } = await drawn(READER)
    await fromView(host)
    await keys('{Tab}{Tab}{Tab}{Tab}{Enter}')
    await waitFor(
      'the panel’s alignment detail',
      () => panelIn(host)?.querySelector('.alignment-panel li') != null,
    )
    // The fixture tells: focus on the open card's i, and the marks all Tab
    // can stop on in its panel.
    expect({
      focus: focusIn(host),
      open: iOf(cards[1]).getAttribute('aria-expanded'),
      stops: need(host, 'section.continue > .tile-panel').querySelectorAll(
        'a[href], button, input, select, textarea, [tabindex]',
      ).length,
    }).toEqual({ focus: 'card 2’s i', open: 'true', stops: 2 })

    await keys('{Tab}')
    expect(focusIn(host)).toBe('the panel’s Mark as read')
    await keys('{Tab}{Tab}')
    expect(focusIn(host)).toBe('card 3’s link')
  })
})

describe('Escape from a Continue card’s panel (O417)', () => {
  it('closes it with focus back on the card’s i, which shows, and the fade lifted while it has the ring (O303, O420)', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    // Three cards wider than the page area, so the row fades at rest.
    const { host, cards, row } = await drawn(ADMIN, {
      width: 960,
      coverSize: 240,
    })
    await expect
      .poll(() => edges(row), { timeout: 3000 })
      .toEqual({ before: 1, after: 0 })
    await fromView(host)
    await keys('{Tab}{Tab}{Tab}{Tab}{Enter}')
    await waitFor('card 2’s panel', () => openFor(host, cards[1]))
    await keys('{Tab}{Tab}{Tab}{Tab}{Tab}')
    // The fixture tells: focus on the panel's curation link past its marks,
    // Title and cover controls, whose own Escape puts its title back.
    expect(focusIn(host)).toBe('the panel’s Chapters & copies →')

    await keys('{Escape}')
    await waitFor('the panel closed', () => panelIn(host) === null)
    expect(
      {
        focus: focusIn(host),
        ring: ringed(),
        open: iOf(cards[1]).getAttribute('aria-expanded'),
        i: opacityOf(iOf(cards[1])),
        fade: edges(row),
      },
      'Escape from the panel',
    ).toEqual({
      focus: 'card 2’s i',
      ring: true,
      open: 'false',
      i: '1',
      fade: { before: 1, after: 1 },
    })
  })
})

describe('a mark that takes its card out of the Continue row', () => {
  /**
   * Card `n` marked read from its panel by keys, and home then read without
   * it; `before` runs with focus on the mark.
   */
  async function markAway(
    host: HTMLElement,
    n: number,
    before: () => void = () => {},
  ) {
    const left = inProgress(cardsIn(host).length).filter((_, i) => i !== n - 1)
    await fromView(host)
    await keys(`${'{Tab}'.repeat(2 * n)}{Enter}`)
    await waitFor('the panel', () => openFor(host, cardsIn(host)[n - 1]))
    await keys('{Tab}')
    // The fixture tells: focus in the panel, on the mark pressed next.
    expect(focusIn(host)).toBe('the panel’s Mark as read')
    vi.mocked(library.home).mockResolvedValue({
      continuing: left,
      added: [],
      read: [],
    })
    await byHand(before)
    await keys('{Enter}')
    await waitFor('the card gone', () => cardsIn(host).length === left.length)
    await waitFor('the panel closed', () => panelIn(host) === null)
  }

  it.each([
    ['the card now in its place', 2, 'card 2’s i'],
    ['the last card, where it was the last', 4, 'card 3’s i'],
  ] as const)('leaves focus on the i of %s', async (_, n, focus) => {
    const { host } = await drawn(READER, { entries: 4 })
    await markAway(host, n)
    expect({ focus: focusIn(host), ring: ringed() }).toEqual({
      focus,
      ring: true,
    })
  })

  it('leaves focus on the page’s main where no row is left', async () => {
    const { host } = await drawn(READER, { entries: 1 })
    await markAway(host, 1)
    const main = need(host, '.library > main')
    expect(document.activeElement === main, focusIn(host)).toBe(true)
    // On from the page's top, and `main` no stop of its own once left.
    await keys('{Tab}')
    expect({
      inMain: main.contains(document.activeElement),
      stop: main.hasAttribute('tabindex'),
    }).toEqual({ inMain: true, stop: false })
  })

  it('scrolls nothing as focus goes to a card above the view', async () => {
    const { host, cards } = await drawn(READER, { height: 500 })
    const main = need(host, '.library > main')
    let scrolled = 0
    await markAway(host, 1, () => {
      const i = rect(iOf(cards[1]))
      main.scrollTop += i.bottom - rect(main).top + 8
      scrolled = main.scrollTop
      // The fixture tells: the next card's i above the view, the mark in it.
      expect({
        i: rect(iOf(cards[1])).bottom < rect(main).top,
        mark: rect(document.activeElement as Element).top >= rect(main).top,
      }).toEqual({ i: true, mark: true })
    })
    expect({ focus: focusIn(host), scrolled: main.scrollTop }).toEqual({
      focus: 'card 1’s i',
      scrolled,
    })
  })
})

describe('Shift+Tab back into the Continue row from below (O417)', () => {
  // Held against the arm from the stop after the row left out: Shift+Tab
  // then meets the open panel before the cards after its own.
  it('comes to the last card first while a save that failed holds an earlier card’s panel open', async () => {
    vi.mocked(metadata.patchWork).mockRejectedValue(
      new Error('the library is read-only'),
    )
    const { host, cards } = await drawn(ADMIN)
    await fromView(host)
    await keys('{Tab}{Tab}{Tab}{Tab}{Enter}')
    await waitFor('card 2’s panel', () => openFor(host, cards[1]))
    await keys(`{Tab}{Tab}{Tab}${TO_TEXT_END} (2)`)
    await byHand(async () => {
      need(host, '.library-chip-group > button').focus()
    })
    await waitFor(
      'the save refused',
      () => panelIn(host)?.querySelector('p.failure') != null,
    )
    // The fixture tells: focus on the first chip below the row, and card
    // 2's panel held open.
    expect({
      focus: focusIn(host),
      open: iOf(cards[1]).getAttribute('aria-expanded'),
    }).toEqual({ focus: 'the first chip', open: 'true' })

    await keys('{Shift>}{Tab}{/Shift}')
    expect(focusIn(host), 'Shift+Tab').toBe('card 3’s i')
  })
})

describe('Tab onto a card past the Continue row’s edge (O417)', () => {
  it('scrolls the row to show the card, and the panel opened from its i lies under it with focus kept on the i', async () => {
    const { host, cards, row } = await drawn(ADMIN, { entries: OVERFLOWING })
    const past = cards.findIndex((card) => !inRowView(card, row))
    // The fixture tells: the row at its start, and a card wholly past its
    // far edge.
    expect({ scroll: row.scrollLeft, past: past > 0 }).toEqual({
      scroll: 0,
      past: true,
    })
    const card = cards[past]
    await fromView(host)
    await keys('{Tab}'.repeat(2 * past + 2))
    const view = rect(row).left + row.clientLeft
    // The fixture tells: focus on the card's i, the row scrolled to show
    // the whole card.
    expect({
      focus: focusIn(host),
      scrolled: row.scrollLeft > 0,
      whole:
        rect(card).left >= view && rect(card).right <= view + row.clientWidth,
    }).toEqual({ focus: `card ${past + 1}’s i`, scrolled: true, whole: true })

    await keys('{Enter}')
    await waitFor(`card ${past + 1}’s panel`, () => openFor(host, card))
    await awhile()
    const panel = need(host, 'section.continue > .tile-panel')
    expect(
      {
        focus: focusIn(host),
        open: iOf(card).getAttribute('aria-expanded'),
        left: rect(panel).left,
        top: rect(panel).top,
      },
      'the panel opened from its i',
    ).toEqual({
      focus: `card ${past + 1}’s i`,
      open: 'true',
      left: expect.closeTo(rect(card).left, 0),
      top: expect.closeTo(rect(row).bottom, 0),
    })
  })
})
