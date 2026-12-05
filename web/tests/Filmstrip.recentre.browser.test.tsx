import { act } from 'react'
import { describe, expect, it, onTestFinished } from 'vitest'
import { cdp, page, userEvent } from 'vitest/browser'
// Required, as in `Filmstrip.browser.test.tsx`: `--strip-unit` and the rest
// of the rail's geometry reach the rail only through this stylesheet.
import '../src/index.css'
import { Filmstrip, type FilmstripProps } from '../src/Filmstrip'
import type { Group } from '../src/pairing'
import type { Position } from '../src/resolver'
import { mount, rerender } from './support/mount'

/**
 * O181: where the strip leaves the new current tile after a page turn that
 * resets `scrolledTo`, which a flick or focus on the strip sets, in real
 * layout (`Filmstrip.tsx`'s centring effect, `pendingRecentre` and
 * `resetsAwaited`). A file of its own because it loads a thumbnail, which
 * `Filmstrip.browser.test.tsx`'s arithmetic assumes none does.
 */
const slots: Position[] = Array.from({ length: 120 }, (_, i) => ({ page: i }))
const groups: Group[] = slots.map((_, i) => ({ slots: [i] }))

/** The tile drawn wide, and the tiles the turn goes from and to. */
const WIDE = 44
const FROM = 60
const TO = 61

/** Centred means within this many CSS pixels of the rail's own centre. */
const TOLERANCE = 2

/** Its own work key, so no other file's thumbnails can match the pattern. */
const WORK = 'o181'

/**
 * A 320 by 160 PNG of one colour, as base64: twice as wide as it is tall, the
 * shape of an unmarked double-page scan.
 */
const WIDE_PNG =
  'iVBORw0KGgoAAAANSUhEUgAAAUAAAACgCAIAAADywSLLAAABa0lEQVR42u3TQQkAAAgEwctpJoMZyxC+hIFJsLCpHuCpSAAGBgwMGBgMDBgYMDBgYDAwYGDAwGBgwMCAgQEDg4EBAwMGBgwMBgYMDBgYDAwYGDAwYGAwMGBgwMCAgcHAgIEBA4OBAQMDBgYMDAYGDAwYGAysAhgYMDBgYDAwYGDAwICBwcCAgQEDg4EBAwMGBgwMBgYMDBgYMDAYGDAwYGAwMGBgwMCAgcHAgIEBAwMGBgMDBgYMDAYGDAwYGDAwGBgwMGBgMDBgYMDAgIHBwICBAQMDBgYDAwYGDAwGBgwMGBgwMBgYMDBgYMDAYGDAwICBwcCAgQEDAwYGAwMGBgwMGBgMDBgYMDAYGDAwYGDAwGBgwMCAgcHAgIEBAwMGBgMDBgYMDBgYDAwYGDAwGBgwMGBgwMBgYMDAgIEBA4OBAQMDBgYDAwYGDAwYGAwMGBgwMBhYBTAwYGDAwGBgwMCAgQEDg4EBAwM3CwugA7EQCogBAAAAAElFTkSuQmCC'

/** Answers tile `WIDE`'s thumbnail alone, as `keptPage`'s `serveCovers` does. */
async function serveWideThumb(work = WORK) {
  const session = cdp()
  const answer = ({ requestId }: { requestId: string }) =>
    session
      .send('Fetch.fulfillRequest', {
        requestId,
        responseCode: 200,
        responseHeaders: [{ name: 'Content-Type', value: 'image/png' }],
        body: WIDE_PNG,
      })
      .catch(() => {})
  onTestFinished(async () => {
    await session.send('Fetch.disable')
    session.off('Fetch.requestPaused', answer)
  })
  await session.send('Fetch.disable')
  session.on('Fetch.requestPaused', answer)
  await session.send('Fetch.enable', {
    patterns: [{ urlPattern: `*/api/works/${work}/e/pages/${WIDE}/thumb*` }],
  })
}

