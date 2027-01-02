import { describe, expect, it } from 'vitest'
import { userEvent } from 'vitest/browser'
import '../src/index.css'
import { Labeller } from '../src/Labeller'
import type { TruthDoc } from '../src/truth'
import type { TruthPorts } from '../src/truthWrite'
import { withoutAct } from './support/act'
import { mount } from './support/mount'

/**
 * The labeller's page field under real keys and a real pointer, in every
 * engine: what tells a typed number from a step is the `inputType` each
 * browser gives its own `input` event, and Firefox names one on a step where
 * Chromium and WebKit do not.
 */

const PAGES = 200

/**
 * The limit for the labeller to open. The first one in an engine can outlast
 * the 1 s that `expect.poll` allows by default on a busy machine.
 */
const OPENS_WITHIN = { timeout: 10_000 }

/**
 * Firefox gives the window's focus to one test's page at a time, and a press
 * in another test's page takes it. A field on a page without it sends no
 * `blur` when it loses the focus, and `blur` is what goes to a typed number.
 * So a case that fails after its page lost the window's focus is run again.
 */
let lostWindowFocus = false
window.addEventListener('blur', () => {
  lostWindowFocus = true
})
const whereFocusWasLost = { count: 3, condition: () => lostWindowFocus }

/** The labeller open on page 0 of an edition nobody has labelled. */
async function opened() {
  lostWindowFocus = false
  // The page last shown is remembered between sittings.
  localStorage.clear()
  let doc: TruthDoc = { taiyaku_truth: 1, editions: {} }
  let version = 1
  const ports: TruthPorts = {
    works: async () => ['work'],
    sidecar: async () =>
      JSON.stringify({
        hub: 'raw',
        editions: { raw: { members: [{ sha256: 'aa', pages: PAGES }] } },
      }),
    get: async () => ({ doc, etag: `v${version}` }),
    put: async (_work, _etag, sent) => {
      doc = sent
      version += 1
      return { doc, etag: `v${version}` }
    },
  }
  const host = mount(<Labeller ports={ports} />)
  await withoutAct(async () => {
    await expect
      .poll(() => host.querySelector('img')?.alt, OPENS_WITHIN)
      .toBe('work raw page 1')
  })
  const field = host.querySelector('input[type="number"]') as HTMLInputElement
  // Firefox keeps the width the field had before its `max` came until
  // something lays the field out anew, as it does itself later. Laid out anew
  // here, so a place measured in it holds.
  field.style.display = 'none'
  field.getBoundingClientRect()
  field.style.display = ''
  const area = host.querySelector('[data-testid="label-page"]') as HTMLElement
  lostWindowFocus = false
  return {
    field,
    area,
    boxes: () => host.querySelectorAll('.region-box').length,
    /** The selected box's kind, empty when none is selected. */
    kind: () => host.querySelector('[data-testid="kind-readout"]')?.textContent,
    /** The page drawn, counted from 0 as the field counts it. */
    shown: () => Number(host.querySelector('img')?.alt.split(' ').pop()) - 1,
    visited: () =>
      host.querySelector('[data-testid="truth-progress"]')?.textContent,
  }
}

/** Keys, sent as a keyboard sends them. */
const keys = (typed: string) => userEvent.keyboard(typed)

/** The whole number in the field taken, so the next digit replaces it. */
const take = (field: HTMLInputElement) => userEvent.tripleClick(field)

describe('the page field', { retry: whereFocusWasLost }, () => {
  it.each([
    ['typed', '13'],
    ['typed full-width', '１３'],
  ])(
    'goes to a number %s on Enter, and records no page on the way',
    async (_, typed) => {
      const { field, shown, visited } = await opened()
      await withoutAct(async () => {
        await take(field)
        await keys(typed)
        expect(field.value).toBe('13')
        expect(shown()).toBe(0)
        await keys('{Enter}')
        await expect.poll(shown).toBe(13)
        await expect.poll(visited).toBe(`1 / ${PAGES} pages labelled`)
        expect(document.activeElement).not.toBe(field)
      })
    },
  )

  it('goes to a typed number when a press elsewhere takes the focus', async () => {
    const { field, area, shown, visited } = await opened()
    await withoutAct(async () => {
      await take(field)
      await keys('13')
      await userEvent.click(area)
      await expect.poll(shown).toBe(13)
      await expect.poll(visited).toBe(`1 / ${PAGES} pages labelled`)
    })
  })

  it('gives up a typed number on Escape, so a press elsewhere goes nowhere', async () => {
    const { field, area, shown, visited } = await opened()
    await withoutAct(async () => {
      await take(field)
      await keys('13')
      expect(field.value).toBe('13')
      await keys('{Escape}')
      await expect.poll(() => field.value).toBe('0')
      await userEvent.click(area)
      expect(document.activeElement).not.toBe(field)
      expect(shown()).toBe(0)
      expect(visited()).toBe(`0 / ${PAGES} pages labelled`)
    })
  })

  it('goes at once on an arrow key and on the spinner', async () => {
    const { field, shown } = await opened()
    const { width, height } = field.getBoundingClientRect()
    // Close to the middle: WebKit on macOS draws the spinner at a size of its
    // own, short of the field's top and bottom edges.
    const spin = (fromMiddle: number) =>
      userEvent.click(field, {
        position: { x: width - 8, y: height / 2 + fromMiddle },
      })
    await withoutAct(async () => {
      await take(field)
      await keys('{ArrowUp}')
      await expect.poll(shown).toBe(1)
      await spin(-4)
      await expect.poll(shown).toBe(2)
      await spin(4)
      await expect.poll(shown).toBe(1)
    })
  })

  it('gives the keyboard to the box Tab selects, and drops a number half typed', async () => {
    const { field, area, shown, boxes, kind } = await opened()
    const { width, height } = area.getBoundingClientRect()
    const at = (x: number, y: number) => ({ x: width * x, y: height * y })
    await withoutAct(async () => {
      await take(field)
      await keys('{ArrowUp}')
      await expect.poll(shown).toBe(1)
      await userEvent.dragAndDrop(area, area, {
        sourcePosition: at(0.3, 0.3),
        targetPosition: at(0.6, 0.6),
      })
      await expect.poll(boxes).toBe(1)
      await take(field)
      await keys('{ArrowUp}')
      await expect.poll(shown).toBe(2)
      await keys('{ArrowDown}')
      await expect.poll(shown).toBe(1)
      await keys('7')
      expect(field.value).not.toBe('1')
      await userEvent.hover(area, { position: at(0.45, 0.45) })
      await keys('{Tab}')
      await expect.poll(kind).toBe('dialogue')
      expect(document.activeElement).not.toBe(field)
      await keys('3')
      await expect.poll(kind).toBe('sfx')
      expect(field.value).toBe('1')
      expect(shown()).toBe(1)
    })
  })

  it('files no box under the typed page from a drag begun on the page before', async () => {
    const { field, area, shown, boxes } = await opened()
    const { width, height } = area.getBoundingClientRect()
    const drag = () =>
      userEvent.dragAndDrop(area, area, {
        sourcePosition: { x: width * 0.3, y: height * 0.3 },
        targetPosition: { x: width * 0.6, y: height * 0.6 },
      })
    await withoutAct(async () => {
      await take(field)
      await keys('13')
      await drag()
      await expect.poll(shown).toBe(13)
      expect(boxes()).toBe(0)
      await drag()
      await expect.poll(boxes).toBe(1)
    })
  })
})
