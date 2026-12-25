import { act } from 'react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { Unauthenticated, type FetchedTruth, type Me } from '../src/api'
import { LabelPage, Labeller } from '../src/Labeller'
import { LABEL_KEYS } from '../src/labelKeys'
import type { LabelBox } from '../src/labelling'
import { savePrefs } from '../src/prefs'
import { fakeStorage } from './support/storage'
import { mount } from './support/mount'
import type { TruthDoc } from '../src/truth'
import type { TruthPorts } from '../src/truthWrite'

/**
 * The frame-measurement effect builds its own `ResizeObserver` and jsdom does
 * not carry one — `Annotations.test.tsx` stubs it for the identical reason,
 * for `PageAnnotations`' identical use of it.
 */
class StubResizeObserver {
  observe(): void {}
  unobserve(): void {}
  disconnect(): void {}
}
globalThis.ResizeObserver =
  StubResizeObserver as unknown as typeof ResizeObserver

/**
 * jsdom implements no part of the Pointer Capture API. `Labeller` captures on
 * the first move past `DRAG_SLOP`, so a drag running past the page still
 * finishes on the element that started it, and calls `setPointerCapture`
 * inside a `try`.
 *
 * Stubbed here as well: `StubResizeObserver` above is the same accommodation
 * for the same gap, and shaping production code around what jsdom lacks is how
 * a real browser's behaviour stops being the thing under test.
 */
if (!Element.prototype.setPointerCapture) {
  Element.prototype.setPointerCapture = () => {}
  Element.prototype.releasePointerCapture = () => {}
  Element.prototype.hasPointerCapture = () => false
}

const one: LabelBox[] = [
  {
    id: 'a',
    x: 0.1,
    y: 0.1,
    w: 0.2,
    h: 0.2,
    kind: 'dialogue',
    axis: 'v',
    ignore: false,
  },
]

function region(host: HTMLElement, id: string): HTMLElement {
  return host.querySelector(`[data-testid="region-${id}"]`) as HTMLElement
}

/** A drag on the page element, past `DRAG_SLOP` so it counts as one. */
function drawOn(
  page: HTMLElement,
  x1: number,
  y1: number,
  x2: number,
  y2: number,
) {
  act(() => {
    page.dispatchEvent(
      new PointerEvent('pointerdown', {
        clientX: x1,
        clientY: y1,
        bubbles: true,
      }),
    )
    page.dispatchEvent(
      new PointerEvent('pointermove', {
        clientX: x2,
        clientY: y2,
        bubbles: true,
      }),
    )
    page.dispatchEvent(
      new PointerEvent('pointerup', {
        clientX: x2,
        clientY: y2,
        bubbles: true,
      }),
    )
  })
}

function press(key: string) {
  act(() => {
    window.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true }))
  })
}

/** The same press with a modifier held, as a window or tab switch arrives. */
function pressWith(
  key: string,
  modifier: 'ctrlKey' | 'metaKey' | 'altKey',
): KeyboardEvent {
  const event = new KeyboardEvent('keydown', {
    key,
    bubbles: true,
    cancelable: true,
    [modifier]: true,
  })
  act(() => {
    window.dispatchEvent(event)
  })
  return event
}

// The labeller remembers its edition, page and box defaults through
// `prefs.ts`, so these tests read back what it wrote to a store of their own.
//
// A fresh one per test, because the labeller writes on every page change: one
// shared store would leave each test restoring whatever the last one was
// doing, which is order dependence that only surfaces when a test is deleted.
beforeEach(() => {
  vi.stubGlobal('localStorage', fakeStorage())
})

afterEach(() => {
  vi.unstubAllGlobals()
})

describe('the on-screen legend', () => {
  it('lists every key the handler answers, generated from the one table', () => {
    const host = mount(<Labeller initialBoxes={one} />)
    const legend = host.querySelector(
      '[data-testid="labeller-legend"]',
    ) as HTMLElement
    const text = legend.textContent ?? ''
    // Not a fixed list of expected strings: that would be the second copy of
    // the rule this table exists to prevent. Every row must appear, whatever
    // the rows are.
    for (const binding of LABEL_KEYS) {
      expect(text).toContain(binding.label)
    }
    expect(legend.querySelectorAll('kbd')).toHaveLength(LABEL_KEYS.length + 1)
  })

  it('says drag, the primary action, which is not a key and so not in the table', () => {
    const host = mount(<Labeller initialBoxes={one} />)
    expect(
      host.querySelector('[data-testid="labeller-legend"]')?.textContent,
    ).toContain('drag')
  })

  it('dispatches every documented key through the table it is listed from', () => {
    // The wiring guard, not a restatement of what each key means — that would
    // be the second copy of the rule. For every key the legend shows, pressing
    // it must leave exactly the boxes the row's own `apply` produces. What
    // this can catch is a key the table names but the handler never reaches:
    // swallowed by the `Tab` early return above it, lost to the
    // `selected === undefined` guard, or left without its `clearsSelection`.
    //
    // Pressing `1` on a box that is already `dialogue` is a real no-op, so an
    // assertion that "something changed" would be wrong rather than strict.
    for (const binding of LABEL_KEYS) {
      if (!binding.apply) continue
      for (const key of binding.keys) {
        const host = mount(<Labeller initialBoxes={one} initialSelected="a" />)
        press(key)
        const expected = binding.apply([...one], 'a', key)
        const drawn = host.querySelectorAll('.region-box')
        expect(drawn, `pressing ${key} left the wrong boxes`).toHaveLength(
          expected.length,
        )
        if (expected.length === 1) {
          expect(region(host, 'a').getAttribute('data-kind')).toBe(
            expected[0].kind,
          )
          expect(region(host, 'a').getAttribute('data-ignore')).toBe(
            String(expected[0].ignore),
          )
        }
      }
    }
  })
})