function props(overrides: Partial<FilmstripProps> = {}): FilmstripProps {
  return {
    reading: 'ltr',
    work: WORK,
    edition: 'e',
    slots,
    groups,
    currentIndex: FROM,
    onNavigate: () => {},
    ...overrides,
  }
}

/**
 * As `Filmstrip.browser.test.tsx`'s `reader`, so a rerender keeps the
 * instance. `elsewhere` adds a button after the strip, for focus to start
 * on outside it.
 */
function reader(ui: React.ReactNode, elsewhere = false) {
  return (
    <div className="reader" style={{ position: 'fixed', inset: 0 }}>
      <div style={{ height: 'var(--strip-height)' }}>{ui}</div>
      {elsewhere && <button type="button">elsewhere</button>}
    </div>
  )
}

const railOf = (host: HTMLElement) =>
  host.querySelector('.reader > div > div') as HTMLElement

/** Which tiles the window holds, as `groups` indices. */
const rendered = (rail: HTMLElement) =>
  [...rail.querySelectorAll('button')].map((b) => Number(b.dataset.group))

const windowOf = (rail: HTMLElement) => {
  const held = rendered(rail)
  return `${Math.min(...held)}..${Math.max(...held)}`
}

const tileOf = (rail: HTMLElement, group: number) =>
  rail.querySelector<HTMLElement>(`button[data-group="${group}"]`)

/** A tile's nominal outer width, read from the stylesheet. */
function nominalOf(rail: HTMLElement) {
  const cs = getComputedStyle(rail)
  const unit = Number.parseFloat(cs.getPropertyValue('--strip-unit'))
  const border = Number.parseFloat(cs.getPropertyValue('--strip-tile-border'))
  return { unit, border, gap: Number.parseFloat(cs.columnGap) }
}

/**
 * How far a tile's centre lies from the centre of the rail's scrollport,
 * in CSS pixels: positive is to the right. `scrollIntoView`'s `inline:
 * 'center'` centres on the scrollport, which is the padding box, so the
 * borders are taken off and the padding kept.
 */
function offCentre(rail: HTMLElement, tile: HTMLElement) {
  const r = rail.getBoundingClientRect()
  const t = tile.getBoundingClientRect()
  const port = r.left + rail.clientLeft + rail.clientWidth / 2
  return (t.left + t.right) / 2 - port
}

const frame = () => new Promise((resolve) => requestAnimationFrame(resolve))

/**
 * Moves the rail by `dx` and waits, inside an `act`, for the browser's own
 * scroll event and the frame after it, as `Filmstrip.browser.test.tsx`'s
 * flick does. Two frames stand in for a scroll event that a clamped write
 * never fires. Hands back `scrollLeft` as the write left it, before anything
 * the scroll sets off can move the rail.
 */
async function scrollBy(rail: HTMLElement, dx: number) {
  let wrote = 0
  await act(async () => {
    const scrolled = new Promise((resolve) =>
      rail.addEventListener('scroll', resolve, { once: true }),
    )
    rail.scrollLeft += dx
    wrote = rail.scrollLeft
    await Promise.race([scrolled, frame().then(frame)])
    await frame()
  })
  return wrote
}

/** Whether `tile`'s box overlaps the rail's along the axis it scrolls on. */
function onScreen(rail: HTMLElement, tile: HTMLElement) {
  const r = rail.getBoundingClientRect()
  const t = tile.getBoundingClientRect()
  return t.right > r.left && t.left < r.right
}

/** Resolves once `scrollLeft` has read the same over three frames running. */
async function settled(rail: HTMLElement) {
  await expect
    .poll(async () => {
      const a = rail.scrollLeft
      await frame()
      const b = rail.scrollLeft
      await frame()
      return a === b && b === rail.scrollLeft
    })
    .toBe(true)
}

/**
 * A turn to a tile the flicked window already holds, with tile 44 drawn
 * wider than its nominal floor. The window rebuilt around the new current
 * tile stands tile 44 as spacer at nominal width, so every tile after it
 * moves by the excess: only a centring made after that rebuild lands the
 * tile centred. The turn is a change of `currentIndex` with focus off the
 * strip, as a turn from the page or the keyboard is, in both reading
 * directions.
 */
