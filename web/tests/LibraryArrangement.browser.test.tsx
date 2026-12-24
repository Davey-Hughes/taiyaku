import { act } from 'react'
import { MemoryRouter } from 'react-router'
import { afterEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { page, userEvent } from 'vitest/browser'
import contract from '../../docs/contracts/library-arrangement.json'
import { Account } from '../src/Account'
import type { ArrangementItem, SavedItem } from '../src/arrangement'
import '../src/index.css'
import { Shell } from '../src/Shell.tsx'
import { ABOUT } from './support/about'
import { withoutAct } from './support/act'
import { land, settleUntil } from './support/async'
import { type Channels, contrast, tokenColour } from './support/colour'
import {
  apart as colourApart,
  pixelAt,
  drawn as pixelsOf,
} from './support/drawn'
import { typeInto } from './support/input'
import { emulateMedia } from './support/media'
import { mount } from './support/mount'
import { mouse } from './support/mouse'
import { coarseRulesOn } from './support/pointer'
import { section } from './support/settingsRows'
import { touchCancel, touchDown, touchMove, touchUp } from './support/touch'

const ADDRESS = '/api/me/library-arrangement'

const CONFLICT =
  'These libraries were changed elsewhere, so this shows them as they are now.'

/** The longest name a group takes, as the contract's save sends it. */
const LONGEST = (() => {
  const found = contract.saves.cases.find(
    (one) =>
      one.case ===
      'a name of a hundred characters, and names that differ only outside ASCII',
  )
  const name = found?.save.items[0]?.name
  if (name === undefined) throw new Error('no such case in the contract')
  return name
})()

const ARRANGEMENT = {
  revision: 3,
  items: [
    { kind: 'group', id: 7, name: LONGEST, libraries: [11] },
    { kind: 'library', id: 12 },
    { kind: 'library', id: 13 },
  ],
}

/** A server that answers every save with the arrangement as it stands, a 409. */
function changedElsewhere() {
  vi.stubGlobal(
    'fetch',
    vi.fn(async (input: string, init?: RequestInit) => {
      if (input === ADDRESS)
        return Response.json(
          init?.method === 'PUT'
            ? { ...ARRANGEMENT, revision: 4 }
            : ARRANGEMENT,
          { status: init?.method === 'PUT' ? 409 : 200 },
        )
      if (input === '/api/library/status')
        return Response.json({
          libraries: contract.libraries.map((one) => ({
            ...one,
            scanned: true,
          })),
          arrangement: ARRANGEMENT.items,
          restricted: false,
        })
      if (input === '/api/about') return Response.json(ABOUT)
      return Response.json([])
    }),
  )
}

/** `/account` inside `.library`'s `<main>`, as `Shell` puts it. */
async function accountPage(): Promise<HTMLElement> {
  const host = mount(
    <div className="library">
      <div className="sidebar-column" />
      <main>
        <Account placement="page" onSignedOut={() => {}} />
      </main>
    </div>,
  )
  await land()
  const screen = host.querySelector<HTMLElement>('.account')
  if (screen === null) throw new Error('no account page drawn')
  screen.getBoundingClientRect()
  await document.fonts.ready
  return screen
}

/** `el`'s rect from the page's corner, so that a scroll is not taken for a move. */
function rectIn(screen: Element, el: Element) {
  const corner = screen.getBoundingClientRect()
  const { left, top, width, height } = el.getBoundingClientRect()
  return [left - corner.left, top - corner.top, width, height]
}

/** The rects of the lines `el`'s words are drawn on. */
function lineRects(el: Element): DOMRect[] {
  const words = document.createRange()
  // A refusal's words are in an element of their own, whose box a range over
  // `el` would count beside each line of them.
  words.selectNodeContents(el.firstElementChild ?? el)
  return [...words.getClientRects()]
}

describe('the status line of the Libraries section', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  /**
   * The line keeps the room its longest fixed sentence needs at the width
   * it is drawn at, and what is longer still, a refusal naming a group, lies
   * over what follows: so no message moves the page, and each is read whole.
   */
  it.each([
    [1280, 900],
    [390, 844],
    // Narrow enough for the refusal to reach into Password's own box.
    [320, 700],
  ])(
    'moves nothing as a message comes, and shows each whole, at %i px',
    async (width, height) => {
      await page.viewport(width, height)
      changedElsewhere()
      const screen = await accountPage()
      const line = screen.querySelector<HTMLElement>(
        '.settings-box [role="status"]',
      )
      if (line === null) throw new Error('no status line')
      const password = section(screen, 'Password')
      const box = line.closest('.settings-box') as HTMLElement
      const where = () => ({
        password: rectIn(screen, password),
        libraries: rectIn(screen, box),
      })
      /** The words of each line something else is drawn over, or cut off. */
      const hidden = () => {
        line.scrollIntoView({ block: 'center' })
        return lineRects(line).filter(
          (at) =>
            !line.contains(
              document.elementFromPoint(
                (at.left + at.right) / 2,
                (at.top + at.bottom) / 2,
              ),
            ),
        ).length
      }
      expect(line.textContent).toBe('')
      const before = where()

      const handle = screen.querySelector<HTMLElement>(
        'button[aria-label="Move Literature"]',
      )
      if (handle === null) throw new Error('no handle for Literature')
      await act(async () => {
        await userEvent.click(handle)
        await userEvent.keyboard(' ')
      })
      await act(async () => {
        await userEvent.keyboard('{ArrowUp}')
      })
      await act(async () => {
        await userEvent.keyboard(' ')
      })
      await settleUntil(
        'the conflict',
        () => line.textContent === CONFLICT,
        2_000,
      )
      expect(where(), 'with the conflict said').toEqual(before)
      // In the room kept for it, rather than over the box's foot.
      expect(line.getBoundingClientRect().bottom).toBeLessThan(
        box.getBoundingClientRect().bottom,
      )
      expect(hidden()).toBe(0)

      const name = screen.querySelector<HTMLInputElement>(
        'input[aria-label="New group name"]',
      )
      if (name === null) throw new Error('no New group box')
      await typeInto(name, LONGEST)
      await act(async () => {
        name.focus()
        await userEvent.keyboard('{Enter}')
      })
      expect(line.textContent).toBe(`a group is already called \`${LONGEST}\``)
      expect(where(), 'with the long refusal said').toEqual(before)
      // Longer than the room, or the case says nothing of what lies over.
      expect(lineRects(line).length).toBeGreaterThan(2)
      expect(line.getBoundingClientRect().bottom).toBeGreaterThan(
        box.getBoundingClientRect().bottom,
      )
      expect(getComputedStyle(line).backgroundColor).toBe(
        tokenColour(screen, '--bg'),
      )
      expect(hidden()).toBe(0)
    },
  )
})

/** Volumes and Raw in Manga, comics, an empty Ebooks, Light Novels. */
const SHELVES: ArrangementItem[] = [
  { kind: 'group', id: 7, name: 'Manga', libraries: [11, 12] },
  { kind: 'library', id: 15 },
  { kind: 'group', id: 8, name: 'Ebooks', libraries: [] },
  { kind: 'library', id: 14 },
]