describe('Labeller keys', () => {
  /**
   * **A modifier means the keystroke is not this page's**, as the reader
   * enforces (`keys.ts`'s `intentOf` bails on ctrl/meta/alt).
   *
   * Two costs follow when it is not honoured, and the second is the worse one.
   * A `Tab` that is `preventDefault`ed unconditionally swallows a window
   * switch. And a binding that matches a bare `event.key` lets a browser
   * shortcut that happens to share a letter — Cmd+1 through Cmd+6 for tabs,
   * Cmd+V, Cmd+H, Cmd+N, Cmd+I — *also* retag the selected box, silently, in
   * the tool that produces this project's ground truth.
   */
  it('ignores a key held with ctrl, meta or alt', () => {
    for (const modifier of ['ctrlKey', 'metaKey', 'altKey'] as const) {
      const host = mount(<Labeller initialBoxes={one} initialSelected="a" />)
      const before = region(host, 'a').getAttribute('data-kind')
      pressWith('3', modifier)
      expect(region(host, 'a').getAttribute('data-kind'), modifier).toBe(before)
    }
  })

  it('lets a modified Tab through to the window manager', () => {
    mount(<Labeller initialBoxes={one} initialSelected="a" />)
    // The bare `Tab` is the labeller's, and it cancels — that is the cycle.
    const plain = new KeyboardEvent('keydown', {
      key: 'Tab',
      bubbles: true,
      cancelable: true,
    })
    act(() => {
      window.dispatchEvent(plain)
    })
    expect(plain.defaultPrevented).toBe(true)
    // Alt+Tab and Cmd+Tab are the window manager's.
    for (const modifier of ['altKey', 'metaKey'] as const) {
      expect(pressWith('Tab', modifier).defaultPrevented, modifier).toBe(false)
    }
  })

  it('tags a kind by number', () => {
    const host = mount(<Labeller initialBoxes={one} initialSelected="a" />)
    press('3')
    expect(region(host, 'a').getAttribute('data-kind')).toBe('sfx')
  })

  it('sets an axis, including not-applicable', () => {
    const host = mount(<Labeller initialBoxes={one} initialSelected="a" />)
    press('n')
    expect(
      host.querySelector('[data-testid="axis-readout"]')?.textContent,
    ).toBe('—')
    press('h')
    expect(
      host.querySelector('[data-testid="axis-readout"]')?.textContent,
    ).toBe('h')
  })

  it('toggles ignore', () => {
    const host = mount(<Labeller initialBoxes={one} initialSelected="a" />)
    press('i')
    expect(region(host, 'a').getAttribute('data-ignore')).toBe('true')
  })

  it('deletes the selected box', () => {
    const host = mount(<Labeller initialBoxes={one} initialSelected="a" />)
    press('Delete')
    expect(host.querySelector('[data-testid="region-a"]')).toBeNull()
  })

  it('does nothing on a kind key with no box selected', () => {
    const host = mount(<Labeller initialBoxes={one} />)
    press('3')
    expect(region(host, 'a').getAttribute('data-kind')).toBe('dialogue')
  })

  it('shows how many boxes are on this page, so progress is visible', () => {
    const host = mount(<Labeller initialBoxes={one} />)
    expect(host.querySelector('[data-testid="box-count"]')?.textContent).toBe(
      '1',
    )
  })

  it('shows the selected box’s kind, so a kind key confirms itself', () => {
    // Without a readout, pressing `1`-`6` would give no confirmation of any
    // sort, and boxes would be tagged blind.
    const host = mount(<Labeller initialBoxes={one} initialSelected="a" />)
    const readout = () =>
      host.querySelector('[data-testid="kind-readout"]')?.textContent
    expect(readout()).toBe('dialogue')
    press('3')
    expect(readout()).toBe('sfx')
    press('6')
    expect(readout()).toBe('other')
  })

  it('shows nothing for a kind when no box is selected', () => {
    const host = mount(<Labeller initialBoxes={one} />)
    expect(
      host.querySelector('[data-testid="kind-readout"]')?.textContent,
    ).toBe('')
  })

  it('selects what the cursor is over when Tab is pressed', () => {
    // **`Tab` is handled ahead of every other binding and returns before
    // them**, which is exactly the shape the wiring test above warns a key can
    // be swallowed by.
    //
    // `cycleAt` reads the **cursor**, not the box list: Tab means "the next
    // box under the pointer", which is how two stacked balloons are reached
    // without clicking through the top one. So the pointer has to be put
    // somewhere first, and jsdom has no layout to put it in — `stubRect` is
    // the same accommodation the drag tests above already make.
    const host = mount(<Labeller initialBoxes={one} />)
    const page = host.querySelector('[data-testid="label-page"]') as HTMLElement
    stubRect(page, { left: 0, top: 0, width: 400, height: 400 })
    const readout = () =>
      host.querySelector('[data-testid="kind-readout"]')?.textContent
    expect(readout()).toBe('')

    // 80 of 400 is 0.2, inside box `a`'s 0.1–0.3 on both axes.
    act(() => {
      page.dispatchEvent(
        new PointerEvent('pointermove', {
          clientX: 80,
          clientY: 80,
          bubbles: true,
        }),
      )
    })
    press('Tab')
    expect(readout()).toBe('dialogue')

    // One box under the cursor cycles to itself rather than to nothing —
    // `(0 + 1) % 1`. The assertion is here because the obvious wrong
    // implementation, advancing an index into `boxes`, clears the selection
    // on the second press instead.
    press('Tab')
    expect(readout()).toBe('dialogue')
  })

  it('selects the box it just drew, so the kind keys land on it', () => {
    // Draw, then tag, with nothing in between. Two steps per box is the cost;
    // the sharper problem is that the two-step version can tag the box drawn
    // *before* this one, and nothing about that looks wrong on screen.
    const host = mount(<Labeller />)
    const page = host.querySelector('[data-testid="label-page"]') as HTMLElement
    stubRect(page, { left: 0, top: 0, width: 400, height: 400 })
    drawOn(page, 40, 40, 200, 200)
    press('3')
    const drawn = host.querySelector('.region-box') as HTMLElement
    expect(drawn.dataset.selected).toBe('true')
    expect(drawn.dataset.kind).toBe('sfx')
  })

  it('gives the next box the kind the last one was given', () => {
    // A page is rarely a mixture in equal parts, so the run of sound effects
    // should cost one keystroke rather than one per box.
    const host = mount(<Labeller />)
    const page = host.querySelector('[data-testid="label-page"]') as HTMLElement
    stubRect(page, { left: 0, top: 0, width: 400, height: 400 })
    drawOn(page, 40, 40, 120, 120)
    press('3')
    drawOn(page, 200, 200, 300, 300)
    const kinds = [...host.querySelectorAll('.region-box')].map(
      (b) => (b as HTMLElement).dataset.kind,
    )
    expect(kinds).toEqual(['sfx', 'sfx'])
  })

  it('gives the next box the reading axis the last one was given', () => {
    // A page of vertical Japanese is a page of it, and a page of English is
    // not: the axis is as worth carrying as the kind.
    const host = mount(<Labeller />)
    const page = host.querySelector('[data-testid="label-page"]') as HTMLElement
    stubRect(page, { left: 0, top: 0, width: 400, height: 400 })
    drawOn(page, 40, 40, 120, 120)
    press('h')
    drawOn(page, 200, 200, 300, 300)
    expect(
      host.querySelector('[data-testid="axis-readout"]')?.textContent,
    ).toBe('h')
    const axes = [...host.querySelectorAll('.region-box')].map(
      (b) => (b as HTMLElement).dataset.axis,
    )
    expect(axes).toEqual(['h', 'h'])
  })

  it('carries the remembered kind back down when it is changed again', () => {
    // It follows the keys rather than latching, so a correction is not
    // permanent for the rest of the page.
    const host = mount(<Labeller />)
    const page = host.querySelector('[data-testid="label-page"]') as HTMLElement
    stubRect(page, { left: 0, top: 0, width: 400, height: 400 })
    drawOn(page, 40, 40, 120, 120)
    press('3')
    press('1')
    drawOn(page, 200, 200, 300, 300)
    const kinds = [...host.querySelectorAll('.region-box')].map(
      (b) => (b as HTMLElement).dataset.kind,
    )
    expect(kinds).toEqual(['dialogue', 'dialogue'])
  })

  it('creates nothing from a press that wobbled but never dragged', () => {
    // `addBox` refuses a *zero* extent, and a wobble is not zero: without the
    // drag threshold, clicking a box to select it would leave a two-pixel box
    // behind wherever the hand moved, and a speck like that enters the ground
    // truth as a label like any other.
    const host = mount(<Labeller />)
    const page = host.querySelector('[data-testid="label-page"]') as HTMLElement
    stubRect(page, { left: 0, top: 0, width: 400, height: 400 })
    act(() => {
      page.dispatchEvent(
        new PointerEvent('pointerdown', {
          clientX: 100,
          clientY: 100,
          bubbles: true,
        }),
      )
      page.dispatchEvent(
        new PointerEvent('pointermove', {
          clientX: 102,
          clientY: 101,
          bubbles: true,
        }),
      )
      page.dispatchEvent(
        new PointerEvent('pointerup', {
          clientX: 102,
          clientY: 101,
          bubbles: true,
        }),
      )
    })
    expect(host.querySelectorAll('.region-box')).toHaveLength(0)
  })

  it('does draw once the pointer passes the drag threshold', () => {
    // The other side of the same line, so the threshold cannot be raised to
    // infinity and still pass: five pixels is a drag.
    const host = mount(<Labeller />)
    const page = host.querySelector('[data-testid="label-page"]') as HTMLElement
    stubRect(page, { left: 0, top: 0, width: 400, height: 400 })
    act(() => {
      page.dispatchEvent(
        new PointerEvent('pointerdown', {
          clientX: 100,
          clientY: 100,
          bubbles: true,
        }),
      )
      page.dispatchEvent(
        new PointerEvent('pointermove', {
          clientX: 106,
          clientY: 106,
          bubbles: true,
        }),
      )
      page.dispatchEvent(
        new PointerEvent('pointerup', {
          clientX: 106,
          clientY: 106,
          bubbles: true,
        }),
      )
    })
    expect(host.querySelectorAll('.region-box')).toHaveLength(1)
  })

  it('drags a box against the page element when no image is on screen', () => {
    // No `ports` means no `PageView` — the standalone editor's own fallback,
    // which `toFractions` reaches whenever `container.querySelector('img')`
    // finds nothing. `pointOnPage`'s own tests in `truthWrite.test.ts` pin
    // the arithmetic; this is the wiring that reaches it from a real
    // gesture. `Labeller.browser.test.tsx` drives the identical case with
    // real layout instead of a stubbed rect.
    const host = mount(<Labeller />)
    const page = host.querySelector('[data-testid="label-page"]') as HTMLElement
    stubRect(page, { left: 0, top: 0, width: 400, height: 400 })
    act(() => {
      page.dispatchEvent(
        new PointerEvent('pointerdown', {
          clientX: 40,
          clientY: 40,
          bubbles: true,
        }),
      )
      page.dispatchEvent(
        new PointerEvent('pointermove', {
          clientX: 200,
          clientY: 200,
          bubbles: true,
        }),
      )
      page.dispatchEvent(
        new PointerEvent('pointerup', {
          clientX: 200,
          clientY: 200,
          bubbles: true,
        }),
      )
    })
    const drawn = host.querySelector('.region-box') as HTMLElement
    expect(drawn.style.left).toBe('10%')
    expect(drawn.style.top).toBe('10%')
    expect(drawn.style.width).toBe('40%')
    expect(drawn.style.height).toBe('40%')
  })
})

/** Drains the promise chain a fake port's `.then` runs through — the load
 * effects, the derived `setState` calls, and the debounce they arm — inside
 * `act` so the resulting state updates are not a warning. `PageView.test.tsx`'s
 * `flush` is the same idiom, for the same reason. */
async function flush(): Promise<void> {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0))
  })
}

/** A `TruthPorts` that answers from an in-memory work/sidecar/document, and
 * records every `put` — a stand-in for `taiyaku serve`'s truth route. */
function fakePorts(over: Partial<TruthPorts> = {}): {
  ports: TruthPorts
  puts: { work: string; etag: string; doc: TruthDoc }[]
} {
  const puts: { work: string; etag: string; doc: TruthDoc }[] = []
  const sidecar = JSON.stringify({
    hub: 'raw-mono',
    editions: {
      'raw-mono': { members: [{ sha256: 'aa', pages: 3 }] },
      'en-mono': { members: [{ sha256: 'bb', pages: 3 }] },
    },
  })
  let doc: TruthDoc = { taiyaku_truth: 1, editions: {} }
  let tag = 'v1'
  const ports: TruthPorts = {
    works: () => Promise.resolve(['gotoubun']),
    sidecar: () => Promise.resolve(sidecar),
    get: (): Promise<FetchedTruth> => Promise.resolve({ doc, etag: tag }),
    put: (work, etag, sent) => {
      puts.push({ work, etag, doc: sent })
      doc = sent
      tag = `v${puts.length + 1}`
      return Promise.resolve({ doc, etag: tag })
    },
    ...over,
  }
  return { ports, puts }
}