describe('O181: a turn to a tile the flicked window already holds', () => {
  for (const reading of ['ltr', 'rtl'] as const) {
    // A work for each direction, so each direction's first case requests
    // WIDE's thumbnail rather than drawing it from the other's cache.
    const work = reading === 'ltr' ? WORK : `${WORK}-rtl`
    for (const [name, width, height] of [
      ['desktop', 1440, 900],
      ['phone', 390, 844],
    ] as const) {
      it(`centres the new current tile after the window drops a wide tile, ${name}, ${reading}`, async () => {
        await page.viewport(width, height)
        await serveWideThumb(work)
        const host = mount(reader(<Filmstrip {...props({ reading, work })} />))
        const rail = railOf(host)
        const { unit, border, gap } = nominalOf(rail)
        const nominal = unit + 2 * border
        expect(unit).toBeGreaterThan(0)
        expect(nominal).toBeGreaterThan(50)

        // Where the mount leaves things: a window around FROM, holding WIDE,
        // and the rail scrolled away from its start.
        expect(tileOf(rail, FROM)?.getAttribute('aria-current')).toBe('true')
        const atMount = windowOf(rail)
        const loAtMount = Math.min(...rendered(rail))
        expect(rendered(rail)).toContain(WIDE)
        expect(rendered(rail)).toContain(TO)
        expect(Math.abs(rail.scrollLeft)).toBeGreaterThan(0)

        // THE FLICK, earlier, half a nominal tile at a time, until the rail's
        // scroll handler has rebuilt the window and WIDE is on screen, so that
        // its lazy image is requested. Stepped, because where the rebuild comes
        // is the handler's to decide, and stopped if TO leaves the window.
        // Earlier tiles lie to the left in `ltr` and to the right in `rtl`.
        const earlier = reading === 'rtl' ? 1 : -1
        const half = earlier * Math.round((nominal + gap) / 2)
        for (let step = 0; step < 60; step++) {
          const held = rendered(rail)
          if (!held.includes(TO)) break
          const wide = tileOf(rail, WIDE)
          const rebuilt = Math.min(...held) !== loAtMount
          if (rebuilt && wide && onScreen(rail, wide)) break
          await scrollBy(rail, half)
        }
        const afterFlick = windowOf(rail)
        expect(Math.min(...rendered(rail))).toBeLessThan(loAtMount)
        expect(rendered(rail)).toContain(TO)

        // WIDE draws wider than its floor, once requested, answered and decoded.
        const wideTile = tileOf(rail, WIDE) as HTMLElement
        const wideImg = wideTile.querySelector('img') as HTMLImageElement
        await expect
          .poll(() => wideImg.naturalWidth, {
            timeout: 5000,
            message: `tile ${WIDE} decoded`,
          })
          .toBeGreaterThan(0)
        await wideImg.decode()
        await settled(rail)
        const wideWidth = wideTile.getBoundingClientRect().width
        expect(wideWidth).toBeGreaterThan(nominal + 1)
        // One decoded tile is no sample: the floor is still the stylesheet's.
        expect(nominalOf(rail).unit).toBe(unit)

        // THE STATE THIS TEST NAMES, read after the wide tile has drawn: the
        // flicked window still holds WIDE and TO.
        expect(rendered(rail)).toContain(WIDE)
        expect(rendered(rail)).toContain(TO)
        const beforeTurn = {
          window: windowOf(rail),
          scrollLeft: rail.scrollLeft,
        }

        // Every centring attempt goes through to the real `scrollIntoView`, and
        // the window it saw is written down for the failure message.
        const original = Element.prototype.scrollIntoView
        const attempts: Record<string, unknown>[] = []
        Element.prototype.scrollIntoView = function (
          this: Element,
          arg?: boolean | ScrollIntoViewOptions,
        ) {
          const before = rail.scrollLeft
          original.call(this, arg)
          const to = tileOf(rail, TO)
          attempts.push({
            target: (this as HTMLElement).dataset.group,
            window: windowOf(rail),
            wideRendered: rendered(rail).includes(WIDE),
            scrollLeftBefore: before,
            scrollLeftAfter: rail.scrollLeft,
            offCentreAfter: to ? offCentre(rail, to) : null,
          })
        }
        onTestFinished(() => {
          Element.prototype.scrollIntoView = original
        })

        // THE TURN, one page forward, on the same instance.
        rerender(
          reader(<Filmstrip {...props({ reading, work, currentIndex: TO })} />),
        )
        const traceNow = () => {
          const to = tileOf(rail, TO)
          return {
            viewport: name,
            reading,
            nominal,
            wideWidth,
            excess: wideWidth - nominal,
            atMount,
            afterFlick,
            beforeTurn,
            attempts,
            afterTurn: { window: windowOf(rail), scrollLeft: rail.scrollLeft },
            offCentre: to ? offCentre(rail, to) : null,
          }
        }
        try {
          // The window rebuilt around TO drops WIDE for spacer space.
          await expect
            .poll(() => rendered(rail).includes(WIDE), { timeout: 5000 })
            .toBe(false)
          await settled(rail)
        } finally {
          Element.prototype.scrollIntoView = original
        }
        const trace = `O181-TRACE ${JSON.stringify(traceNow())}`

        expect(railOf(host)).toBe(rail)
        const current = tileOf(rail, TO) as HTMLElement
        expect(current.getAttribute('aria-current'), trace).toBe('true')
        expect(
          rail.querySelector('[data-testid="strip-spacer"]'),
          trace,
        ).not.toBeNull()
        // No clamping: the rail can still scroll either way from here. Right
        // to left `scrollLeft` runs from 0 down to negative values, so its
        // size is what is read.
        expect(Math.abs(rail.scrollLeft), trace).toBeGreaterThan(0)
        expect(Math.abs(rail.scrollLeft), trace).toBeLessThan(
          rail.scrollWidth - rail.clientWidth,
        )
        expect(Math.abs(offCentre(rail, current)), trace).toBeLessThanOrEqual(
          TOLERANCE,
        )
      })
    }
  }
})

