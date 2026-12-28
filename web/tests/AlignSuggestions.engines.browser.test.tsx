import { act } from 'react'
import { MemoryRouter } from 'react-router'
import { describe, expect, it, vi } from 'vitest'
import { page, userEvent } from 'vitest/browser'
import { AlignSuggestionRow } from '../src/AlignSuggestionRow'
import * as align from '../src/alignSuggestions'
import { copyPage } from '../src/copies'
import * as curation from '../src/curation'
import '../src/index.css'
import { Proposals } from '../src/Proposals'
import { deferred, flush, settleUntil } from './support/async'
import { holdOf } from './support/held'
import { mount, rerender } from './support/mount'
import { ASKED_WITHIN, servedImages } from './support/servedImages'

/**
 * The Align tab's open row, in every engine: what stays in place while its
 * evidence arrives late, what fits a narrow screen, and where the focus is
 * after a write that failed. A browser takes the focus off a button as it is
 * disabled, and each by its own code, so jsdom answers none of this.
 */

vi.mock('../src/curation', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/curation')>()),
  listProposals: vi.fn(),
}))
vi.mock('../src/alignSuggestions', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/alignSuggestions')>()),
  listAlignSuggestions: vi.fn(),
  alignSuggestionDetail: vi.fn(),
  acceptAlignSuggestion: vi.fn(),
  dismissAlignSuggestion: vi.fn(),
}))
vi.mock('../src/copies', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/copies')>()),
  copyPage: vi.fn(),
}))

const WIDTHS = [320, 390, 1280]

const side = (series: string, n: number, key: string): align.AlignSide => ({
  sha256: `${key}${n}`.padEnd(64, '0'),
  slug: `${key}-v${n}`,
  series,
  volume: n,
  volume_end: null,
  key,
  kind: null,
  path: `/srv/manga/${series}/${series} v${n}.cbz`,
  pages: 200,
  slots: 204,
})

const suggestion = (id: number): align.AlignSuggestion => ({
  id,
  v: 0.74,
  long_paired: 140,
  a: side('Kaguya-sama wa Kokurasetai', id, 'ja'),
  b: side('Love Is War', id, 'en'),
  decided_at: null,
  in_effect: false,
})

const PAGES: [number, number][] = [
  [3, 5],
  [40, 44],
  [90, 93],
]

const applies: align.AlignPreview = {
  moves: [
    {
      path: suggestion(1).b.path,
      before: { series: 'Love Is War', work: 'en-v1', edition: 'en' },
      after: { series: 'Kaguya-sama', work: 'ja-v1', edition: 'en' },
    },
  ],
  reason: null,
}

const detail = (preview = applies): align.AlignDetail => ({
  suggestion: suggestion(1),
  pages: PAGES,
  preview,
})

const named = (series: string): align.AlignNamed => ({
  sha256: series.padEnd(64, '0'),
  slug: series.toLowerCase(),
  series,
  volume: 13,
  volume_end: null,
  key: 'ja',
  path: `/srv/manga/Originals/${series}/${series} v13.cbz`,
  root_id: 3,
})

const refused: align.AlignPreview = {
  moves: [],
  reason: 'the join would put two files under one edition key',
  blocked_by: {
    kind: 'key-taken',
    key: 'ja',
    holder: named('Monster'),
    moving: named('Monster - The Perfect Edition - Kanzenban'),
    pattern: 'Monster - The Perfect Edition - Kanzenban/',
    suggested_key: 'ja-the-perfect-edition-kanzenban',
    ends_split: null,
    set_series: null,
    no_series: 'others',
  },
}

/** The Align tab `width` px wide, its two rows closed. */
async function alignTabAt(width: number): Promise<HTMLElement> {
  await page.viewport(width, 1200)
  vi.mocked(curation.listProposals).mockResolvedValue({
    proposals: [],
    counts: { 'edition-of': 1, align: 2 },
  })
  vi.mocked(align.listAlignSuggestions).mockResolvedValue({
    suggestions: [suggestion(1), suggestion(2)],
    counts: { volume: 2 },
  })
  let host: HTMLElement | undefined
  await flush(() => {
    host = mount(
      <MemoryRouter>
        <div className="library" style={{ height: '1200px' }}>
          <div className="sidebar-column" />
          <main>
            <Proposals />
          </main>
        </div>
      </MemoryRouter>,
    )
  })
  if (host === undefined) throw new Error('nothing mounted')
  const drawn = host
  await settleUntil('the tabs', () => tabOf(drawn) !== undefined, 5000)
  await flush(() => tabOf(drawn)?.click())
  await settleUntil(
    'the rows',
    () => drawn.querySelectorAll('.align-line').length === 2,
    5000,
  )
  // The rows ask for faces the tabs did not, and are drawn in others meanwhile.
  await document.fonts.ready
  return drawn
}