interface Save {
  base: number
  items: SavedItem[]
}

/**
 * A server that stores each save over `SHELVES`, a new group under the next
 * id. Each `PUT` waits for `release`, which lets the oldest answer land.
 */
function storing() {
  let stored = { revision: 3, items: SHELVES }
  const puts: Save[] = []
  const held: (() => void)[] = []
  const visible = new Set([11, 12, 14, 15])
  vi.stubGlobal(
    'fetch',
    vi.fn(async (input: string, init?: RequestInit) => {
      if (input === ADDRESS && init?.method === 'PUT') {
        const save = JSON.parse(String(init.body)) as Save
        puts.push(save)
        await new Promise<void>((land) => held.push(land))
        let next = 1 + Math.max(...stored.items.map((item) => item.id), 8)
        stored = {
          revision: stored.revision + 1,
          items: save.items.map((item) =>
            item.kind === 'library' ? item : { ...item, id: item.id ?? next++ },
          ),
        }
        return Response.json(stored)
      }
      if (input === ADDRESS) return Response.json(stored)
      if (input === '/api/library/status')
        return Response.json({
          libraries: contract.libraries
            .filter((one) => visible.has(one.id))
            .map((one) => ({ ...one, scanned: true })),
          arrangement: stored.items,
          restricted: false,
        })
      if (input === '/api/about') return Response.json(ABOUT)
      return Response.json([])
    }),
  )
  return {
    puts,
    async release() {
      const land = held.shift()
      if (land === undefined) throw new Error('no save is waiting')
      land()
      await frames()
    },
  }
}

/** Two frames, for what an input or an answer sets off to be drawn. */
const frames = () =>
  withoutAct(async () => {
    for (let n = 0; n < 2; n += 1)
      await new Promise((drawn) => requestAnimationFrame(drawn))
  })

function handleOf(host: ParentNode, name: string): HTMLButtonElement {
  const found = host.querySelector<HTMLButtonElement>(
    `button[aria-label="Move ${name}"]`,
  )
  if (found === null) throw new Error(`no handle for ${name}`)
  return found
}

const rowOf = (host: ParentNode, name: string) =>
  handleOf(host, name).closest('li') as HTMLLIElement

const room = (host: ParentNode) =>
  host.querySelector<HTMLElement>('.arrangement-placeholder')

/** The middle of `el`, in the window. */
function middle(el: Element) {
  const { left, top, width, height } = el.getBoundingClientRect()
  return { x: left + width / 2, y: top + height / 2 }
}

/** The arrangement drawn, as `SHELVES` would be: `Manga[Volumes, Raw]`, `comics`, …. */
const order = (host: ParentNode) =>
  [...(host.querySelector('.arrangement')?.children ?? [])].map((row) => {
    const named = [...row.querySelectorAll('button[aria-label^="Move "]')].map(
      (one) => one.getAttribute('aria-label')?.slice('Move '.length),
    )
    return row.matches('.arrangement-group')
      ? `${named[0]}[${named.slice(1).join(', ')}]`
      : named[0]
  })

/** `name`'s handle pressed at its middle and carried `by` px down, in steps. */
async function drag(host: ParentNode, name: string, by: number) {
  const { x, y } = middle(handleOf(host, name))
  await withoutAct(async () => {
    await mouse.moveTo(x, y)
    await mouse.press()
    const steps = Math.ceil(Math.abs(by) / 12)
    for (let step = 1; step <= steps; step += 1)
      await mouse.moveTo(x, y + (by * step) / steps)
  })
  await frames()
}

/** `name` let go, landing in the room kept for it, so that no row moves. */
async function drop(host: ParentNode, name: string) {
  const kept = room(host)?.getBoundingClientRect()
  await withoutAct(() => mouse.release())
  await frames()
  const landed = rowOf(host, name).getBoundingClientRect()
  expect(landed.top, 'the top it lands at').toBeCloseTo(kept?.top ?? -1, 1)
  expect(landed.left, 'its left edge').toBeCloseTo(kept?.left ?? -1, 1)
}

/** How far down `name`'s handle goes to stand just inside `group`'s top edge. */
const into = (host: ParentNode, name: string, group: string) =>
  rowOf(host, group).getBoundingClientRect().top +
  10 -
  middle(handleOf(host, name)).y