/**
 * A turn made with focus on the strip, where `Tab` puts it: focus follows to
 * the new current tile, and its `focusin` sets the rail's scrolled-to tile
 * again before the reset's render. The correction after the rebuild still has
 * to end there, or every later render that holds the current tile centres it
 * again and drags the rail back from under a flick.
 */
describe('O181: a turn made with focus on the strip', () => {
  it('leaves the rail where a later flick puts it', async () => {
    await page.viewport(1440, 900)
    // A work of its own, so no thumbnail the cases above were served is
    // drawn here from the browser's cache: every tile stands at its floor.
    const work = `${WORK}-focus`
    const host = mount(reader(<Filmstrip {...props({ work })} />))
    const rail = railOf(host)
    const { unit, border, gap } = nominalOf(rail)
    const nominal = unit + 2 * border
    expect(nominal).toBeGreaterThan(50)

    // The current tile is the strip's one stop.
    const from = tileOf(rail, FROM) as HTMLElement
    act(() => from.focus({ preventScroll: true }))
    expect(document.activeElement).toBe(from)

    rerender(reader(<Filmstrip {...props({ work, currentIndex: TO })} />))
    const current = tileOf(rail, TO) as HTMLElement
    expect(current.getAttribute('aria-current')).toBe('true')
    expect(document.activeElement).toBe(current)
    await settled(rail)
    expect(Math.abs(offCentre(rail, current))).toBeLessThanOrEqual(TOLERANCE)
    const loAfterTurn = Math.min(...rendered(rail))

    // A LATER FLICK, earlier, half a nominal tile at a time, until the
    // rail's scroll handler rebuilds the window: a render that still holds TO.
    const half = -Math.round((nominal + gap) / 2)
    let wrote = rail.scrollLeft
    for (let step = 0; step < 60; step++) {
      if (Math.min(...rendered(rail)) < loAfterTurn) break
      wrote = await scrollBy(rail, half)
    }
    expect(Math.min(...rendered(rail))).toBeLessThan(loAfterTurn)
    expect(rendered(rail)).toContain(TO)
    await settled(rail)
    expect(rail.scrollLeft).toBe(wrote)
  })

  // No flick: the `focusin` that `Tab` sends sets the scrolled-to tile, so
  // the turn resets it all the same. Where the window holds a wide tile the
  // rebuilt one leaves out, the new current tile is centred only once the
  // retry has waited for this reset's render too.
  it('centres the new current tile after the window drops a wide tile', async () => {
    await page.viewport(1440, 900)
    // A work of its own, so WIDE's thumbnail is first drawn in this case.
    const work = `${WORK}-focus-wide`
    await serveWideThumb(work)
    // Mounted near WIDE, so WIDE is on screen and its lazy image is requested.
    const host = mount(
      reader(<Filmstrip {...props({ work, currentIndex: 47 })} />, true),
    )
    const rail = railOf(host)
    const { unit, border } = nominalOf(rail)
    const nominal = unit + 2 * border
    expect(nominal).toBeGreaterThan(50)
    const wideTile = tileOf(rail, WIDE) as HTMLElement
    expect(onScreen(rail, wideTile)).toBe(true)
    const wideImg = wideTile.querySelector('img') as HTMLImageElement
    await expect
      .poll(() => wideImg.naturalWidth, {
        timeout: 5000,
        message: `tile ${WIDE} decoded`,
      })
      .toBeGreaterThan(0)
    await wideImg.decode()
    await settled(rail)

    // A turn to FROM with focus off the strip: its window still holds WIDE.
    rerender(
      reader(<Filmstrip {...props({ work, currentIndex: FROM })} />, true),
    )
    await settled(rail)
    expect(rendered(rail)).toContain(WIDE)
    expect(rendered(rail)).toContain(TO)
    const wideWidth = (
      tileOf(rail, WIDE) as HTMLElement
    ).getBoundingClientRect().width
    expect(wideWidth).toBeGreaterThan(nominal + 1)
    const from = tileOf(rail, FROM) as HTMLElement
    expect(Math.abs(offCentre(rail, from))).toBeLessThanOrEqual(TOLERANCE)

    // `Tab` with Shift from the button after the strip to the strip's one
    // stop. Focus goes to that button first: a real key sent before anything
    // in Vitest's iframe has focus can go to the frame around it.
    const elsewhere = host.querySelector('.reader > button') as HTMLElement
    act(() => elsewhere.focus())
    expect(document.activeElement).toBe(elsewhere)
    await act(async () => {
      await userEvent.keyboard('{Shift>}{Tab}{/Shift}')
    })
    expect(document.activeElement).toBe(from)
    await settled(rail)

    // THE STATE THIS TEST NAMES: no flick, focus on the strip, and a window
    // that still holds WIDE.
    expect(rendered(rail)).toContain(WIDE)
    const beforeTurn = { window: windowOf(rail), scrollLeft: rail.scrollLeft }

    // THE TURN, one page forward, on the same instance.
    rerender(reader(<Filmstrip {...props({ work, currentIndex: TO })} />, true))
    await expect
      .poll(() => rendered(rail).includes(WIDE), { timeout: 5000 })
      .toBe(false)
    await settled(rail)
    const current = tileOf(rail, TO) as HTMLElement
    expect(current.getAttribute('aria-current')).toBe('true')
    expect(document.activeElement).toBe(current)
    const trace = `O181-FOCUS-TRACE ${JSON.stringify({
      nominal,
      wideWidth,
      excess: wideWidth - nominal,
      beforeTurn,
      afterTurn: { window: windowOf(rail), scrollLeft: rail.scrollLeft },
      offCentre: offCentre(rail, current),
    })}`
    expect(Math.abs(offCentre(rail, current)), trace).toBeLessThanOrEqual(
      TOLERANCE,
    )
  })
})