const tabOf = (host: HTMLElement) =>
  [...host.querySelectorAll<HTMLElement>('.proposal-tabs button')].find((b) =>
    b.textContent?.startsWith('Align'),
  )

function found<T extends Element = HTMLElement>(
  parent: Element,
  selector: string,
): T {
  const el = parent.querySelector<T>(selector)
  if (el === null) throw new Error(`no ${selector}`)
  return el
}

/** Where each element `selector` names is drawn, to the pixel. */
const placed = (host: Element, selector: string) =>
  [...host.querySelectorAll(selector)].map((el) => {
    const { left, top, width, height } = el.getBoundingClientRect()
    return [left, top, width, height].map(Math.round)
  })

/** Focus and press, as a click does in the engines that focus a button. */
async function press(button: HTMLElement) {
  button.focus()
  await flush(() => button.click())
}

describe('an open align row whose evidence arrives late', () => {
  it.each(WIDTHS)(
    'keeps its pages and Accept in place at %i px',
    async (width) => {
      // The engines run at once and share the server that holds the images.
      const run = `align-${width}-${crypto.randomUUID()}`
      const images = PAGES.flatMap((_, at) => [2 * at, 2 * at + 1])
      vi.mocked(copyPage).mockImplementation((sha256, number) => {
        const at = PAGES.findIndex((pair) => pair.includes(number))
        const image = 2 * at + (sha256.startsWith('ja') ? 0 : 1)
        return `/served-image.svg?run=${run}&image=${image}&width=700&height=900`
      })
      await servedImages.serve(run, images)
      try {
        const late = deferred<align.AlignDetail>()
        vi.mocked(align.alignSuggestionDetail).mockReturnValueOnce(late.promise)
        const host = await alignTabAt(width)
        const line = found(host, '.align-line')
        const lineAt = placed(host, '.align-line')[0]
        await flush(() => line.click())
        expect(found(host, '.loading').textContent).toBe(
          'Reading the evidence…',
        )
        expect(placed(host, '.align-line')[0], 'while it is read').toEqual(
          lineAt,
        )

        await flush(() => late.resolve(detail()))
        await document.fonts.ready
        const watched =
          '.align-line, .page-pairs li, .page-pairs img, .align-accept, button.accept'
        const before = placed(host, watched)
        expect(before[0], 'the line as the evidence lands').toEqual(lineAt)
        const drawn = [
          ...host.querySelectorAll<HTMLImageElement>('.page-pairs img'),
        ]
        expect(drawn).toHaveLength(images.length)
        await vi.waitFor(
          async () =>
            expect((await servedImages.asked(run)).sort()).toEqual(images),
          ASKED_WITHIN,
        )
        expect(drawn.every((img) => img.naturalWidth === 0)).toBe(true)

        for (const image of images) {
          await servedImages.release(run, image)
          await drawn[image].decode()
          expect(drawn[image].naturalWidth).toBeGreaterThan(0)
          expect(placed(host, watched), `after image ${image}`).toEqual(before)
        }

        // Reopened, it draws what it had while it asks again.
        const again = deferred<align.AlignDetail>()
        vi.mocked(align.alignSuggestionDetail).mockReturnValueOnce(
          again.promise,
        )
        await flush(() => line.click())
        await flush(() => line.click())
        expect(holdOf(found(host, 'button.accept'))).toBe('held')
        const box =
          '.align-line, .page-pairs li, .page-pairs img, .align-accept'
        const reopened = placed(host, box)
        await flush(() => again.resolve(detail()))
        expect(holdOf(found(host, 'button.accept'))).toBe('free')
        expect(placed(host, box), 'after the new answer').toEqual(reopened)
      } finally {
        await servedImages.stop(run)
      }
    },
  )
})