describe('a row dragged by its handle', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  async function shelves(width = 1280, height = 900) {
    await page.viewport(width, height)
    const at = storing()
    const screen = await accountPage()
    return { at, screen }
  }

  const VOLUMES_IN_EBOOKS = ['Manga[Raw]', 'comics', 'Ebooks[Volumes]']

  it('goes into an empty group and out again, saved at each drop', async () => {
    const { at, screen } = await shelves()
    const { height } = rowOf(screen, 'Volumes').getBoundingClientRect()
    await drag(screen, 'Volumes', into(screen, 'Volumes', 'Ebooks'))
    const stood = room(screen)
    expect(stood?.closest('.arrangement-group')).toBe(rowOf(screen, 'Ebooks'))
    expect(stood?.getBoundingClientRect().height).toBeCloseTo(height, 1)
    expect(at.puts).toEqual([])
    await drop(screen, 'Volumes')
    expect(order(screen)).toEqual([...VOLUMES_IN_EBOOKS, 'Light Novels'])
    expect(at.puts).toEqual([
      {
        base: 3,
        items: [
          { kind: 'group', id: 7, name: 'Manga', libraries: [12] },
          { kind: 'library', id: 15 },
          { kind: 'group', id: 8, name: 'Ebooks', libraries: [11] },
          { kind: 'library', id: 14 },
        ],
      },
    ])
    await at.release()

    // Emptied by the drag, the group holds it until the pointer is off its box.
    const ebooks = rowOf(screen, 'Ebooks')
    const { x } = middle(handleOf(screen, 'Volumes'))
    await drag(screen, 'Volumes', 20)
    expect(ebooks.contains(room(screen))).toBe(true)
    const foot = ebooks.getBoundingClientRect().bottom
    await withoutAct(() => mouse.moveTo(x, foot + 2))
    await frames()
    expect(room(screen)?.parentElement).toBe(
      screen.querySelector('.arrangement'),
    )
    await drop(screen, 'Volumes')
    expect(order(screen)).toEqual([
      'Manga[Raw]',
      'comics',
      'Ebooks[]',
      'Volumes',
      'Light Novels',
    ])
    expect(at.puts).toHaveLength(2)
    expect(at.puts[1]).toEqual({
      base: 4,
      items: [
        { kind: 'group', id: 7, name: 'Manga', libraries: [12] },
        { kind: 'library', id: 15 },
        { kind: 'group', id: 8, name: 'Ebooks', libraries: [] },
        { kind: 'library', id: 11 },
        { kind: 'library', id: 14 },
      ],
    })
    await at.release()
  })

  it('moves a whole group below a library', async () => {
    const { at, screen } = await shelves()
    const by = rowOf(screen, 'comics').getBoundingClientRect().height + 8
    await drag(screen, 'Manga', by)
    expect(room(screen)?.parentElement).toBe(
      screen.querySelector('.arrangement'),
    )
    await drop(screen, 'Manga')
    expect(order(screen)).toEqual([
      'comics',
      'Manga[Volumes, Raw]',
      'Ebooks[]',
      'Light Novels',
    ])
    expect(at.puts.map((one) => one.items.map((item) => item.id))).toEqual([
      [15, 7, 8, 14],
    ])
    await at.release()
  })

  it('follows the pointer, the other rows still until its place changes', async () => {
    const { screen } = await shelves()
    const others = ['Manga', 'Raw', 'comics', 'Ebooks', 'Light Novels'].map(
      (name) => rowOf(screen, name),
    )
    const rects = () => others.map((row) => rectIn(screen, row))
    const before = rects()
    const own = rowOf(screen, 'Volumes').getBoundingClientRect()
    // Half way to its place under Raw, the two a row apart: short of it, and
    // then past it.
    const half =
      (rowOf(screen, 'Raw').getBoundingClientRect().top - own.top) / 2
    await drag(screen, 'Volumes', half - 2)
    expect(rects(), 'as the row is taken up').toEqual(before)
    const carried = rowOf(screen, 'Volumes').getBoundingClientRect()
    expect(carried.top).toBeCloseTo(own.top + half - 2, 1)
    expect(carried.left).toBeCloseTo(own.left, 1)
    expect(carried.width).toBeCloseTo(own.width, 1)
    const { x, y } = middle(handleOf(screen, 'Volumes'))
    await withoutAct(() => mouse.moveTo(x, y + 4))
    await frames()
    expect(room(screen)?.previousElementSibling).toBe(rowOf(screen, 'Raw'))
    await withoutAct(() => mouse.moveTo(x, y + 200))
    await frames()
    expect(middle(handleOf(screen, 'Volumes')).y).toBeCloseTo(y + 200, 0)
    expect(rects()).not.toEqual(before)
    // Held outside the list, and the page scrolled beneath it.
    const scroller = document.scrollingElement as Element
    screen.style.paddingBottom = '2000px'
    scroller.scrollTop = 60
    expect(scroller.scrollTop).toBe(60)
    await withoutAct(() => mouse.moveTo(x, y + 150))
    await frames()
    expect(middle(handleOf(screen, 'Volumes')).y).toBeCloseTo(y + 150, 0)
    scroller.scrollTop = 0
    await withoutAct(() => userEvent.keyboard('{Escape}'))
    await frames()
    expect(rects(), 'as the row is put back').toEqual(before)
  })

  it('is lifted and dropped once by each real key, and by no click of a mouse', async () => {
    const { at, screen } = await shelves()
    const lifted = () => screen.querySelectorAll('.arrangement-lifted').length
    const press = async (key: string) => {
      await withoutAct(() => userEvent.keyboard(key))
      await frames()
    }
    await withoutAct(() => handleOf(screen, 'comics').focus())
    for (const key of [' ', '{Enter}']) {
      await press(key)
      expect(lifted(), `after ${key} lifts`).toBe(1)
      await press(key)
      expect(lifted(), `after ${key} drops`).toBe(0)
    }
    const { x, y } = middle(handleOf(screen, 'Light Novels'))
    const clicks: number[] = []
    const heard = (event: MouseEvent) => clicks.push(event.detail)
    screen.addEventListener('click', heard)
    onTestFinished(() => screen.removeEventListener('click', heard))
    await withoutAct(async () => {
      await mouse.moveTo(x, y)
      await mouse.press()
      await mouse.release()
    })
    await frames()
    // The fixture tells: the press was a click, as the browser counts one.
    expect(clicks).toEqual([1])
    expect(lifted()).toBe(0)
    await drag(screen, 'Volumes', into(screen, 'Volumes', 'Ebooks'))
    await drop(screen, 'Volumes')
    expect(lifted()).toBe(0)
    expect(at.puts).toHaveLength(1)
    await at.release()
  })

  it('takes the lift from the row the keys had, by a screen reader’s click', async () => {
    const { at, screen } = await shelves()
    const before = order(screen)
    await withoutAct(() => handleOf(screen, 'Volumes').focus())
    await withoutAct(() => userEvent.keyboard(' {ArrowUp}'))
    await frames()
    // The fixture tells: the keys have the row, one place up.
    expect(order(screen)).not.toEqual(before)
    // A click with no press before it, and no focus moved by it.
    await withoutAct(() => handleOf(screen, 'comics').click())
    await frames()
    expect(order(screen)).toEqual(before)
    expect([...screen.querySelectorAll('.arrangement-lifted')]).toEqual([
      rowOf(screen, 'comics'),
    ])
    expect(document.activeElement).toBe(handleOf(screen, 'comics'))
    expect(at.puts).toEqual([])
  })

  it('scrolls nothing as it lands at the window’s edge', async () => {
    // Ebooks' top edge is just above the window's foot at this height.
    const { at, screen } = await shelves(390, 400)
    const scroller = document.scrollingElement as Element
    await drag(screen, 'Volumes', into(screen, 'Volumes', 'Ebooks'))
    await drop(screen, 'Volumes')
    expect(order(screen)).toEqual([...VOLUMES_IN_EBOOKS, 'Light Novels'])
    const grip = handleOf(screen, 'Volumes')
    expect(document.activeElement).toBe(grip)
    expect(scroller.scrollTop).toBe(0)
    // Part of it below the foot, where focus alone would scroll to it.
    expect(grip.getBoundingClientRect().bottom).toBeGreaterThan(
      window.innerHeight,
    )
    await at.release()
  })

  // The list's top is off the screen, and the row held at the screen's top:
  // each change of place there moves what the browser would hold the page by.
  it.each([
    ['a mouse, in a page that scrolls', 1280, 600, false],
    ['a finger, in a window that scrolls', 390, 500, true],
  ])('keeps the page still under %s', async (_, width, height, finger) => {
    const { at, screen } = await shelves(width, height)
    const main = screen.closest('main') as HTMLElement
    // The app's root gives the page its height, within which `main` scrolls.
    if (!finger) (main.parentElement as HTMLElement).style.height = '100vh'
    const scroller = finger ? (document.scrollingElement as Element) : main
    const list = screen.querySelector('.arrangement') as HTMLElement
    scroller.scrollTop += list.getBoundingClientRect().top + 20
    await frames()
    const scrolled = scroller.scrollTop
    expect(list.getBoundingClientRect().top).toBeCloseTo(-20, 0)
    const { x, y } = middle(handleOf(screen, 'Light Novels'))
    const move = async (to: number) => {
      if (finger) await touchMove(x, to)
      else await withoutAct(() => mouse.moveTo(x, to))
      await frames()
      return [scroller.scrollTop, room(screen)?.parentElement]
    }
    if (finger) await touchDown(x, y)
    else
      await withoutAct(async () => {
        await mouse.moveTo(x, y)
        await mouse.press()
      })
    for (let step = 1; step <= 12; step += 1)
      expect((await move(y + ((6 - y) * step) / 12))[0]).toBe(scrolled)
    for (let n = 0; n < 6; n += 1)
      expect(await move(6 + (n % 2)), `held there, ${n}`).toEqual([
        scrolled,
        list,
      ])
    const kept = room(screen)?.getBoundingClientRect().top
    if (finger) await touchUp()
    else await withoutAct(() => mouse.release())
    await frames()
    expect(order(screen)).toEqual([
      'Light Novels',
      'Manga[Volumes, Raw]',
      'comics',
      'Ebooks[]',
    ])
    expect(scroller.scrollTop).toBe(scrolled)
    expect(
      rowOf(screen, 'Light Novels').getBoundingClientRect().top,
    ).toBeCloseTo(kept ?? Number.NaN, 1)
    expect(at.puts).toHaveLength(1)
    await at.release()
    expect(scroller.scrollTop).toBe(scrolled)
  })

  it('lands where its room is, the page scrolled under a still pointer', async () => {
    const { at, screen } = await shelves(390, 500)
    const scroller = document.scrollingElement as Element
    await drag(screen, 'Volumes', into(screen, 'Volumes', 'Ebooks'))
    const shown = room(screen)?.closest('.arrangement-group')
    expect(shown).toBe(rowOf(screen, 'Ebooks'))
    scroller.scrollTop = 90
    await frames()
    expect(scroller.scrollTop).toBe(90)
    expect(room(screen)?.closest('.arrangement-group')).toBe(shown)
    await drop(screen, 'Volumes')
    expect(order(screen)).toEqual([...VOLUMES_IN_EBOOKS, 'Light Novels'])
    await at.release()
  })

  // Its box moves as the room does, so what counts is the box drawn.
  it.each([
    ['below', 'Light Novels', -1],
    ['above', 'comics', 1],
  ])(
    'goes into an empty group from %s wherever the pointer is over its box',
    async (_, name, way) => {
      const { at, screen } = await shelves()
      const ebooks = rowOf(screen, 'Ebooks')
      const over = (y: number) => {
        const { top, bottom } = ebooks.getBoundingClientRect()
        return y >= top && y < bottom
      }
      const within = () => ebooks.contains(room(screen))
      const { x, y } = middle(handleOf(screen, name))
      const moveTo = async (to: number) => {
        await withoutAct(() => mouse.moveTo(x, to))
        await frames()
      }
      await moveTo(y)
      await withoutAct(() => mouse.press())
      const seen: [number, boolean, boolean][] = []
      for (let by = 6; by <= 150; by += 2) {
        await moveTo(y + way * by)
        seen.push([by, within(), over(y + way * by)])
      }
      expect(seen.filter(([, inside, above]) => inside !== above)).toEqual([])
      // The fixture tells: into it, and out on the far side.
      expect(new Set(seen.map(([, inside]) => inside)).size).toBe(2)
      expect(seen.at(-1)?.[1]).toBe(false)
      // From its own place each time, the group's box back where it was.
      const start = async () => {
        await moveTo(y - way * 60)
        await moveTo(y)
        expect(within()).toBe(false)
      }
      for (const share of [0.02, 0.5, 0.98]) {
        await start()
        const { top, height } = ebooks.getBoundingClientRect()
        await moveTo(top + height * share)
        expect(within(), `${share} of the way down its box`).toBe(true)
      }
      await start()
      await moveTo(middle(ebooks).y)
      await drop(screen, name)
      expect(order(screen)).toContain(`Ebooks[${name}]`)
      expect(at.puts).toHaveLength(1)
      await at.release()
    },
  )

  it('keeps a group at the top level over an empty one', async () => {
    const { screen } = await shelves()
    const list = screen.querySelector('.arrangement')
    const ebooks = rowOf(screen, 'Ebooks')
    const { y } = middle(handleOf(screen, 'Manga'))
    await drag(screen, 'Manga', middle(ebooks).y - y)
    expect(room(screen)?.parentElement).toBe(list)
    await withoutAct(() => userEvent.keyboard('{Escape}'))
    await withoutAct(() => mouse.release())
    await drag(screen, 'Ebooks', 8)
    expect(room(screen)?.parentElement).toBe(list)
    await withoutAct(() => userEvent.keyboard('{Escape}'))
  })

  it('goes into an empty group from below by a finger', async () => {
    const { at, screen } = await shelves(390, 844)
    const { x, y } = middle(handleOf(screen, 'Light Novels'))
    const to = middle(rowOf(screen, 'Ebooks')).y
    await touchDown(x, y)
    for (let step = 1; step <= 10; step += 1)
      await touchMove(x, y + ((to - y) * step) / 10)
    await touchUp()
    await frames()
    expect(order(screen)).toEqual([
      'Manga[Volumes, Raw]',
      'comics',
      'Ebooks[Light Novels]',
    ])
    await at.release()
  })

  it('offers each place its model does, in reading order', async () => {
    const { at, screen } = await shelves()
    const place = () => {
      const stood = room(screen)
      const list = stood?.parentElement
      if (stood === null || list == null) return 'none'
      const rows = [...list.children].filter(
        (row) => !row.matches('.arrangement-dragged'),
      )
      const name = list
        .closest('.arrangement-group')
        ?.querySelector('button')
        ?.getAttribute('aria-label')
        ?.slice('Move '.length)
      return `${name ?? 'top'} ${rows.indexOf(stood)}`
    }
    const { x, y } = middle(handleOf(screen, 'Volumes'))
    const top = screen.querySelector('.arrangement')?.getBoundingClientRect()
    const seen: string[] = []
    await withoutAct(async () => {
      await mouse.moveTo(x, y)
      await mouse.press()
      for (
        let down = (top?.top ?? 0) - 5;
        down < (top?.bottom ?? 0) + 10;
        down += 3
      ) {
        await mouse.moveTo(x, down)
        await frames()
        if (seen.at(-1) !== place()) seen.push(place())
      }
    })
    expect(seen).toEqual([
      'top 0',
      'Manga 0',
      'Manga 1',
      'top 1',
      'top 2',
      'Ebooks 0',
      'top 3',
      'top 4',
    ])
    await drop(screen, 'Volumes')
    expect(order(screen).at(-1)).toBe('Volumes')
    await at.release()
  })

  it('moves by a finger, which scrolls nothing from the handle', async () => {
    const { at, screen } = await shelves(390, 844)
    const grip = handleOf(screen, 'Volumes')
    expect(getComputedStyle(grip).touchAction).toBe('none')
    const { x, y } = middle(grip)
    const by = into(screen, 'Volumes', 'Ebooks')
    await touchDown(x, y)
    for (let step = 1; step <= 10; step += 1)
      await touchMove(x, y + (by * step) / 10)
    await frames()
    expect(room(screen)?.closest('.arrangement-group')).toBe(
      rowOf(screen, 'Ebooks'),
    )
    await touchUp()
    await frames()
    expect(order(screen)).toEqual([...VOLUMES_IN_EBOOKS, 'Light Novels'])
    expect(at.puts).toHaveLength(1)
    await at.release()
  })

  // A finger's press moves no focus, where a mouse's does: in these two,
  // what leaving the old focus sets off comes as the row is taken up.
  it('taken up by a finger, puts back the row the keys had lifted', async () => {
    const { at, screen } = await shelves(390, 844)
    const rest = rowOf(screen, 'comics').getBoundingClientRect().top
    const stepped = handleOf(screen, 'Light Novels')
    await withoutAct(async () => {
      stepped.focus()
      await userEvent.keyboard(' {ArrowUp}{ArrowUp}{ArrowUp}')
    })
    await frames()
    expect(order(screen)).toEqual([
      'Manga[Volumes, Raw]',
      'Light Novels',
      'comics',
      'Ebooks[]',
    ])
    // Put back, Light Novels lets comics up to where it stood.
    const { x, y } = middle(handleOf(screen, 'comics'))
    expect(rowOf(screen, 'comics').getBoundingClientRect().top).toBeGreaterThan(
      rest + 20,
    )
    await touchDown(x, y)
    expect(document.activeElement).toBe(handleOf(screen, 'Light Novels'))
    await touchMove(x, y + 8)
    await frames()
    expect(
      screen.querySelector('.visually-hidden[aria-live]')?.textContent,
    ).toBe('Light Novels put back, top level, after Ebooks.')
    expect(rowOf(screen, 'comics').getBoundingClientRect().top).toBeCloseTo(
      rest + 8,
      1,
    )
    expect(room(screen)?.getBoundingClientRect().top).toBeCloseTo(rest, 1)
    const by = into(screen, 'comics', 'Ebooks')
    for (let step = 1; step <= 5; step += 1)
      await touchMove(x, y + 8 + (by * step) / 5)
    await frames()
    await touchUp()
    await frames()
    expect(order(screen)).toEqual([
      'Manga[Volumes, Raw]',
      'Ebooks[comics]',
      'Light Novels',
    ])
    expect(at.puts).toEqual([
      {
        base: 3,
        items: [
          { kind: 'group', id: 7, name: 'Manga', libraries: [11, 12] },
          { kind: 'group', id: 8, name: 'Ebooks', libraries: [15] },
          { kind: 'library', id: 14 },
        ],
      },
    ])
    await at.release()
  })

  it('taken up by a finger from an edited name, saves both', async () => {
    const { at, screen } = await shelves(390, 844)
    const rename = screen.querySelector<HTMLInputElement>(
      'input[aria-label="Rename Ebooks"]',
    )
    if (rename === null) throw new Error('no name box for Ebooks')
    await typeInto(rename, 'Books')
    await withoutAct(() => rename.focus())
    const { x, y } = middle(handleOf(screen, 'Volumes'))
    const by = into(screen, 'Volumes', 'Ebooks')
    await touchDown(x, y)
    expect(document.activeElement).toBe(rename)
    for (let step = 1; step <= 10; step += 1)
      await touchMove(x, y + (by * step) / 10)
    await frames()
    expect(room(screen)?.closest('.arrangement-group')).toBe(
      rowOf(screen, 'Books'),
    )
    await touchUp()
    await frames()
    const landed = ['Manga[Raw]', 'comics', 'Books[Volumes]', 'Light Novels']
    expect(order(screen)).toEqual(landed)
    await at.release()
    await at.release()
    expect(order(screen)).toEqual(landed)
    const stored = (manga: number[], books: number[]) => [
      { kind: 'group', id: 7, name: 'Manga', libraries: manga },
      { kind: 'library', id: 15 },
      { kind: 'group', id: 8, name: 'Books', libraries: books },
      { kind: 'library', id: 14 },
    ]
    expect(at.puts).toEqual([
      { base: 3, items: stored([11, 12], []) },
      { base: 4, items: stored([12], [11]) },
    ])
  })

  it('a cancelled pointer puts the row back', async () => {
    const { at, screen } = await shelves()
    const before = order(screen)
    const { x, y } = middle(handleOf(screen, 'Volumes'))
    const by = into(screen, 'Volumes', 'Ebooks')
    await touchDown(x, y)
    for (let step = 1; step <= 10; step += 1)
      await touchMove(x, y + (by * step) / 10)
    await frames()
    expect(room(screen)).not.toBeNull()
    await touchCancel()
    await frames()
    expect(room(screen)).toBeNull()
    expect(order(screen)).toEqual(before)
    expect(document.activeElement).toBe(handleOf(screen, 'Volumes'))
    expect(at.puts).toEqual([])
  })

  it('a press that goes nowhere leaves the keys their lift', async () => {
    const { at, screen } = await shelves()
    const { x, y } = middle(handleOf(screen, 'comics'))
    await withoutAct(async () => {
      await mouse.moveTo(x, y)
      await mouse.press()
      // As an unsteady hand's does.
      await mouse.moveTo(x + 1, y + 2)
    })
    await frames()
    expect(room(screen)).toBeNull()
    await withoutAct(async () => {
      await mouse.release()
      await userEvent.keyboard(' {ArrowUp} ')
    })
    await frames()
    expect(order(screen)[0]).toBe('Manga[Volumes, Raw, comics]')
    expect(at.puts).toHaveLength(1)
    await at.release()
  })

  it('nothing moves when a drop’s answer lands', async () => {
    const { at, screen } = await shelves()
    // A group made here, its id still to come: the answer that brings it
    // lands on a page where a library has been dropped into the group.
    const name = screen.querySelector<HTMLInputElement>(
      'input[aria-label="New group name"]',
    )
    if (name === null) throw new Error('no New group box')
    await typeInto(name, 'Later')
    await act(async () => {
      name.focus()
      await userEvent.keyboard('{Enter}')
    })
    await drag(screen, 'Light Novels', into(screen, 'Light Novels', 'Later'))
    await drop(screen, 'Light Novels')
    expect(order(screen).at(-1)).toBe('Later[Light Novels]')
    expect(at.puts).toHaveLength(1)
    // The elements themselves, so that one drawn anew counts as moved.
    const rows = [...screen.querySelectorAll('.arrangement li')]
    expect(rows).toHaveLength(7)
    const rects = () => rows.map((row) => rectIn(screen, row))
    const before = rects()
    const grip = document.activeElement
    expect(grip).toBe(handleOf(screen, 'Light Novels'))
    await at.release()
    expect(at.puts).toHaveLength(2)
    expect(rects(), 'as the group’s id lands').toEqual(before)
    await at.release()
    const line = screen.querySelector('.arrangement-status [role="status"]')
    expect(line?.textContent).toBe('Saved.')
    expect(rects(), 'as the drop’s answer lands').toEqual(before)
    expect(document.activeElement).toBe(grip)
  })

  it('shows its new order in the sidebar without a reload', async () => {
    await page.viewport(1280, 900)
    const at = storing()
    const host = mount(
      <MemoryRouter initialEntries={['/account']}>
        <Shell>
          <Account placement="page" onSignedOut={() => {}} />
        </Shell>
      </MemoryRouter>,
    )
    await land()
    const links = () =>
      [...host.querySelectorAll('.sidebar > .sidebar-libraries a')].map(
        (link) => link.textContent,
      )
    await settleUntil('the sidebar', () => links().length > 0, 2_000)
    // Ebooks, empty, is left out of the sidebar.
    expect(links()).toEqual([
      'Manga',
      'Volumes',
      'Raw',
      'comics',
      'Light Novels',
    ])
    await drag(host, 'Volumes', into(host, 'Volumes', 'Ebooks'))
    await drop(host, 'Volumes')
    await at.release()
    await settleUntil('the new order', () => links().includes('Ebooks'), 2_000)
    expect(links()).toEqual([
      'Manga',
      'Raw',
      'comics',
      'Ebooks',
      'Volumes',
      'Light Novels',
    ])
  })
})