/**
 * Two works, each with its own sidecar, edition name and truth document — and
 * **the same ETag for both**, which is not a shortcut: two never-labelled
 * works serialise to identical bytes, so the server derives identical
 * validators for them, and that is precisely why a misdirected write is not
 * caught by `If-Match`.
 *
 * `fakePorts` above cannot express this: it answers one sidecar and one
 * document whatever work it is asked about, so nothing it returns could tell
 * a write to the wrong work from a write to the right one.
 */
function twoWorkPorts(): {
  ports: TruthPorts
  puts: { work: string; etag: string; doc: TruthDoc }[]
} {
  const puts: { work: string; etag: string; doc: TruthDoc }[] = []
  // The two works share an edition *name* and differ only in the archives
  // behind it, which is the ordinary case across this corpus — every work has
  // a `raw-mono`. It is also the sharp one: a switch that left the previous
  // work's document in place would not even change which edition is selected,
  // so nothing downstream would be re-derived and the stale boxes would simply
  // stay on screen.
  const sidecars: Record<string, string> = {
    a: JSON.stringify({
      hub: 'raw-mono',
      editions: { 'raw-mono': { members: [{ sha256: 'aa', pages: 3 }] } },
    }),
    b: JSON.stringify({
      hub: 'raw-mono',
      editions: { 'raw-mono': { members: [{ sha256: 'bb', pages: 3 }] } },
    }),
  }
  const docs: Record<string, TruthDoc> = {
    a: {
      taiyaku_truth: 1,
      editions: {
        'raw-mono': {
          members: [{ sha256: 'aa' }],
          pages: {
            '0': [
              {
                x: 0.1,
                y: 0.1,
                w: 0.2,
                h: 0.2,
                axis: 'v',
                kind: 'dialogue',
                ignore: false,
              },
            ],
          },
        },
      },
    },
    b: { taiyaku_truth: 1, editions: {} },
  }
  const ports: TruthPorts = {
    works: () => Promise.resolve(['a', 'b']),
    sidecar: (work) => Promise.resolve(sidecars[work]),
    get: (work) => Promise.resolve({ doc: docs[work], etag: 'v1' }),
    put: (work, etag, sent) => {
      puts.push({ work, etag, doc: sent })
      docs[work] = sent
      return Promise.resolve({ doc: sent, etag: 'v2' })
    },
  }
  return { ports, puts }
}

const selects = (host: HTMLElement) =>
  [...host.querySelectorAll('select')] as HTMLSelectElement[]

/**
 * Send the labeller to a page by a step, as a spinner arrow does: the page
 * field's whole value, in an event that names no edit. `typeKey` types one.
 *
 * React tracks a controlled input's value through its own property setter, so
 * mutating `.value` directly leaves that tracker stale and the subsequent
 * `input` event a no-op. The native setter, off the prototype, avoids that.
 *
 * It matters here beyond convenience: choosing a page is exactly what
 * distinguishes a recorded observation from a page the labeller merely landed
 * on, so a test that reached `setPage` by any other route would not be
 * exercising the thing under test.
 */
function goToPage(host: HTMLElement, page: string) {
  const input = host.querySelector('input[type="number"]') as HTMLInputElement
  const nativeSetter = Object.getOwnPropertyDescriptor(
    window.HTMLInputElement.prototype,
    'value',
  )?.set
  act(() => {
    nativeSetter?.call(input, page)
    input.dispatchEvent(new Event('input', { bubbles: true }))
  })
}

/**
 * One keystroke in the page field, as a browser delivers it: the `keydown` on
 * the field, which bubbles to the window, then the field's new value and an
 * `input` event whose `inputType` says the value was typed.
 *
 * `goToPage` above replaces the whole value in one event that carries no
 * `inputType`, which is what a spinner arrow sends. A page number typed by
 * hand passes through every prefix of itself, and the key that produced each
 * one reaches the window too; neither can be seen by setting the value whole.
 */
function typeKey(input: HTMLInputElement, key: string) {
  const nativeSetter = Object.getOwnPropertyDescriptor(
    window.HTMLInputElement.prototype,
    'value',
  )?.set
  // A key reaches a field only while it has focus, and `Enter` gives it up.
  act(() => input.focus())
  act(() => {
    input.dispatchEvent(
      new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true }),
    )
  })
  const typed = /^[0-9]$/.test(key)
  // Every other key these tests send (`Enter`, `Escape`, `Delete` with the
  // caret at the end) changes no text, so the field sends no `input` event.
  if (!typed && key !== 'Backspace') return
  act(() => {
    nativeSetter?.call(
      input,
      typed ? input.value + key : input.value.slice(0, -1),
    )
    input.dispatchEvent(
      new InputEvent('input', {
        bubbles: true,
        inputType: typed ? 'insertText' : 'deleteContentBackward',
        data: typed ? key : null,
      }),
    )
  })
}

/**
 * A number pasted over the page field's whole value: it waits there as typed
 * digits do. `-3` cannot come through `typeKey`, because a number field holding
 * `-` alone reports an empty value.
 */
function pastePage(input: HTMLInputElement, page: string) {
  const nativeSetter = Object.getOwnPropertyDescriptor(
    window.HTMLInputElement.prototype,
    'value',
  )?.set
  act(() => input.focus())
  act(() => {
    nativeSetter?.call(input, page)
    input.dispatchEvent(
      new InputEvent('input', { bubbles: true, inputType: 'insertFromPaste' }),
    )
  })
}

/** A sidecar whose two editions run to twenty pages, so `13` is a page. */
const TWENTY_PAGES = JSON.stringify({
  hub: 'raw-mono',
  editions: {
    'raw-mono': { members: [{ sha256: 'aa', pages: 20 }] },
    'en-mono': { members: [{ sha256: 'bb', pages: 20 }] },
  },
})

/** A truth document holding one dialogue box on `raw-mono` page 0. */
const ONE_BOX_ON_PAGE_0: TruthDoc = {
  taiyaku_truth: 1,
  editions: {
    'raw-mono': {
      members: [{ sha256: 'aa' }],
      pages: {
        '0': [
          {
            x: 0.1,
            y: 0.1,
            w: 0.2,
            h: 0.2,
            axis: 'v',
            kind: 'dialogue',
            ignore: false,
          },
        ],
      },
    },
  },
}

/**
 * A truth route that checks `If-Match` as `taiyaku serve` does, and answers a
 * write only when the test says so.
 *
 * `fakePorts` above answers each `put` at once and accepts any validator, so
 * it can show neither a write still in flight nor one the server refuses. The
 * validator here changes with every write that lands, as the server's does:
 * it is a hash of the stored document.
 */
function heldPorts(): {
  ports: TruthPorts
  puts: { work: string; etag: string; doc: TruthDoc }[]
  /** Answer the oldest write not yet answered, as the server would. */
  answer(): void
  /** Another labelling session's write landing: the validator moves on. */
  changeElsewhere(): void
} {
  const puts: { work: string; etag: string; doc: TruthDoc }[] = []
  const waiting: (() => void)[] = []
  let stored: TruthDoc = ONE_BOX_ON_PAGE_0
  let version = 1
  const { ports } = fakePorts({
    get: () => Promise.resolve({ doc: stored, etag: `v${version}` }),
    put: (work, etag, sent) => {
      puts.push({ work, etag, doc: sent })
      return new Promise((resolve, reject) => {
        waiting.push(() => {
          if (etag !== `v${version}`) {
            reject(
              new Error(
                'writing truth: 412 this truth document has changed since you read it',
              ),
            )
            return
          }
          stored = sent
          version += 1
          resolve({ doc: stored, etag: `v${version}` })
        })
      })
    },
  })
  return {
    ports,
    puts,
    answer: () => waiting.shift()?.(),
    changeElsewhere: () => {
      version += 1
    },
  }
}

/**
 * Two works, `a` and `b`, each with a box on page 0, behind a truth route
 * that checks `If-Match` against that work's own document and answers a write
 * only when the test says so.
 *
 * Page 0 being labelled in both is what `twoWorkPorts` above leaves out: the
 * page a work opens on then saves itself on arrival, through the same debounce
 * an edit in the work just left may still be waiting in.
 */