describe('an open align row that is refused', () => {
  it.each(WIDTHS)(
    'keeps what blocks it inside the row at %i px',
    async (width) => {
      vi.mocked(copyPage).mockReturnValue('data:,')
      vi.mocked(align.alignSuggestionDetail).mockResolvedValue(detail(refused))
      const host = await alignTabAt(width)
      await flush(() => found(host, '.align-line').click())
      const panel = found(host, '.proposal-detail')
      expect(panel.querySelectorAll('.ways-out > li')).toHaveLength(3)
      const { left, right } = panel.getBoundingClientRect()
      for (const el of panel.querySelectorAll('.align-accept *')) {
        const box = el.getBoundingClientRect()
        const name = el.textContent ?? ''
        expect.soft(box.left, name).toBeGreaterThanOrEqual(left - 0.5)
        expect.soft(box.right, name).toBeLessThanOrEqual(right + 0.5)
      }
      expect(document.documentElement.scrollWidth).toBeLessThanOrEqual(width)
    },
  )
})

describe('the focus, when an align write fails and its row stays', () => {
  const FAILED = '/api/library/matches/1: 500 the store refused a write'

  it.each([
    ['.dismiss', vi.mocked(align.dismissAlignSuggestion)],
    ['button.accept', vi.mocked(align.acceptAlignSuggestion)],
  ])('stays on %s', async (selector, write) => {
    vi.mocked(copyPage).mockReturnValue('data:,')
    vi.mocked(align.alignSuggestionDetail).mockResolvedValue(detail())
    const answer = deferred<never>()
    write.mockReset().mockReturnValue(answer.promise)
    const host = await alignTabAt(1280)
    await flush(() => found(host, '.align-line').click())
    const button = found(host, selector)
    await press(button)
    expect(write).toHaveBeenCalledTimes(1)
    // Two frames: a browser moves the focus as it draws, not as the DOM changes.
    await new Promise((r) =>
      requestAnimationFrame(() => requestAnimationFrame(r)),
    )
    expect(document.activeElement, 'while it is sent').toBe(button)
    await press(button)
    expect(write, 'a second press').toHaveBeenCalledTimes(1)

    await flush(() => answer.reject(new Error(FAILED)))
    expect(found(host, '[role="alert"]').textContent).toContain(
      'the store refused a write',
    )
    expect(document.activeElement, 'after it failed').toBe(button)
    await press(button)
    expect(write, 'and it can be pressed again').toHaveBeenCalledTimes(2)
  })
})

describe('the focus on Accept, when a library update ends', () => {
  const row = (libraryRevision: number) => (
    <MemoryRouter>
      <AlignSuggestionRow
        suggestion={suggestion(1)}
        state="open"
        expanded
        libraryRevision={libraryRevision}
        onToggle={() => {}}
        onChanged={() => {}}
      />
    </MemoryRouter>
  )

  it('stays there while its answer is checked, and no press goes through', async () => {
    vi.mocked(copyPage).mockReturnValue('data:,')
    vi.mocked(align.alignSuggestionDetail).mockResolvedValueOnce(detail())
    vi.mocked(align.acceptAlignSuggestion)
      .mockReset()
      .mockResolvedValue({ sequence: 1 })
    const host = mount(row(0))
    await flush()
    const accept = found<HTMLButtonElement>(host, 'button.accept')
    accept.focus()

    const again = deferred<align.AlignDetail>()
    vi.mocked(align.alignSuggestionDetail).mockReturnValueOnce(again.promise)
    await flush(() => rerender(row(1)))
    // Two frames: a browser moves the focus as it draws, not as the DOM changes.
    await new Promise((r) =>
      requestAnimationFrame(() => requestAnimationFrame(r)),
    )
    expect(document.activeElement, 'while it is checked').toBe(accept)
    expect(holdOf(accept)).toBe('held')
    await act(() => userEvent.keyboard('{Enter}'))
    await act(() => userEvent.keyboard(' '))
    await flush(() => accept.click())
    expect(align.acceptAlignSuggestion).not.toHaveBeenCalled()

    await flush(() => again.resolve(detail()))
    expect(document.activeElement, 'once it is checked').toBe(accept)
    expect(holdOf(accept)).toBe('free')
    await act(() => userEvent.keyboard('{Enter}'))
    expect(align.acceptAlignSuggestion).toHaveBeenCalledTimes(1)
  })
})