/**
 * A group's row in the editor reads as the heading over its libraries, not
 * as one more library: its name is drawn as the sidebar draws the group's
 * heading, in another face, a size up and in another colour than a
 * library's name, and a rule in the headings' line colour, lowered as a
 * heading's is, runs from the name on to Delete. The name's box is as wide
 * as its words and its padding, so the rule starts where they end, and a
 * line tall, or a finger's 44 px under a coarse pointer.
 */
describe('a group’s row in the editor', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it.each(['fine', 'coarse'] as const)(
    'draws the group’s name as the sidebar draws its heading, in a box its words fit, with a rule on to Delete (%s pointer)',
    async (pointer) => {
      if (pointer === 'coarse') onTestFinished(coarseRulesOn())
      await page.viewport(1280, 900)
      storing()
      const host = mount(
        <MemoryRouter initialEntries={['/account']}>
          <Shell>
            <Account placement="page" onSignedOut={() => {}} />
          </Shell>
        </MemoryRouter>,
      )
      await land()
      await settleUntil(
        'the sidebar',
        () => host.querySelector('.sidebar-group') !== null,
        2_000,
      )
      await document.fonts.ready
      const name = host.querySelector<HTMLInputElement>(
        'input[aria-label="Rename Manga"]',
      )
      const library = rowOf(host, 'Volumes').querySelector(
        '.arrangement-library',
      )
      const heading = host.querySelector('.sidebar-group > h3')
      const remove = host.querySelector('button[aria-label="Delete Manga"]')
      const row = name?.closest('.arrangement-row')
      // The unseen copy of the name's words, beside the box.
      const copy = name?.parentElement?.querySelector(
        ':scope > [aria-hidden="true"]',
      )
      if (!name || !library || !heading || !remove || !row || !copy)
        throw new Error('the editor or the sidebar is not drawn')
      const look = (el: Element) => {
        const style = getComputedStyle(el)
        return [style.fontFamily, style.fontSize, style.fontWeight, style.color]
      }
      const [face, size, , colour] = look(name)
      const [libraryFace, librarySize, , libraryColour] = look(library)
      expect(look(name)).toEqual(look(heading))
      expect({
        face: face === libraryFace,
        larger: Number.parseFloat(size) > Number.parseFloat(librarySize),
        colour: colour === libraryColour,
      }).toEqual({ face: false, larger: true, colour: false })
      // The box against the unseen copy of its words: as wide as they are
      // drawn, with its padding and edge and room for the caret after them,
      // and as tall as its line, to within a twentieth of a pixel, as the
      // layout places boxes on a 1/64 px grid.
      const px = (value: string) => Number.parseFloat(value)
      const within = (gap: number) => (Math.abs(gap) < 0.05 ? 0 : gap)
      const words = document.createRange()
      words.selectNodeContents(copy)
      const drawn = words.getBoundingClientRect()
      const box = name.getBoundingClientRect()
      const room = getComputedStyle(copy)
      const field = getComputedStyle(name)
      const sides =
        px(room.paddingLeft) +
        px(room.paddingRight) +
        px(room.borderLeftWidth) +
        px(room.borderRightWidth)
      const ends =
        px(field.paddingTop) +
        px(field.paddingBottom) +
        px(field.borderTopWidth) +
        px(field.borderBottomWidth)
      // The fixture tells: the copy holds the name, and the caret's room
      // is more than the box's own padding.
      expect(copy.textContent).toBe('Manga')
      expect(px(room.paddingRight)).toBeGreaterThan(px(field.paddingRight))
      expect({
        wide: within(box.width - drawn.width - sides),
        tall:
          pointer === 'fine'
            ? within(box.height - ends - px(field.lineHeight))
            : box.height >= 44,
      }).toEqual({ wide: 0, tall: pointer === 'fine' ? 0 : true })
      // The rule is drawn after the name, by the row's part that holds it.
      const holder = [...row.children].find((part) => part.contains(name))
      if (!holder) throw new Error('the name is not in its row')
      const rule = getComputedStyle(holder, '::after')
      const gap = px(getComputedStyle(row).columnGap)
      // The rule and its margin take all that lies between the name's box
      // and Delete but the row's gap.
      const unfilled =
        remove.getBoundingClientRect().left -
        box.right -
        px(rule.marginInlineStart) -
        px(rule.width) -
        gap
      const lowered = new DOMMatrix(rule.transform).f
      expect({
        drawn: [rule.content, rule.height, rule.backgroundColor],
        unfilled: within(unfilled),
        lowered,
      }).toEqual({
        drawn: ['""', '1px', tokenColour(host, '--line')],
        unfilled: 0,
        // 0.2em of the name's size to the whole pixel, as the sidebar's
        // headings' rules are lowered.
        lowered: Math.round(0.2 * px(rule.fontSize)),
      })
      // The fixture tells: the rule has a length to show, and is lowered.
      expect(px(rule.width)).toBeGreaterThanOrEqual(24)
      expect(lowered).toBeGreaterThan(0)
    },
  )
})