function twoHeldWorks() {
  const stored: Record<string, { doc: TruthDoc; version: number }> = {
    a: { doc: ONE_BOX_ON_PAGE_0, version: 1 },
    b: { doc: ONE_BOX_ON_PAGE_0, version: 1 },
  }
  const puts: { work: string; etag: string; kind: string }[] = []
  /** Every `get` in order, by work. */
  const gets: string[] = []
  const waiting: { work: string; settle(failure?: string): void }[] = []
  const etagOf = (work: string) => `${work}${stored[work].version}`
  const kindIn = (doc: TruthDoc) => doc.editions['raw-mono'].pages['0'][0]?.kind
  const { ports } = fakePorts({
    works: () => Promise.resolve(['a', 'b']),
    get: (work) => {
      gets.push(work)
      return Promise.resolve({ doc: stored[work].doc, etag: etagOf(work) })
    },
    put: (work, etag, sent) => {
      puts.push({ work, etag, kind: kindIn(sent) })
      return new Promise((resolve, reject) => {
        const settle = (failure?: string) => {
          if (failure !== undefined) {
            reject(new Error(failure))
          } else if (etag !== etagOf(work)) {
            reject(new Error('412 changed since you read it'))
          } else {
            stored[work] = { doc: sent, version: stored[work].version + 1 }
            resolve({ doc: sent, etag: etagOf(work) })
          }
        }
        waiting.push({ work, settle })
      })
    },
  })
  return {
    ports,
    puts,
    gets,
    /** The kind of the box the server holds for `work`. */
    kind: (work: string) => kindIn(stored[work].doc),
    /** Answer `work`'s oldest unanswered write; `failure` is one that never reached the server. */
    answer: async (work: string, failure?: string) => {
      const at = waiting.findIndex((write) => write.work === work)
      if (at < 0) throw new Error(`no write of ${work} is waiting`)
      waiting.splice(at, 1)[0].settle(failure)
      await flush()
    },
    /** Another session's write landing: `work`'s box becomes a `logo`. */
    changeElsewhere: (work: string) => {
      const doc = structuredClone(stored[work].doc)
      doc.editions['raw-mono'].pages['0'][0].kind = 'logo'
      stored[work] = { doc, version: stored[work].version + 1 }
    },
  }
}

/** Choose a work in the picker, without waiting for it to open. */
function pickWork(host: HTMLElement, work: string) {
  const [workSelect] = selects(host)
  act(() => {
    workSelect.value = work
    workSelect.dispatchEvent(new Event('change', { bubbles: true }))
  })
}

const textOf = (host: HTMLElement, id: string) =>
  host.querySelector(`[data-testid="${id}"]`)?.textContent

/** The kind of the first box drawn, or `undefined` when none is. */
const kindShown = (host: HTMLElement) =>
  host.querySelector('[data-kind]')?.getAttribute('data-kind')

/**
 * Give the page area and its image a size, and put the pointer at the middle
 * of `ONE_BOX_ON_PAGE_0`'s box, where `Tab` looks for one to select.
 */
function pointAtTheBox(host: HTMLElement) {
  const area = host.querySelector('[data-testid="label-page"]') as HTMLElement
  const img = area.querySelector('img') as HTMLImageElement
  for (const el of [area, img]) stubRect(el, { width: 100, height: 100 })
  stubNatural(img, 100, 100)
  act(() => {
    area.dispatchEvent(
      new PointerEvent('pointermove', {
        clientX: 20,
        clientY: 20,
        bubbles: true,
      }),
    )
  })
}

/** Select the one box on screen and tag it with a kind key. */
function tagTheBox(host: HTMLElement, key: string) {
  const box = host.querySelector('[data-testid^="region-"]') as HTMLElement
  act(() => {
    box.dispatchEvent(new MouseEvent('click', { bubbles: true }))
  })
  press(key)
}

/** The tab going away, which sends a write still waiting out its debounce. */
function hide() {
  act(() => {
    window.dispatchEvent(new Event('pagehide'))
  })
}

/** `Annotations.test.tsx`'s `stubRect`/`stubNatural`, for the same reason:
 * jsdom has no layout engine, so a real `<img>`'s `getBoundingClientRect()`
 * and `naturalWidth`/`naturalHeight` are zero until stubbed. */
function stubRect(
  el: Element,
  rect: { left?: number; top?: number; width: number; height: number },
) {
  const full = {
    x: rect.left ?? 0,
    y: rect.top ?? 0,
    width: rect.width,
    height: rect.height,
    top: rect.top ?? 0,
    left: rect.left ?? 0,
    right: (rect.left ?? 0) + rect.width,
    bottom: (rect.top ?? 0) + rect.height,
    toJSON() {
      return this
    },
  }
  ;(el as HTMLElement).getBoundingClientRect = () => full as DOMRect
}

function stubNatural(img: HTMLImageElement, w: number, h: number) {
  Object.defineProperty(img, 'naturalWidth', { value: w, configurable: true })
  Object.defineProperty(img, 'naturalHeight', { value: h, configurable: true })
}

