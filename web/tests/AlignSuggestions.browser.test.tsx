import { describe, expect, it, vi } from 'vitest'
import { page } from 'vitest/browser'
import type * as align from '../src/alignSuggestions'
import * as curation from '../src/curation'
import '../src/index.css'
import { Proposals } from '../src/Proposals'
import { flush } from './support/async'
import { mount } from './support/mount'
import { coarseRulesOn, pressArea } from './support/pointer'

/**
 * The Align tab's rows and the page size's control, laid out: what a long
 * edition key leaves of the title, and where a press on the control lands.
 */

const LONG_KEY = 'en-official-digital-coloured-comics'

const side = (series: string, key: string): align.AlignSide => ({
  sha256: key.padEnd(64, '0'),
  slug: key,
  series,
  volume: 13,
  volume_end: null,
  key,
  kind: null,
  path: `/srv/manga/${series}/v13.cbz`,
  pages: 200,
  slots: 200,
})

const suggestion: align.AlignSuggestion = {
  id: 1,
  v: 0.74,
  long_paired: 140,
  a: side('Kaguya-sama', 'ja'),
  b: side('Love Is War', LONG_KEY),
  decided_at: null,
  in_effect: false,
}

vi.mock('../src/curation', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/curation')>()),
  listProposals: vi.fn(),
}))
vi.mock('../src/alignSuggestions', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/alignSuggestions')>()),
  listAlignSuggestions: vi.fn(async () => ({
    suggestions: [suggestion],
    counts: { volume: 1 },
  })),
}))

async function inboxAt(width: number): Promise<HTMLElement> {
  await page.viewport(width, 640)
  vi.mocked(curation.listProposals).mockResolvedValue({
    proposals: [],
    counts: { 'edition-of': 1, align: 1 },
  })
  let host: HTMLElement | undefined
  await flush(() => {
    host = mount(
      <div className="library" style={{ height: '640px' }}>
        <div className="sidebar-column" />
        <main>
          <Proposals />
        </main>
      </div>,
    )
  })
  // Text is narrower before the web fonts arrive.
  await document.fonts.ready
  if (!host) throw new Error('nothing mounted')
  return host
}

function found<T extends Element = HTMLElement>(
  parent: Element,
  selector: string,
): T {
  const el = parent.querySelector<T>(selector)
  if (el === null) throw new Error(`no ${selector}`)
  return el
}

/** The page size's checkbox and its label: the row holds two of each. */
function sizeControl(host: HTMLElement) {
  const label = [...host.querySelectorAll('.weak-check label')].find(
    (l) => l.textContent === 'Show larger pages',
  )
  if (label === undefined) throw new Error('no page size control')
  return { label, box: found(label, 'input') }
}

describe('an align row whose edition key is long', () => {
  it.each([320, 390, 768, 1280])(
    'keeps its title in sight and its key inside the row at %i px',
    async (width) => {
      const host = await inboxAt(width)
      const tab = [...host.querySelectorAll('.proposal-tabs button')].find(
        (b) => b.textContent?.startsWith('Align'),
      )
      await flush(() => (tab as HTMLElement).click())
      await expect.poll(() => host.querySelector('.align-line')).not.toBeNull()

      const line = found(host, '.align-line')
      for (const row of line.querySelectorAll('.align-side')) {
        const title = found(row, '.align-title').getBoundingClientRect()
        const tag = found(row, '.align-tag').getBoundingClientRect()
        const box = row.getBoundingClientRect()
        const name = row.textContent ?? ''
        expect.soft(title.width, `${name}: title`).toBeGreaterThan(60)
        expect
          .soft(tag.right, `${name}: key`)
          .toBeLessThanOrEqual(box.right + 0.5)
        expect
          .soft(tag.left, `${name}: key beside the title`)
          .toBeGreaterThanOrEqual(title.right)
      }
      const right = line.getBoundingClientRect().right
      const long = [...line.querySelectorAll('.align-tag')].at(-1)
      expect(long?.getBoundingClientRect().right).toBeLessThanOrEqual(right)
      expect(document.documentElement.scrollWidth).toBeLessThanOrEqual(width)
    },
  )
})

describe('the page size control', () => {
  it('is pressed by its words as well as its box', async () => {
    const host = await inboxAt(1100)
    const { label, box } = sizeControl(host)
    const area = pressArea(label)
    const drawn = box.getBoundingClientRect()
    expect(area.width).toBeGreaterThan(drawn.width + 60)
    expect((box as HTMLInputElement).checked).toBe(false)
    const hit = document.elementFromPoint(
      area.right - 4,
      area.top + area.height / 2,
    )
    await flush(() => (hit as HTMLElement).click())
    expect((box as HTMLInputElement).checked).toBe(true)
    localStorage.clear()
  })

  it('takes a finger over 44 px of height', async () => {
    const restore = coarseRulesOn()
    try {
      const host = await inboxAt(390)
      const { label } = sizeControl(host)
      label.scrollIntoView({ block: 'center' })
      expect(pressArea(label).height).toBeGreaterThanOrEqual(44)
    } finally {
      restore()
    }
  })
})