/**
 * A group's handle is its box's side, so that it reads as moving the whole
 * group and is not one more handle stacked with its libraries': one button
 * from the box's top edge to its bottom, beside the group's line and its
 * libraries, a finger wide under a coarse pointer and at least a pointer's
 * 24 px otherwise. It has no ground or edge of its own: a hairline down it
 * stops as far short of the box's top edge as of its bottom, a grip stands
 * level with the group's name, and pointed at or focused the two come up in
 * colour alone.
 */
describe('a group’s handle in the editor', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  const px = (value: string) => Number.parseFloat(value)
  // To within a twentieth of a pixel, as the layout places boxes on a
  // 1/64 px grid.
  const within = (gap: number) => (Math.abs(gap) < 0.05 ? 0 : gap)

  /** Manga's box, its handle, and the box inside its edge. */
  async function manga(pointer: 'fine' | 'coarse') {
    if (pointer === 'coarse') onTestFinished(coarseRulesOn())
    await page.viewport(1280, 900)
    storing()
    const screen = await accountPage()
    // Clear of the handles, so that none is drawn as pointed at.
    await withoutAct(() => mouse.moveTo(1270, 890))
    const group = rowOf(screen, 'Manga')
    const handle = handleOf(screen, 'Manga')
    const box = group.getBoundingClientRect()
    const edge = getComputedStyle(group)
    const inner = {
      top: box.top + px(edge.borderTopWidth),
      bottom: box.bottom - px(edge.borderBottomWidth),
      left: box.left + px(edge.borderLeftWidth),
    }
    return { screen, group, handle, inner }
  }

  it.each(['fine', 'coarse'] as const)(
    'is one button down the whole side of the group, beside its libraries (%s pointer)',
    async (pointer) => {
      const { screen, group, handle, inner } = await manga(pointer)
      const at = handle.getBoundingClientRect()
      const libraries = ['Volumes', 'Raw'].map((name) =>
        rowOf(screen, name).getBoundingClientRect(),
      )
      const line = group.querySelector('.arrangement-row')
      /** Where a name's words start: a group's unseen copy's, a library's. */
      const words = (el: Element | null | undefined) => {
        if (!el) throw new Error('no name to measure')
        const range = document.createRange()
        range.selectNodeContents(el)
        return range.getBoundingClientRect().left
      }
      const starts =
        words(group.querySelector('.arrangement-name-room')) -
        words(rowOf(screen, 'comics').querySelector('.arrangement-library'))
      // The fixture tells: the libraries' handles each draw the glyph.
      expect(handleOf(screen, 'Volumes').textContent).toBe('⠿')
      expect({
        buttons: screen.querySelectorAll('button[aria-label="Move Manga"]')
          .length,
        side: handle.parentElement === group,
        inLine: line?.querySelector('button[aria-label^="Move "]') ?? null,
        glyph: handle.textContent,
        top: within(at.top - inner.top),
        bottom: within(inner.bottom - at.bottom),
        left: within(at.left - inner.left),
        beside: libraries.every((row) => row.left >= at.right),
        wide: pointer === 'fine' ? at.width >= 24 : at.width,
        // A fine pointer's side is a handle's width less the box's edge, so
        // the group's name starts where a name at the top level does.
        aligned: pointer === 'fine' ? within(starts) : 'a finger in',
      }).toEqual({
        buttons: 1,
        side: true,
        inLine: null,
        glyph: '',
        top: 0,
        bottom: 0,
        left: 0,
        beside: true,
        wide: pointer === 'fine' ? true : 44,
        aligned: pointer === 'fine' ? 0 : 'a finger in',
      })
    },
  )

  it.each(['fine', 'coarse'] as const)(
    'draws its hairline to as far short of the box’s top edge as of its bottom (%s pointer)',
    async (pointer) => {
      const { screen, handle, inner } = await manga(pointer)
      const at = handle.getBoundingClientRect()
      const rule = getComputedStyle(handle, '::after')
      expect({
        drawn: [rule.content, rule.borderRightWidth, rule.borderRightColor],
        end: within(px(rule.right)),
        above: within(at.top + px(rule.top) - inner.top),
        below: within(inner.bottom - (at.bottom - px(rule.bottom))),
      }).toEqual({
        drawn: ['""', '1px', tokenColour(screen, '--line')],
        end: 0,
        // `--space-2`, the room above the group's name.
        above: 8,
        below: 8,
      })
    },
  )

  /**
   * The pixels the grip draws over the handle, against the ground beside
   * them. The screenshot is cut on whole pixels, so its first and last rows
   * can hold the box's edge, and its last columns hold the hairline: both
   * are left out.
   */
  async function gripOf(handle: Element) {
    const image = await pixelsOf(handle)
    const scale = image.width / handle.getBoundingClientRect().width
    const clear = Math.ceil(2 * scale)
    const ground = pixelAt(image, 0, Math.floor(image.height / 2))
    const marks: { x: number; y: number; colour: Channels }[] = []
    for (let y = clear; y < image.height - clear; y += 1)
      for (let x = 0; x < image.width - clear; x += 1) {
        const colour = pixelAt(image, x, y)
        if (colourApart(colour, ground) > 24) marks.push({ x, y, colour })
      }
    const rows = marks.map(({ y }) => y)
    // The fixture tells: the grip is drawn, and is not the whole handle.
    expect(marks.length).toBeGreaterThan(0)
    expect(Math.max(...rows) - Math.min(...rows)).toBeLessThan(image.height / 2)
    return { marks, rows, ground, scale }
  }

  /** The grip's middle against the name's, read from its pixels. */
  it.each(['fine', 'coarse'] as const)(
    'draws its grip level with the group’s name, in the middle of the handle (%s pointer)',
    async (pointer) => {
      const { screen, handle } = await manga(pointer)
      const name = screen.querySelector('input[aria-label="Rename Manga"]')
      if (name === null) throw new Error('no name for Manga')
      const at = handle.getBoundingClientRect()
      const { marks, rows, scale } = await gripOf(handle)
      const columns = marks.map(({ x }) => x)
      const mid = (all: number[]) =>
        (Math.min(...all) + Math.max(...all) + 1) / 2 / scale
      const box = name.getBoundingClientRect()
      // Within a pixel: the grip's dots are drawn on whole pixels.
      const near = (gap: number) => (Math.abs(gap) <= 1 ? 0 : gap)
      expect({
        level: near(at.top + mid(rows) - (box.top + box.height / 2)),
        centred: near(mid(columns) - at.width / 2),
      }).toEqual({ level: 0, centred: 0 })
    },
  )

  /**
   * At rest the grip alone says the side can be held, so it keeps the 3:1
   * WCAG 2.2 asks of a control's marks (1.4.11). Read from the pixels, since
   * the dots are a gradient that a colour of 3:1 could still draw fainter.
   */
  it.each(['paper', 'ink'] as const)(
    'draws its grip at 3:1 or more against its ground at rest (%s)',
    async (theme) => {
      document.documentElement.setAttribute('data-theme', theme)
      onTestFinished(() =>
        document.documentElement.removeAttribute('data-theme'),
      )
      const { handle } = await manga('fine')
      // The fixture tells: the handle is at rest.
      expect(handle.matches(':is(:hover, :focus)')).toBe(false)
      const { marks, ground } = await gripOf(handle)
      expect(
        Math.max(...marks.map(({ colour }) => contrast(colour, ground))),
      ).toBeGreaterThanOrEqual(3)
    },
  )

  it('comes up to the heading grey, by colour alone, pointed at or focused', async () => {
    const { screen, group, handle } = await manga('fine')
    const line = group.querySelector('.arrangement-row')
    const name = screen.querySelector('input[aria-label="Rename Manga"]')
    if (line === null || name === null) throw new Error('no line for Manga')
    const look = () => ({
      rule: getComputedStyle(handle, '::after').borderRightColor,
      grip: getComputedStyle(line, '::before').color,
      ground: getComputedStyle(handle).backgroundColor,
    })
    const boxes = [
      handle,
      name,
      group,
      rowOf(screen, 'Volumes'),
      rowOf(screen, 'Raw'),
      rowOf(screen, 'comics'),
    ]
    const places = () => boxes.map((el) => rectIn(screen, el))
    const before = places()
    const rest = {
      rule: tokenColour(screen, '--line'),
      grip: tokenColour(screen, '--line-strong'),
      ground: 'rgba(0, 0, 0, 0)',
    }
    const raised = {
      ...rest,
      rule: tokenColour(screen, '--muted'),
      grip: tokenColour(screen, '--muted'),
    }
    expect(look(), 'at rest').toEqual(rest)
    const { x, y } = middle(handle)
    await withoutAct(() => mouse.moveTo(x, y))
    expect(look(), 'pointed at').toEqual(raised)
    expect(places(), 'pointed at').toEqual(before)
    await withoutAct(() => mouse.moveTo(1270, 890))
    expect(look(), 'left').toEqual(rest)
    await withoutAct(() => handle.focus())
    expect(document.activeElement).toBe(handle)
    expect(look(), 'focused').toEqual(raised)
    expect(places(), 'focused').toEqual(before)
  })

  /**
   * A group's box keeps as much room from its top edge to the top of its
   * name's capitals as from its last library's handle to its bottom edge.
   * An empty group takes that room half over its name and half under, so
   * its name stands in the middle and its box is a group's with libraries
   * less what they take, a row and a gap each, as a drag counts on.
   */
  it.each(['fine', 'coarse'] as const)(
    'keeps as much room over a group’s name as under its last library, and an empty group’s name in the middle (%s pointer)',
    async (pointer) => {
      const { screen, group, inner } = await manga(pointer)
      const name = screen.querySelector<HTMLInputElement>(
        'input[aria-label="Rename Manga"]',
      )
      const empty = rowOf(screen, 'Ebooks')
      const emptyLine = empty.querySelector('.arrangement-row')
      if (name === null || emptyLine === null)
        throw new Error('a group is not drawn')
      // Where the name's capitals start: the unseen copy lays the words out
      // as the box does, and the box, taller under a finger, centres them.
      // The copy's line box is the face's ascent and descent, so a capital
      // stands its own height over the ascent below its top.
      const copy = group.querySelector('.arrangement-name-room')
      if (copy === null) throw new Error('no copy of the name')
      const field = getComputedStyle(copy)
      const pen = document.createElement('canvas').getContext('2d')
      if (pen === null) throw new Error('no canvas')
      const face = (size: number) =>
        `${field.fontStyle} ${field.fontWeight} ${size}px ${field.fontFamily}`
      const size = px(field.fontSize)
      pen.font = face(size)
      const ascent = pen.measureText('H').fontBoundingBoxAscent
      // Read large, since a canvas gives it to the whole pixel, and which
      // one it rounds to differs between systems.
      pen.font = face(100 * size)
      const capital = pen.measureText('H').actualBoundingBoxAscent / 100
      const words = document.createRange()
      words.selectNodeContents(copy)
      const centred =
        (name.getBoundingClientRect().height -
          copy.getBoundingClientRect().height) /
        2
      const capitals =
        words.getClientRects()[0].top + centred + ascent - capital
      const over = capitals - inner.top
      const under =
        inner.bottom - handleOf(screen, 'Raw').getBoundingClientRect().bottom
      const box = group.getBoundingClientRect()
      const emptyBox = empty.getBoundingClientRect()
      const emptyEdge = getComputedStyle(empty)
      const emptyMiddle =
        (emptyBox.top +
          px(emptyEdge.borderTopWidth) +
          emptyBox.bottom -
          px(emptyEdge.borderBottomWidth)) /
        2
      const line = emptyLine.getBoundingClientRect()
      const gap = px(
        getComputedStyle(group.querySelector('.arrangement-members') as Element)
          .rowGap,
      )
      const libraries = ['Volumes', 'Raw']
        .map(
          (library) =>
            rowOf(screen, library).getBoundingClientRect().height + gap,
        )
        .reduce((sum, one) => sum + one, 0)
      // Even to within half a pixel: the capitals' top is read from the
      // face's metrics, the rest from the layout.
      expect({
        balanced: Math.abs(over - under) < 0.5 ? 0 : over - under,
        middle: within(line.top + line.height / 2 - emptyMiddle),
        height: within(emptyBox.height - (box.height - libraries)),
      }).toEqual({ balanced: 0, middle: 0, height: 0 })
      // The fixture tells: the room is more than the box's padding.
      expect(under).toBeGreaterThan(8)
    },
  )

  /**
   * Keyboard focus draws the handle's only mark beside colour, since the
   * button draws no outline: a 2 px ring in the accent, inside the handle
   * and as far short of the box's top and bottom edges as the hairline.
   */
  it('draws a ring inside the handle as keyboard focus reaches it', async () => {
    const { screen, handle, inner } = await manga('fine')
    const name = screen.querySelector<HTMLInputElement>(
      'input[aria-label="Rename Manga"]',
    )
    if (name === null) throw new Error('no name for Manga')
    await withoutAct(() => name.focus())
    await userEvent.tab({ shift: true })
    // The fixture tells: the handle has the keys' focus.
    expect(document.activeElement).toBe(handle)
    expect(handle.matches(':focus-visible')).toBe(true)
    const at = handle.getBoundingClientRect()
    const ring = getComputedStyle(handle, '::before')
    const accent = tokenColour(screen, '--accent')
    expect({
      drawn: [
        ring.content,
        ring.borderTopWidth,
        ring.borderRightWidth,
        ring.borderBottomWidth,
        ring.borderLeftWidth,
      ],
      colour: [
        ring.borderTopColor,
        ring.borderRightColor,
        ring.borderBottomColor,
        ring.borderLeftColor,
      ],
      inside: px(ring.left) > 0 && px(ring.right) > 0,
      above: within(at.top + px(ring.top) - inner.top),
      below: within(inner.bottom - (at.bottom - px(ring.bottom))),
    }).toEqual({
      drawn: ['""', '2px', '2px', '2px', '2px'],
      colour: [accent, accent, accent, accent],
      inside: true,
      above: 8,
      below: 8,
    })
  })

  // Set over the DevTools session, as a system set to forced colours has
  // the browser draw, and cleared after: the setting is the page's.
  it('keeps the grip in a system colour under forced colours, pointed at and focused too', async () => {
    const force = (value: string) => emulateMedia('forced-colors', value)
    onTestFinished(async () => {
      await force('')
    })
    await force('active')
    expect(matchMedia('(forced-colors: active)').matches).toBe(true)
    const { group, handle } = await manga('fine')
    const line = group.querySelector('.arrangement-row')
    if (line === null) throw new Error('no line for Manga')
    // Inside the box, so that `ButtonText` resolves in its scheme, and kept
    // from being forced, so that it is the system colour as written.
    const probe = document.createElement('span')
    probe.style.color = 'ButtonText'
    probe.style.setProperty('forced-color-adjust', 'none')
    group.append(probe)
    const system = getComputedStyle(probe).color
    probe.remove()
    const grip = () => getComputedStyle(line, '::before').color
    expect(grip(), 'at rest').toBe(system)
    const { x, y } = middle(handle)
    await withoutAct(() => mouse.moveTo(x, y))
    // The fixture tells: the handle is pointed at.
    expect(handle.matches(':hover')).toBe(true)
    expect(grip(), 'pointed at').toBe(system)
    await withoutAct(() => mouse.moveTo(1270, 890))
    await withoutAct(() => handle.focus())
    expect(document.activeElement).toBe(handle)
    expect(grip(), 'focused').toBe(system)
  })
})