describe('Labeller with ports', () => {
  it('is the plain standalone editor, with no picker, when ports are not given', () => {
    const host = mount(<Labeller />)
    expect(host.querySelectorAll('select')).toHaveLength(0)
  })

  it('lists works and the sidecar-derived editions once loaded, hub first', async () => {
    const { ports } = fakePorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const [work, edition] = selects(host)
    expect(work.value).toBe('gotoubun')
    expect([...edition.options].map((o) => o.value)).toEqual([
      'raw-mono',
      'en-mono',
    ])
    expect(edition.value).toBe('raw-mono')
  })

  it('shows the work title, since the id cannot tell the four works apart', async () => {
    // Every sidecar in the corpus is named `taiyaku.json`, and the work id is
    // that filename's stem — so the picker reads `taiyaku` whichever volume is
    // being served. Restarting `serve` onto the next work mid-session leaves
    // this control identical, and the title is the only thing that changes.
    const { ports } = fakePorts({
      sidecar: () =>
        Promise.resolve(
          JSON.stringify({
            hub: 'raw-mono',
            work: { title: 'Kaguya-sama v01', reading: 'rtl' },
            editions: {
              'raw-mono': { members: [{ sha256: 'aa', pages: 3 }] },
            },
          }),
        ),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    expect(host.querySelector('[data-testid="work-title"]')?.textContent).toBe(
      'Kaguya-sama v01',
    )
  })

  it('drives the pickers as usual when the sidecar carries no title', async () => {
    // `fakePorts`' own sidecar has no `work` block. The title is a convenience
    // and its absence must cost only itself — not the edition list beside it.
    const { ports } = fakePorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    expect(host.querySelector('[data-testid="work-title"]')).toBeNull()
    const [, edition] = selects(host)
    expect([...edition.options].map((o) => o.value)).toEqual([
      'raw-mono',
      'en-mono',
    ])
  })

  it('comes back to the edition and page it was left on', async () => {
    savePrefs('labeller', {
      edition: 'en-mono',
      page: 2,
      kind: 'sfx',
      axis: 'h',
    })
    const { ports } = fakePorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const [, edition] = selects(host)
    expect(edition.value).toBe('en-mono')
    expect(
      (host.querySelector('input[type="number"]') as HTMLInputElement).value,
    ).toBe('2')
  })

  it('does not count a restored page as a page anybody visited', async () => {
    // The sharpest case of the same rule that keeps the landing on page 0 out
    // of the document: the page was chosen in some earlier sitting, not now, so
    // reopening the tool must not record an observation nobody made. Otherwise
    // every reload would claim one more page had been examined and found empty.
    savePrefs('labeller', {
      edition: 'raw-mono',
      page: 2,
      kind: 'dialogue',
      axis: 'v',
    })
    const { ports, puts } = fakePorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    expect(puts).toEqual([])
    expect(
      host.querySelector('[data-testid="truth-progress"]')?.textContent,
    ).toBe('0 / 3 pages labelled')
  })

  it('ignores a remembered edition the opened work does not have', async () => {
    // Every sidecar in the corpus is `taiyaku.json`, so the work id cannot tell
    // two volumes apart: a remembered edition must not survive onto a work with
    // no such name, or the picker would show a value its own list lacks.
    savePrefs('labeller', {
      edition: 'en-fan',
      page: 0,
      kind: 'dialogue',
      axis: 'v',
    })
    const { ports } = fakePorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const [, edition] = selects(host)
    expect(edition.value).toBe('raw-mono')
  })

  it('shows progress against the sidecar page count — landing on page 0 counts nothing', async () => {
    const { ports } = fakePorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    // Landing is not labelling. The labeller opens on page 0 because it has to
    // open somewhere, and nobody chose it — so the progress readout starts at
    // zero and the document stays empty.
    expect(
      host.querySelector('[data-testid="truth-progress"]')?.textContent,
    ).toBe('0 / 3 pages labelled')
  })

  it('counts a page the labeller was actually sent to, even with no boxes on it', async () => {
    const { ports } = fakePorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    goToPage(host, '2')
    await flush()
    // The other half of the same rule: a page reached on purpose and found to
    // hold no text is a real observation, and must still be recorded.
    expect(
      host.querySelector('[data-testid="truth-progress"]')?.textContent,
    ).toBe('1 / 3 pages labelled')
  })

  it('loads an already-labelled page boxes on arrival', async () => {
    const { ports } = fakePorts({
      get: () =>
        Promise.resolve({
          doc: {
            taiyaku_truth: 1,
            editions: {
              'raw-mono': {
                members: [{ sha256: 'aa' }],
                pages: {
                  '0': [
                    {
                      x: 0.1,
                      y: 0.1,
                      w: 0.2,
                      h: 0.2,
                      axis: 'v',
                      kind: 'dialogue',
                      ignore: false,
                    },
                  ],
                },
              },
            },
          },
          etag: 'v1',
        }),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    expect(host.querySelector('[data-testid="box-count"]')?.textContent).toBe(
      '1',
    )
  })

  it('writes a present-but-empty key for a page navigated to and left with no edits, on hide', async () => {
    const { ports, puts } = fakePorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    goToPage(host, '1')
    await flush()
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    expect(puts.length).toBeGreaterThan(0)
    const written = puts[puts.length - 1].doc
    expect(written.editions['raw-mono'].pages['1']).toEqual([])
  })

  it('writes nothing at all for a session that only ever landed on page 0', async () => {
    const { ports, puts } = fakePorts()
    mount(<Labeller ports={ports} />)
    await flush()
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    // Not "wrote an empty document" — wrote *nothing*. A put here would carry a
    // `pages` key for page 0, which is a phantom page.
    expect(puts).toEqual([])
  })

  it('persists deleting the last box on a page, rather than silently keeping it', async () => {
    const { ports, puts } = fakePorts({
      get: () =>
        Promise.resolve({
          doc: {
            taiyaku_truth: 1,
            editions: {
              'raw-mono': {
                members: [{ sha256: 'aa' }],
                pages: {
                  '0': [
                    {
                      x: 0.1,
                      y: 0.1,
                      w: 0.2,
                      h: 0.2,
                      axis: 'v',
                      kind: 'dialogue',
                      ignore: false,
                    },
                  ],
                },
              },
            },
          },
          etag: 'v1',
        }),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    // Page 0 was landed on, not chosen, and removing the one box leaves it
    // empty — the exact shape the `deliberate` guard would swallow if it did
    // not also ask whether the document already keys this page.
    const box = host.querySelector('[data-testid^="region-"]') as HTMLElement
    act(() => {
      box.dispatchEvent(new MouseEvent('click', { bubbles: true }))
    })
    act(() => {
      window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Delete' }))
    })
    await flush()
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    expect(puts.length).toBeGreaterThan(0)
    expect(puts[puts.length - 1].doc.editions['raw-mono'].pages['0']).toEqual(
      [],
    )
  })

  it('never writes a key for a page nobody has navigated to', async () => {
    const { ports, puts } = fakePorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    // Visit exactly one page, so there is a real write to inspect and the
    // absence of the other two keys means something. Asserting against a
    // document nothing ever wrote would pass no matter what this code did.
    goToPage(host, '1')
    await flush()
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    const written = puts[puts.length - 1].doc
    expect(written.editions['raw-mono'].pages['1']).toEqual([])
    expect(written.editions['raw-mono'].pages['0']).toBeUndefined()
    expect(written.editions['raw-mono'].pages['2']).toBeUndefined()
  })

  it('saves an edit made to an already-labelled box', async () => {
    // Drag geometry needs real layout — jsdom has none, which is exactly why
    // `Labeller.browser.test.tsx` exists for that half. This exercises the
    // other half: select an already-loaded box by click (which does not
    // depend on layout) and edit it by key, the same path
    // `describe('Labeller keys')` above already drives.
    const { ports, puts } = fakePorts({
      get: () =>
        Promise.resolve({
          doc: {
            taiyaku_truth: 1,
            editions: {
              'raw-mono': {
                members: [{ sha256: 'aa' }],
                pages: {
                  '0': [
                    {
                      x: 0.1,
                      y: 0.1,
                      w: 0.2,
                      h: 0.2,
                      axis: 'v',
                      kind: 'dialogue',
                      ignore: false,
                    },
                  ],
                },
              },
            },
          },
          etag: 'v1',
        }),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const box = host.querySelector('[data-testid^="region-"]') as HTMLElement
    act(() => {
      box.dispatchEvent(new MouseEvent('click', { bubbles: true }))
    })
    act(() => {
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: '3', bubbles: true }),
      )
    })
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    const written = puts[puts.length - 1].doc
    expect(written.editions['raw-mono'].pages['0']).toEqual([
      { x: 0.1, y: 0.1, w: 0.2, h: 0.2, axis: 'v', kind: 'sfx', ignore: false },
    ])
  })

  it('shows a notice, rather than saving silently, when the load carried no validator', async () => {
    const { ports, puts } = fakePorts({
      get: () =>
        Promise.resolve({
          doc: { taiyaku_truth: 1, editions: {} },
          etag: undefined,
        }),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    // A deliberate visit, because landing on page 0 attempts no write at all —
    // and with nothing attempted there would be nothing for the missing
    // validator to refuse, so this test would pass without measuring.
    goToPage(host, '1')
    await flush()
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    expect(puts).toEqual([])
    expect(
      host.querySelector('[data-testid="truth-notice"]')?.textContent,
    ).toMatch(/not being saved/)
  })

  it('reports a listWorks failure rather than leaving the picker silently empty', async () => {
    const { ports } = fakePorts({
      works: () => Promise.reject(new Error('listing works: 500 disk is full')),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    expect(
      host.querySelector('[data-testid="truth-notice"]')?.textContent,
    ).toMatch(/disk is full/)
  })

  it('resets to page 0 on an edition switch, and does not count that page as visited', async () => {
    const { ports, puts } = fakePorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    // Choose a page in the first edition, so the switch below is crossing from
    // a deliberate visit rather than from the mount's own landing.
    goToPage(host, '2')
    await flush()
    const [, edition] = selects(host)
    act(() => {
      edition.value = 'en-mono'
      edition.dispatchEvent(new Event('change', { bubbles: true }))
    })
    await flush()
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    expect(page.value).toBe('0')
    expect(
      host.querySelector('[data-testid="truth-progress"]')?.textContent,
    ).toBe('0 / 3 pages labelled')
    // The switch must not carry the previous page's deliberateness with it.
    const written = puts[puts.length - 1].doc
    expect(written.editions['en-mono']).toBeUndefined()
    expect(written.editions['raw-mono'].pages['2']).toEqual([])
  })

  it('writes no key for page 0 on a switch to an edition labelled on the page left', async () => {
    // `en-mono` already holds a box on page 2, and its page 0 has never been
    // opened. The switch is made from page 2 of `raw-mono`.
    const labelled = {
      x: 0.3,
      y: 0.3,
      w: 0.2,
      h: 0.2,
      axis: 'h' as const,
      kind: 'dialogue' as const,
      ignore: false,
    }
    const { ports, puts } = fakePorts({
      get: () =>
        Promise.resolve({
          doc: {
            taiyaku_truth: 1,
            editions: {
              'en-mono': {
                members: [{ sha256: 'bb' }],
                pages: { '2': [labelled] },
              },
            },
          },
          etag: 'v1',
        }),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    goToPage(host, '2')
    await flush()
    const [, edition] = selects(host)
    act(() => {
      edition.value = 'en-mono'
      edition.dispatchEvent(new Event('change', { bubbles: true }))
    })
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    expect(page.value).toBe('0')
    expect(host.querySelector('[data-testid="box-count"]')?.textContent).toBe(
      '0',
    )
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    // Page 0 is where the switch landed, not a page anybody chose, and the
    // box on page 2 belongs to page 2: a key for page 0 would be the cover
    // recorded as examined and empty.
    const written = puts[puts.length - 1].doc
    expect(written.editions['en-mono'].pages).toEqual({ '2': [labelled] })
    expect(
      host.querySelector('[data-testid="truth-progress"]')?.textContent,
    ).toBe('1 / 3 pages labelled')
  })

  it('clamps a step past the edition’s last page', async () => {
    const { ports } = fakePorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    goToPage(host, '99')
    await flush()
    expect(page.value).toBe('2') // pageCount 3, last index 2
  })

  it('goes to the last page for a number typed past it', async () => {
    const { ports } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    typeKey(page, 'Backspace')
    typeKey(page, '9')
    typeKey(page, '9')
    expect(page.value).toBe('99')
    typeKey(page, 'Enter')
    await flush()
    expect(page.value).toBe('19')
    expect(textOf(host, 'truth-progress')).toBe('1 / 20 pages labelled')
  })

  it('goes to the cover for a number below it, and does not record it as examined', async () => {
    const { ports, puts } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    goToPage(host, '5')
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    pastePage(page, '-3')
    typeKey(page, 'Enter')
    await flush()
    expect(page.value).toBe('0')
    hide()
    await flush()
    expect(
      Object.keys(puts[puts.length - 1].doc.editions['raw-mono'].pages),
    ).toEqual(['5'])
  })

  it('gives up a number half typed on Escape', async () => {
    const { ports } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    typeKey(page, 'Backspace')
    typeKey(page, '1')
    typeKey(page, 'Escape')
    expect(page.value, 'the field shows the page still on screen').toBe('0')
    act(() => page.blur())
    await flush()
    expect(page.value).toBe('0')
    expect(textOf(host, 'truth-progress')).toBe('0 / 20 pages labelled')
  })

  it('records only the page a typed number ends on, not the prefixes on the way', async () => {
    const { ports, puts } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    // `13` from a field showing `0`: clear it, then the two digits. The field
    // passes through the empty string, `1` and `13`, and only the last is a
    // page anybody asked for.
    typeKey(page, 'Backspace')
    await flush()
    typeKey(page, '1')
    await flush()
    typeKey(page, '3')
    await flush()
    expect(page.value, 'the field shows what was typed').toBe('13')
    typeKey(page, 'Enter')
    await flush()
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    expect(puts.length).toBeGreaterThan(0)
    const written = puts[puts.length - 1].doc
    // Not `pages['1']` and `pages['0']` beside it: each would be a present,
    // empty key, which says a person looked at that page and found no text.
    expect(Object.keys(written.editions['raw-mono'].pages)).toEqual(['13'])
    expect(
      host.querySelector('[data-testid="truth-progress"]')?.textContent,
    ).toBe('1 / 20 pages labelled')
  })

  it('goes to a typed page when the field loses focus', async () => {
    const { ports, puts } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    typeKey(page, 'Backspace')
    typeKey(page, '7')
    await flush()
    // Still on the page it was on: the visit is recorded on arrival, so a
    // count that moved here would be a page recorded before it was chosen.
    expect(
      host.querySelector('[data-testid="truth-progress"]')?.textContent,
    ).toBe('0 / 20 pages labelled')
    act(() => page.blur())
    await flush()
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    expect(
      Object.keys(puts[puts.length - 1].doc.editions['raw-mono'].pages),
    ).toEqual(['7'])
  })

  it('hands the keyboard back to the boxes on Enter', async () => {
    const { ports } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    typeKey(page, '3')
    expect(document.activeElement).toBe(page)
    typeKey(page, 'Enter')
    // Still focused, the field would keep the next kind key for itself, and
    // the digit would be the start of another page number.
    expect(document.activeElement).not.toBe(page)
  })

  it.each(['Enter', 'Escape'])(
    'leaves the %s that ends an input method’s composition to it',
    async (key) => {
      const { ports } = fakePorts({
        sidecar: () => Promise.resolve(TWENTY_PAGES),
      })
      const host = mount(<Labeller ports={ports} />)
      await flush()
      const page = host.querySelector(
        'input[type="number"]',
      ) as HTMLInputElement
      typeKey(page, 'Backspace')
      typeKey(page, '7')
      for (const composing of [{ isComposing: true }, { keyCode: 229 }]) {
        act(() => {
          page.dispatchEvent(
            new KeyboardEvent('keydown', { key, bubbles: true, ...composing }),
          )
        })
        await flush()
        expect(document.activeElement, JSON.stringify(composing)).toBe(page)
        expect(page.value, JSON.stringify(composing)).toBe('7')
      }
    },
  )

  it('draws no box from a press that also left the page field for another page', async () => {
    const { ports } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    typeKey(page, 'Backspace')
    typeKey(page, '7')
    const area = host.querySelector('[data-testid="label-page"]') as HTMLElement
    // Another page is another `img`, so the sheet is stubbed before each drag.
    const layOut = () => {
      const img = area.querySelector('img') as HTMLImageElement
      for (const el of [area, img]) stubRect(el, { width: 100, height: 100 })
      stubNatural(img, 100, 100)
    }
    layOut()
    const send = (type: string, at: number) =>
      act(() => {
        area.dispatchEvent(
          new PointerEvent(type, { clientX: at, clientY: at, bubbles: true }),
        )
      })
    // A browser's order: the press, then the focus it takes from the field,
    // which goes to page 7 under the hand. The drag was begun on page 0.
    send('pointerdown', 20)
    act(() => page.blur())
    await flush()
    send('pointermove', 60)
    send('pointerup', 60)
    await flush()
    expect(page.value).toBe('7')
    expect(host.querySelector('[data-testid="box-count"]')?.textContent).toBe(
      '0',
    )
    // And the next press draws as ever.
    layOut()
    send('pointerdown', 20)
    send('pointermove', 60)
    send('pointerup', 60)
    expect(host.querySelector('[data-testid="box-count"]')?.textContent).toBe(
      '1',
    )
  })

  it('goes nowhere when the page field is left empty', async () => {
    const { ports, puts } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    goToPage(host, '5')
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    // An emptied field reads as the number 0, and page 0 is the cover: the
    // page whose correct detections an empty key charges as spurious.
    typeKey(page, 'Backspace')
    await flush()
    expect(page.value).toBe('')
    act(() => page.blur())
    await flush()
    expect(page.value, 'the field shows the page still on screen').toBe('5')
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    expect(
      Object.keys(puts[puts.length - 1].doc.editions['raw-mono'].pages),
    ).toEqual(['5'])
  })

  it('goes nowhere on an emptied page field whose event names no edit', async () => {
    const { ports, puts } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    goToPage(host, '5')
    await flush()
    // The whole value replaced by nothing, in an event shaped like a step.
    goToPage(host, '')
    await flush()
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    expect(
      Object.keys(puts[puts.length - 1].doc.editions['raw-mono'].pages),
    ).toEqual(['5'])
  })

  it('leaves the selected box’s kind alone when a digit is typed into the page field', async () => {
    const { ports, puts } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
      get: () => Promise.resolve({ doc: ONE_BOX_ON_PAGE_0, etag: 'v1' }),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const box = host.querySelector('[data-testid^="region-"]') as HTMLElement
    act(() => {
      box.dispatchEvent(new MouseEvent('click', { bubbles: true }))
    })
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    // `3` is `sfx` to the label keys and a digit to the field it is typed in.
    typeKey(page, 'Backspace')
    typeKey(page, '3')
    expect(
      host.querySelector('[data-testid="kind-readout"]')?.textContent,
    ).toBe('dialogue')
    typeKey(page, 'Enter')
    await flush()
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    const written = puts[puts.length - 1].doc
    expect(written.editions['raw-mono'].pages['0']).toEqual(
      ONE_BOX_ON_PAGE_0.editions['raw-mono'].pages['0'],
    )
    expect(Object.keys(written.editions['raw-mono'].pages)).toEqual(['0', '3'])
  })

  it('keeps the selected box when Delete is pressed in the page field', async () => {
    const { ports, puts } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
      get: () => Promise.resolve({ doc: ONE_BOX_ON_PAGE_0, etag: 'v1' }),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const box = host.querySelector('[data-testid^="region-"]') as HTMLElement
    act(() => {
      box.dispatchEvent(new MouseEvent('click', { bubbles: true }))
    })
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    // With the caret at the end of the field, where it removes no text.
    typeKey(page, 'Delete')
    await flush()
    expect(host.querySelector('[data-testid="box-count"]')?.textContent).toBe(
      '1',
    )
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()
    expect(puts[puts.length - 1].doc.editions['raw-mono'].pages['0']).toEqual(
      ONE_BOX_ON_PAGE_0.editions['raw-mono'].pages['0'],
    )
  })

  it('still answers a label key pressed on the page itself', async () => {
    const { ports } = fakePorts({
      get: () => Promise.resolve({ doc: ONE_BOX_ON_PAGE_0, etag: 'v1' }),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const box = host.querySelector('[data-testid^="region-"]') as HTMLElement
    act(() => {
      box.dispatchEvent(new MouseEvent('click', { bubbles: true }))
    })
    // The target is the page area, as after a click or a drag on it: only a
    // control that takes text keeps the label keys for itself.
    const area = host.querySelector('[data-testid="label-page"]') as HTMLElement
    act(() => {
      area.dispatchEvent(
        new KeyboardEvent('keydown', { key: '3', bubbles: true }),
      )
    })
    expect(
      host.querySelector('[data-testid="kind-readout"]')?.textContent,
    ).toBe('sfx')
  })

  it('writes a pending edit to the work it was made in, not the one switched to', async () => {
    // Draw in work A, switch to work B inside the 700 ms debounce, and the
    // timer would fire with A's document, B's work id and A's etag. Normally
    // that is a 412 and a notice — but two never-labelled works serialise to
    // identical bytes and therefore identical ETags, so `If-Match` *matches*
    // and A's boxes would land in B's `taiyaku.truth.json`. That is a box on
    // the wrong art, which `taiyaku-core`'s `TruthEdition::is_stale_for` calls
    // the sharpest form of the staleness problem. The two works below hand back
    // the same `v1` validator on purpose, so nothing but the write going to the
    // work the edit was made in can stop it.
    const { ports, puts } = twoWorkPorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()

    // An edit in work A: select its one loaded box and tag it.
    const box = host.querySelector('[data-testid^="region-"]') as HTMLElement
    act(() => {
      box.dispatchEvent(new MouseEvent('click', { bubbles: true }))
    })
    press('3')

    // ...and switch to work B before the debounce has run. No `flush()` here:
    // the point is that the save is still pending when the work changes.
    const [workSelect] = selects(host)
    act(() => {
      workSelect.value = 'b'
      workSelect.dispatchEvent(new Event('change', { bubbles: true }))
    })

    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await flush()

    expect(puts).toHaveLength(1)
    expect(puts[0].work).toBe('a')
    expect(puts[0].doc.editions['raw-mono'].pages['0']).toEqual([
      { x: 0.1, y: 0.1, w: 0.2, h: 0.2, axis: 'v', kind: 'sfx', ignore: false },
    ])
    expect(
      puts[0].doc.editions['raw-mono'].members,
      'stamped from A’s sidecar, so the document is A’s throughout',
    ).toEqual([{ sha256: 'aa' }])
  })

  it('writes an edit made during a save under the validator that save returned', async () => {
    const { ports, puts, answer } = heldPorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    hide()
    expect(puts).toHaveLength(1)
    expect(puts[0].etag).toBe('v1')
    // A second edit while the first write is still on its way: every
    // validator this page has seen so far is the one that write is about to
    // retire.
    press('4')
    answer()
    await flush()
    hide()
    await flush()
    expect(puts).toHaveLength(2)
    expect(puts[1].etag).toBe('v2')
    answer()
    await flush()
    expect(host.querySelector('[data-testid="truth-notice"]')).toBeNull()
    expect(puts[1].doc.editions['raw-mono'].pages['0'][0].kind).toBe('logo')
  })

  it('holds a second write until the first has been answered', async () => {
    const { ports, puts, answer } = heldPorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    hide()
    press('4')
    hide()
    await flush()
    // Sent now, it could only carry the validator the first write is about to
    // retire, and the server would refuse it.
    expect(puts).toHaveLength(1)
    answer()
    await flush()
    expect(puts).toHaveLength(2)
    expect(puts[1].etag).toBe('v2')
    answer()
    await flush()
    expect(host.querySelector('[data-testid="truth-notice"]')).toBeNull()
  })

  it('still says so when another session changed the document first', async () => {
    const { ports, puts, answer, changeElsewhere } = heldPorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    changeElsewhere()
    hide()
    answer()
    await flush()
    expect(puts).toHaveLength(1)
    expect(
      host.querySelector('[data-testid="truth-notice"]')?.textContent,
    ).toMatch(/has changed since you read it/)
    // And the refusal stands: a later edit is not sent under a validator this
    // page never read, which would overwrite the other session's work.
    press('4')
    hide()
    await flush()
    expect(puts[1].etag).toBe('v1')
    answer()
    await flush()
    expect(
      host.querySelector('[data-testid="truth-notice"]')?.textContent,
    ).toMatch(/has changed since you read it/)
  })

  it('sends an edit for its work when the next one opens on a labelled page', async () => {
    const { ports, puts, gets, answer, kind } = twoHeldWorks()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    pickWork(host, 'b')
    await flush()
    // Opening `b` waits for nothing of `a`'s.
    expect(gets).toEqual(['a', 'b'])
    expect(kindShown(host)).toBe('dialogue')
    hide()
    expect(puts).toEqual([
      { work: 'a', etag: 'a1', kind: 'sfx' },
      { work: 'b', etag: 'b1', kind: 'dialogue' },
    ])
    await answer('a')
    await answer('b')
    expect(kind('a')).toBe('sfx')
    expect(textOf(host, 'truth-notice')).toBeUndefined()
  })

  it.each([
    ['once the other work has opened', true],
    ['before the other work has opened', false],
  ])(
    'keeps an edit when its work is left and picked again %s',
    async (_, opened) => {
      const { ports, puts, gets, answer, kind } = twoHeldWorks()
      const host = mount(<Labeller ports={ports} />)
      await flush()
      tagTheBox(host, '3')
      pickWork(host, 'b')
      if (opened) await flush()
      pickWork(host, 'a')
      await flush()
      const ofA = () => puts.filter((put) => put.work === 'a')
      expect(ofA()).toEqual([{ work: 'a', etag: 'a1', kind: 'sfx' }])
      // Read now, `a` would come back without the edit on its way.
      expect(gets).toEqual(['a', 'b'])
      expect(kindShown(host)).toBeUndefined()
      await answer('a')
      expect(gets).toEqual(['a', 'b', 'a'])
      expect(kindShown(host)).toBe('sfx')
      // And the next edit goes out under the validator that write returned.
      tagTheBox(host, '4')
      hide()
      expect(ofA().at(-1)).toEqual({ work: 'a', etag: 'a2', kind: 'logo' })
      await answer('a')
      expect(kind('a')).toBe('logo')
      expect(textOf(host, 'truth-notice')).toBeUndefined()
    },
  )

  it('says a work picked again is waiting for its own save, until that is answered', async () => {
    const { ports, answer } = twoHeldWorks()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    // In a live region, so that it is read out as well.
    const waiting = () =>
      host.querySelector('[role="status"][data-testid="truth-waiting"]')
        ?.textContent
    pickWork(host, 'b')
    expect(waiting()).toBe('')
    pickWork(host, 'a')
    await flush()
    expect(waiting()).toMatch(/^Waiting for the server to answer/)
    // It is `a` that waits, and nothing else.
    pickWork(host, 'b')
    expect(waiting()).toBe('')
    pickWork(host, 'a')
    await flush()
    expect(waiting()).toMatch(/^Waiting for the server to answer/)
    await answer('a')
    expect(kindShown(host)).toBe('sfx')
    expect(waiting()).toBe('')
  })

  it('goes on saying a work is waiting when another work’s save is answered', async () => {
    const { ports, answer } = twoHeldWorks()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    const waiting = () => textOf(host, 'truth-waiting')
    pickWork(host, 'b')
    await flush()
    // `b` opened on a labelled page, whose save on arrival goes out as it is
    // left, so each work now has a save of its own on its way.
    pickWork(host, 'a')
    pickWork(host, 'b')
    await flush()
    await answer('a')
    expect(waiting()).toMatch(/^Waiting for the server to answer/)
    await answer('b')
    expect(waiting()).toBe('')
  })

  it('waits for the newest save of a work when an older one is answered first', async () => {
    const { ports, gets, answer } = twoHeldWorks()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    hide()
    tagTheBox(host, '4')
    hide()
    await answer('a')
    pickWork(host, 'b')
    pickWork(host, 'a')
    await flush()
    expect(gets).toEqual(['a', 'b'])
    expect(textOf(host, 'truth-waiting')).toMatch(
      /^Waiting for the server to answer/,
    )
    await answer('a')
    expect(gets).toEqual(['a', 'b', 'a'])
    expect(kindShown(host)).toBe('logo')
  })

  it('does not say a work is waiting for a save already answered', async () => {
    const { ports, answer } = twoHeldWorks()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    hide()
    await answer('a')
    pickWork(host, 'b')
    pickWork(host, 'a')
    expect(textOf(host, 'truth-waiting')).toBe('')
    await flush()
  })

  it('reads a work again only once every save it left behind is answered', async () => {
    const { ports, puts, gets, answer, kind } = twoHeldWorks()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    hide()
    // A second edit, still in the debounce as the work is left.
    press('4')
    pickWork(host, 'b')
    await flush()
    pickWork(host, 'a')
    await flush()
    await answer('a')
    expect(gets).toEqual(['a', 'b'])
    await answer('a')
    expect(gets).toEqual(['a', 'b', 'a'])
    expect(puts.filter((put) => put.work === 'a')).toEqual([
      { work: 'a', etag: 'a1', kind: 'sfx' },
      { work: 'a', etag: 'a2', kind: 'logo' },
    ])
    expect(kind('a')).toBe('logo')
    expect(kindShown(host)).toBe('logo')
    expect(textOf(host, 'truth-notice')).toBeUndefined()
  })

  it.each([
    ['refused', undefined, 'logo', /412 changed since you read it/],
    ['failed', 'no connection', 'dialogue', /no connection/],
  ])(
    'opens a work whose own save was %s, and keeps saying so',
    async (_, failure, kept, said) => {
      const { ports, puts, answer, kind, changeElsewhere } = twoHeldWorks()
      const host = mount(<Labeller ports={ports} />)
      await flush()
      tagTheBox(host, '3')
      if (failure === undefined) changeElsewhere('a')
      pickWork(host, 'b')
      pickWork(host, 'a')
      await flush()
      await answer('a', failure)
      expect(kindShown(host)).toBe(kept)
      expect(textOf(host, 'truth-notice')).toMatch(said)
      // The page it opens on saves itself, and that landing says nothing
      // about the edit that was not kept.
      hide()
      await answer('a')
      expect(puts.map((put) => put.kind)).toEqual(['sfx', kept])
      expect(kind('a')).toBe(kept)
      expect(textOf(host, 'truth-notice')).toMatch(said)
    },
  )

  it('says a save was refused after its work was left, whatever the next work does', async () => {
    const held = twoHeldWorks()
    // `b` opens after the refusal, so its opening could clear it.
    let openB = () => {}
    const ports: TruthPorts = {
      ...held.ports,
      get: async (work) => {
        if (work === 'b') await new Promise<void>((go) => (openB = go))
        return held.ports.get(work)
      },
    }
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    held.changeElsewhere('a')
    pickWork(host, 'b')
    await held.answer('a')
    // Named, since the work on screen is no longer the one it is about.
    const said = 'a: 412 changed since you read it'
    expect(textOf(host, 'truth-notice')).toBe(said)
    openB()
    await flush()
    expect(kindShown(host)).toBe('dialogue')
    expect(textOf(host, 'truth-notice')).toBe(said)
    hide()
    await held.answer('b')
    expect(textOf(host, 'truth-notice')).toBe(said)
    expect(held.kind('a')).toBe('logo')
    // The next work picked starts clean.
    pickWork(host, 'a')
    await flush()
    expect(textOf(host, 'truth-notice')).toBeUndefined()
  })

  it('keeps the refusal of the work left when the next work’s save is refused too', async () => {
    const { ports, answer } = twoHeldWorks()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    pickWork(host, 'b')
    await flush()
    await answer('a', 'no connection')
    // `b` opened on a labelled page, whose save on arrival is still waiting.
    hide()
    await answer('b', '500 disk full')
    expect(textOf(host, 'truth-notice')).toBe('a: no connection 500 disk full')
    // A save of `b` that lands answers for `b` alone.
    tagTheBox(host, '4')
    hide()
    await answer('b')
    expect(textOf(host, 'truth-notice')).toBe('a: no connection')
  })

  it('keeps the refusal of an edit lost when its work is read again and saved', async () => {
    const { ports, answer, kind } = twoHeldWorks()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    pickWork(host, 'b')
    pickWork(host, 'a')
    await flush()
    await answer('a', 'no connection')
    // Read again without the edit, `a` is refused once more on arrival.
    hide()
    await answer('a', '500 disk full')
    expect(textOf(host, 'truth-notice')).toBe('no connection 500 disk full')
    tagTheBox(host, '4')
    hide()
    await answer('a')
    expect(kind('a')).toBe('logo')
    expect(textOf(host, 'truth-notice')).toBe('no connection')
  })

  it('says both that a save failed and that the next work could not be read', async () => {
    const held = twoHeldWorks()
    const ports: TruthPorts = {
      ...held.ports,
      get: (work) =>
        work === 'b'
          ? Promise.reject(new Error('b is unreadable'))
          : held.ports.get(work),
    }
    const host = mount(<Labeller ports={ports} />)
    await flush()
    tagTheBox(host, '3')
    pickWork(host, 'b')
    await held.answer('a', 'no connection')
    expect(textOf(host, 'truth-notice')).toBe(
      'a: no connection b is unreadable',
    )
  })

  it('goes to no page while a work is opening', async () => {
    const held = twoHeldWorks()
    let openB = () => {}
    const ports: TruthPorts = {
      ...held.ports,
      // `b` keeps `fakePorts`' three pages, under the same edition name.
      sidecar: (work) =>
        work === 'a' ? Promise.resolve(TWENTY_PAGES) : held.ports.sidecar(work),
      get: async (work) => {
        if (work === 'b') await new Promise<void>((go) => (openB = go))
        return held.ports.get(work)
      },
    }
    const host = mount(<Labeller ports={ports} />)
    await flush()
    pickWork(host, 'b')
    await flush()
    // A page `a` has and `b` does not.
    goToPage(host, '15')
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    expect(page.value).toBe('0')
    openB()
    await flush()
    // Page 0 alone, which `b` holds a box on.
    expect(textOf(host, 'truth-progress')).toBe('1 / 3 pages labelled')
    goToPage(host, '2')
    await flush()
    expect(textOf(host, 'truth-progress')).toBe('2 / 3 pages labelled')
  })

  it('draws no box while a work is opening', async () => {
    const { ports } = twoHeldWorks()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    pickWork(host, 'b')
    pointAtTheBox(host)
    const area = host.querySelector('[data-testid="label-page"]') as HTMLElement
    for (const [type, at] of [
      ['pointerdown', 50],
      ['pointermove', 90],
      ['pointerup', 90],
    ] as const) {
      act(() => {
        area.dispatchEvent(
          new PointerEvent(type, { clientX: at, clientY: at, bubbles: true }),
        )
      })
    }
    // Nor any of the work just left: an edit to one would be saved nowhere.
    expect(textOf(host, 'box-count')).toBe('0')
    await flush()
    expect(textOf(host, 'box-count')).toBe('1')
  })

  it.each([
    ['a step', false],
    ['a number half typed', true],
  ])(
    'hands the keyboard to the box Tab selects after %s in the page field',
    async (_, typing) => {
      const { ports, puts } = fakePorts({
        sidecar: () => Promise.resolve(TWENTY_PAGES),
        get: () => Promise.resolve({ doc: ONE_BOX_ON_PAGE_0, etag: 'v1' }),
      })
      const host = mount(<Labeller ports={ports} />)
      await flush()
      const page = host.querySelector(
        'input[type="number"]',
      ) as HTMLInputElement
      act(() => page.focus())
      if (typing) {
        typeKey(page, '1')
        expect(page.value).toBe('01')
      } else {
        goToPage(host, '1')
        goToPage(host, '0')
      }
      await flush()
      const visited = textOf(host, 'truth-progress')
      pointAtTheBox(host)
      act(() => {
        page.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Tab',
            bubbles: true,
            cancelable: true,
          }),
        )
      })
      expect(textOf(host, 'kind-readout')).toBe('dialogue')
      expect(document.activeElement).not.toBe(page)
      await flush()
      expect(page.value).toBe('0')
      expect(textOf(host, 'truth-progress')).toBe(visited)
      press('3')
      hide()
      await flush()
      const pages = puts[puts.length - 1].doc.editions['raw-mono'].pages
      expect(pages['0'][0].kind).toBe('sfx')
      expect(Object.keys(pages)).toEqual(typing ? ['0'] : ['0', '1'])
    },
  )

  it('leaves the page field alone when Tab finds no box to select', async () => {
    const { ports } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    typeKey(page, '7')
    typeKey(page, 'Tab')
    expect(document.activeElement).toBe(page)
    expect(page.value).toBe('07')
  })

  it('keeps a number half typed when the window loses the focus', async () => {
    const { ports } = fakePorts({
      sidecar: () => Promise.resolve(TWENTY_PAGES),
    })
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const page = host.querySelector('input[type="number"]') as HTMLInputElement
    typeKey(page, 'Backspace')
    typeKey(page, '1')
    // A window losing the focus blurs the field and leaves it the active
    // element, which `blur()` does not.
    act(() => {
      page.dispatchEvent(new FocusEvent('focusout', { bubbles: true }))
    })
    await flush()
    expect(document.activeElement).toBe(page)
    expect(page.value).toBe('1')
    expect(textOf(host, 'truth-progress')).toBe('0 / 20 pages labelled')
    // Back in the window, the rest of the number follows.
    typeKey(page, '3')
    typeKey(page, 'Enter')
    await flush()
    expect(page.value).toBe('13')
    expect(textOf(host, 'truth-progress')).toBe('1 / 20 pages labelled')
  })

  it('does not carry one work’s boxes onto the next work’s page', async () => {
    // The same pairing, seen from the editor rather than the wire. A work
    // switch that reloaded `boxes` from the *previous* work's document — `doc`
    // still the old one — would open the new work's page 0 holding art it has
    // nothing to do with, and the next keystroke would save it there.
    const { ports } = twoWorkPorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    expect(host.querySelector('[data-testid="box-count"]')?.textContent).toBe(
      '1',
    )

    const [workSelect] = selects(host)
    act(() => {
      workSelect.value = 'b'
      workSelect.dispatchEvent(new Event('change', { bubbles: true }))
    })
    await flush()

    expect(host.querySelector('[data-testid="box-count"]')?.textContent).toBe(
      '0',
    )
  })

  it('positions the overlay over the painted image, not the whole page area, once the page decodes', async () => {
    const { ports } = fakePorts()
    const host = mount(<Labeller ports={ports} />)
    await flush()
    const page = host.querySelector('[data-testid="label-page"]') as HTMLElement
    stubRect(page, { width: 400, height: 400 })
    const img = host.querySelector('img') as HTMLImageElement
    stubRect(img, { width: 400, height: 400 })
    stubNatural(img, 200, 100) // 2:1 art, letterboxed top and bottom once fit into a 400x400 box.
    act(() => {
      img.dispatchEvent(new Event('load'))
    })
    const frame = host.querySelector('.region-overlay')
      ?.parentElement as HTMLElement
    expect(frame.style.top).toBe('100px')
    expect(frame.style.height).toBe('200px')
    expect(frame.style.left).toBe('0px')
    expect(frame.style.width).toBe('400px')
  })
})

/**
 * `label.html`'s page: the editor for an administrator alone (O58), since the
 * server refuses any other account's truth write. Every port is a spy, so "no
 * call" covers the four, not only the list of works.
 */
describe('LabelPage', () => {
  const account = (admin: boolean): Me => ({
    user_id: 2,
    admin,
    can_download: true,
    can_stream: true,
    can_stamp: false,
  })

  function spiedPorts() {
    const { ports } = fakePorts()
    const spied = {
      works: vi.fn(ports.works),
      sidecar: vi.fn(ports.sidecar),
      get: vi.fn(ports.get),
      put: vi.fn(ports.put),
    }
    const calls = () =>
      Object.values(spied).reduce((n, port) => n + port.mock.calls.length, 0)
    return { ports: spied satisfies TruthPorts, calls }
  }

  it('tells an account that is not an administrator why, and asks no port', async () => {
    const { ports, calls } = spiedPorts()
    const host = mount(
      <LabelPage ports={ports} who={() => Promise.resolve(account(false))} />,
    )
    await flush()
    expect(host.querySelector('[role="status"]')?.textContent).toBe(
      'Only an administrator can label pages: the labels are shared by every account on this server.',
    )
    expect(selects(host)).toHaveLength(0)
    expect(ports.works).not.toHaveBeenCalled()
    expect(calls()).toBe(0)
  })

  it('draws the editor for an administrator once the account answers, listing the works once', async () => {
    const { ports } = spiedPorts()
    const who = vi.fn(() => Promise.resolve(account(true)))
    const host = mount(<LabelPage ports={ports} who={who} />)
    expect(host.innerHTML).toBe('')
    await flush()
    expect(who).toHaveBeenCalledOnce()
    expect(selects(host)[0]?.value).toBe('gotoubun')
    expect(ports.works).toHaveBeenCalledOnce()
  })

  it('a signed-out visit says so, draws no editor and asks no port', async () => {
    const { ports, calls } = spiedPorts()
    const host = mount(
      <LabelPage
        ports={ports}
        who={() => Promise.reject(new Unauthenticated())}
      />,
    )
    await flush()
    expect(host.querySelector('[role="alert"]')?.textContent).toBe(
      'not signed in',
    )
    expect(selects(host)).toHaveLength(0)
    expect(calls()).toBe(0)
  })
})
