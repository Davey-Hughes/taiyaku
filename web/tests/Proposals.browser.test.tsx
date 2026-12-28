import { act, type ReactNode, useState } from 'react'
import { describe, expect, it, vi } from 'vitest'
import { commands, page } from 'vitest/browser'
import { thumbUrl } from '../src/api'
import * as curation from '../src/curation'
import '../src/index.css'
import { Proposals } from '../src/Proposals'
import type { Batch } from '../src/scanFeed'
import { ProposalProcessingContext } from '../src/shell'
import { deferred, flush } from './support/async'
import { mount } from './support/mount'
import { coarseRulesOn } from './support/pointer'
import { ASKED_WITHIN } from './support/servedImages'

/**
 * The collapsed inbox row, laid out — which is the one thing about it neither
 * of the other two projects can see.
 *
 * C3 §3 chose a scannable list over a one-at-a-time triage loop for a single
 * reason: with an inbox mostly of one kind, a person should be able to *see*
 * that most of it is the same question and answer it once. That is a claim
 * about what a row shows at a given width, so it is a claim only a layout
 * engine can check — `jsdom` returns zeroes from `getBoundingClientRect`, and
 * every assertion in `Proposals.test.tsx` and `ProposalRow.test.tsx` would
 * pass just as happily on a row ellipsised to ten characters.
 *
 * The paired fixtures use the store's `raise_edition_of` wording. The
 * targetless row exercises the shorter layout. Both widths are here because
 * a defect can sit at exactly one of them.
 *
 * **460 and 1100 are not arbitrary.** In the phone layout the sidebar leaves
 * the flow, and 460 − 2 × 16 gives `main` 428px. At 1100px `.library` is still
 * the fixed 14rem sidebar plus `main`'s 1.5rem padding, so the list is 828px
 * there — either side of the 32rem container query that reflows the row.
 * The `@container inbox` comment in `styles/admin.css` says why it is 32rem.
 *
 * CI does not run this project (see `vite.config.ts`: no Chromium), so
 * nothing here is a gate. It is the measurement, kept runnable, so the next
 * person to change this row can re-take it instead of re-inventing it.
 */

vi.mock('../src/curation', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/curation')>()),
  listProposals: vi.fn(),
  proposalDetail: vi.fn(),
  resolution: vi.fn(),
  dismissProposal: vi.fn(),
  reopenProposal: vi.fn(),
}))

vi.mock('../src/api', async (importOriginal) => {
  const api = await importOriginal<typeof import('../src/api')>()
  return { ...api, thumbUrl: vi.fn(api.thumbUrl) }
})

const ROWS: curation.ListedProposal[] = [
  {
    id: 1,
    kind: 'edition-of',
    subject_id: 1,
    target_id: 2,
    subject_title: 'Monster - The Perfect Edition - Colored',
    target_title: 'Monster - The Perfect Edition',
    score: 2,
    reason:
      '"Monster - The Perfect Edition - Colored" may be the "Colored" edition of "Monster - The Perfect Edition" — the suffix matches the edition vocabulary; both hold 9 volume(s)',
    state: 'open',
    created_rule_id: null,
  },
  {
    id: 2,
    kind: 'edition-of',
    subject_id: 3,
    target_id: 4,
    subject_title: 'Go-Toubun no Hanayome - Full Color Edition',
    target_title: 'Go-Toubun no Hanayome',
    score: 2,
    reason:
      '"Go-Toubun no Hanayome - Full Color Edition" may be the "Full Color Edition" edition of "Go-Toubun no Hanayome" — the suffix matches the edition vocabulary; both hold 14 volume(s)',
    state: 'open',
    created_rule_id: null,
  },
  {
    // **The long one, and it is here to be cut.** Every other fixture fits
    // the column at 1100px, so nothing else in this file can tell "the title
    // is ellipsised inside its track" apart from "the track grew to fit it
    // and the list is now wider than `main`" — which is the failure
    // `minmax(0, 1fr)` and `min-width: 0` exist to prevent. Its shape is the
    // mockup's own second row plus an edition suffix.
    id: 3,
    kind: 'edition-of',
    subject_id: 5,
    target_id: 6,
    subject_title:
      'Kobayashi-san Chi no Meidoragon - Kanna no Nichijo - Full Color Edition',
    target_title: 'Kobayashi-san Chi no Meidoragon - Kanna no Nichijo',
    score: 2,
    reason:
      '"Kobayashi-san Chi no Meidoragon - Kanna no Nichijo - Full Color Edition" may be the "Full Color Edition" edition of "Kobayashi-san Chi no Meidoragon - Kanna no Nichijo" — the suffix matches the edition vocabulary; both hold 11 volume(s)',
    state: 'open',
    created_rule_id: null,
  },
  {
    id: 4,
    kind: 'align',
    subject_id: 7,
    target_id: null,
    subject_title: 'Kaguya-sama - Alt Translated',
    target_title: null,
    score: 3,
    reason: 'alignment needs review',
    state: 'open',
    created_rule_id: null,
  },
]

const ORDINARY_DETAIL: curation.Detail = {
  proposal: ROWS[0],
  subject: {
    series_id: 1,
    title: ROWS[0].subject_title,
    directories: ['/books/Monster - The Perfect Edition - Colored'],
    volume_count: 9,
    volumes: [1, 2, 3, 4, 5, 6, 7, 8, 9],
    root_name: 'Books',
    first_volume: {
      work_slug: 'colored-v01',
      edition_key: 'colored',
      page_count: 192,
      formats: ['cbz'],
      interior: [19, 96],
    },
  },
  target: {
    series_id: 2,
    title: 'Monster - The Perfect Edition',
    directories: ['/books/Monster - The Perfect Edition'],
    volume_count: 9,
    volumes: [1, 2, 3, 4, 5, 6, 7, 8, 9],
    root_name: 'Books',
    first_volume: {
      work_slug: 'mono-v01',
      edition_key: 'raw',
      page_count: 190,
      formats: ['cbz'],
      interior: [19, 95],
    },
  },
  reasons: [
    {
      sign: '+',
      text: 'the suffix "Colored" matches the edition word "Colored"',
    },
    { sign: '+', text: 'both hold 9 volume(s)' },
  ],
  rule: {
    root_id: 1,
    kind: 'prefix',
    pattern: 'Monster - The Perfect Edition - Colored/',
    match_on: 'path',
    set_series: 'Monster - The Perfect Edition',
    set_edition_key: 'colored',
    set_kind: 'official',
    set_language: null,
    note: 'accepted from proposal 1: "Monster - The Perfect Edition - Colored" is "Monster - The Perfect Edition"',
  },
}

// One six-page CBZ on each side, as in the Task 6 Go-Toubun comparison.
const goToubun = ROWS[1]
const goToubunSide = (
  seriesId: number,
  title: string,
  work: string,
): curation.Side => ({
  series_id: seriesId,
  title,
  directories: [`/tmp/opencode/taiyaku-proposals.sample/library/${title}`],
  volume_count: 1,
  volumes: [1],
  root_name: 'library',
  first_volume: {
    work_slug: work,
    edition_key: 'raw',
    page_count: 6,
    formats: ['zip'],
    interior: [1, 3],
  },
})
const LIVE_DETAIL: curation.Detail = {
  proposal: {
    ...goToubun,
    reason: goToubun.reason.replace('14 volume(s)', '1 volume(s)'),
  },
  subject: goToubunSide(
    3,
    goToubun.subject_title,
    'go-toubun-no-hanayome-full-color-edition-v01',
  ),
  target: goToubunSide(4, 'Go-Toubun no Hanayome', 'go-toubun-no-hanayome-v01'),
  reasons: [
    {
      sign: '+',
      text: 'the suffix "Full Color Edition" matches the edition word "Color"',
    },
    { sign: '+', text: 'both hold 1 volume(s)' },
  ],
  rule: {
    root_id: 1,
    kind: 'prefix',
    pattern: 'Go-Toubun no Hanayome - Full Color Edition/',
    match_on: 'path',
    set_series: 'Go-Toubun no Hanayome',
    set_edition_key: 'full-color-edition',
    set_kind: 'official',
    set_language: null,
    note: 'accepted from proposal 2: "Go-Toubun no Hanayome - Full Color Edition" is "Go-Toubun no Hanayome"',
  },
}

/** The inbox at one window width, inside the sidebar-plus-main shell it lives in. */
async function inboxAt(
  width: number,
  height = 640,
  proposals = ROWS,
  content: ReactNode = <Proposals />,
): Promise<HTMLElement> {
  await page.viewport(width, height)
  vi.mocked(curation.listProposals).mockResolvedValue({
    proposals,
    counts: { 'edition-of': 29, 'same-series': 2, align: 1 },
  })
  let host: HTMLElement | undefined
  await act(async () => {
    host = mount(
      <div className="library" style={{ height: `${height}px` }}>
        <div className="sidebar-column" />
        <main>{content}</main>
      </div>,
    )
    await Promise.resolve()
    await Promise.resolve()
  })
  // A track sized by its text measures narrower before the web fonts arrive,
  // so every measurement in this file is taken once they have.
  await document.fonts.ready
  if (!host) throw new Error('nothing mounted')
  return host
}

const rows = (host: HTMLElement) => [...host.querySelectorAll('li')]

function element<T extends Element>(parent: Element, selector: string): T {
  const found = parent.querySelector<T>(selector)
  if (!found) throw new Error(`no ${selector} in the proposal`)
  return found
}

const boxOf = (row: Element, selector: string): number =>
  row.querySelector(selector)?.getBoundingClientRect().width ?? 0

/** How much of an element's text the box actually shows. */
const cut = (row: Element, selector: string): boolean => {
  const el = row.querySelector(selector)
  if (!el) throw new Error(`no ${selector} in this row`)
  return el.scrollWidth > Math.ceil(el.getBoundingClientRect().width)
}

/**
 * A title too long for its column is *ellipsised inside it*, not laid out at
 * its natural width with the list grown around it.
 *
 * Both halves, because either alone passes on the broken layout: a box that
 * grew to fit its text is not `cut` (nothing overflows it), and a box that is
 * cut could still be sitting wider than the column it is supposed to be in.
 */
function ellipsisedInsideItsColumn(row: Element, selector: string) {
  expect(cut(row, selector)).toBe(true)
  expect(boxOf(row, selector)).toBeLessThanOrEqual(boxOf(row, '.what'))
}

describe('the collapsed inbox row, in a browser', () => {
  it('gives each row its two titles at 1100px, uncut', async () => {
    const host = await inboxAt(1100)
    const listed = rows(host)
    expect(listed).toHaveLength(4)

    const first = listed[0]
    if (!first) throw new Error('no first row')
    expect(boxOf(first, '.what')).toBeGreaterThan(400)
    expect(cut(first, '.subject')).toBe(false)
    expect(cut(first, '.arrow')).toBe(false)
    expect(first.querySelector('.subject')?.textContent).toBe(
      'Monster - The Perfect Edition - Colored',
    )
    expect(first.querySelector('.arrow')?.textContent).toBe(
      '↳ an edition of Monster - The Perfect Edition',
    )

    // The two `edition-of` rows are the pair C3 §3 is about: same kind, same
    // strength, same shape of sentence. What tells them apart is the titles,
    // and at this width both are readable in full.
    const second = listed[1]
    if (!second) throw new Error('no second row')
    expect(cut(second, '.subject')).toBe(false)
    expect(second.querySelector('.subject')?.textContent).toBe(
      'Go-Toubun no Hanayome - Full Color Edition',
    )

    // And a title past the column's width is cut to fit rather than widening
    // the list under it.
    const long = listed[2]
    if (!long) throw new Error('no long-titled row')
    ellipsisedInsideItsColumn(long, '.subject')
    expect(
      host.querySelector('.proposal-list')?.scrollWidth ?? 0,
    ).toBeLessThanOrEqual(host.querySelector('main')?.clientWidth ?? 0)
  })

  it('stands the strength pill level with Dismiss at 1100px', async () => {
    const host = await inboxAt(1100)
    const middle = (el: Element) => {
      const { top, bottom } = el.getBoundingClientRect()
      return (top + bottom) / 2
    }
    for (const row of rows(host)) {
      expect(
        Math.abs(
          middle(element(row, '.score')) - middle(element(row, '.dismiss')),
        ),
      ).toBeLessThanOrEqual(1)
    }
  })

  it.each(['fine', 'coarse'])(
    'centres each checkbox on its words and shows a hand over both (%s pointer)',
    async (pointer) => {
      const restorePointer = pointer === 'coarse' ? coarseRulesOn() : undefined
      try {
        const host = await inboxAt(1100)
        const labels = [...host.querySelectorAll('.checks label')]
        expect(labels.map((label) => label.textContent)).toEqual([
          'Show weak proposals',
          'Show larger pages',
        ])
        for (const label of labels) {
          const box = element(label, 'input')
          const words = document.createRange()
          words.selectNodeContents(label.lastChild ?? label)
          const line = words.getBoundingClientRect()
          const { top, bottom } = box.getBoundingClientRect()
          // The capitals' middle is a pixel and a half under their line's.
          const below = (top + bottom) / 2 - (line.top + line.bottom) / 2
          expect(Math.abs(below - 1.5)).toBeLessThanOrEqual(0.5)
          expect(getComputedStyle(label).cursor).toBe('pointer')
          expect(getComputedStyle(box).cursor).toBe('pointer')
        }
      } finally {
        restorePointer?.()
      }
    },
  )

  it('reflows at 460px rather than cutting the title to ten characters', async () => {
    const host = await inboxAt(460)
    const first = rows(host)[0]
    if (!first) throw new Error('no first row')

    // **The container query gives the titles the whole row**, and the subject
    // and its target both fit.
    expect(boxOf(first, '.what')).toBeGreaterThan(300)
    expect(cut(first, '.subject')).toBe(false)
    expect(cut(first, '.arrow')).toBe(false)
    expect(first.querySelector('.subject')?.textContent).toBe(
      'Monster - The Perfect Edition - Colored',
    )
    expect(first.querySelector('.arrow')?.textContent).toBe(
      '↳ an edition of Monster - The Perfect Edition',
    )

    // The reflow is a *reflow*: the kind and the strength pill keep the first
    // line, so the two countable fields still read straight down the list.
    const kindBox = first.querySelector('.kind')?.getBoundingClientRect()
    const whatBox = first.querySelector('.what')?.getBoundingClientRect()
    if (!kindBox || !whatBox) throw new Error('the row is missing a column')
    expect(whatBox.top).toBeGreaterThan(kindBox.top)

    // A title the reflowed row still cannot hold is cut inside it, both
    // lines, rather than pushing the list wider than `main`.
    const long = rows(host)[2]
    if (!long) throw new Error('no long-titled row')
    ellipsisedInsideItsColumn(long, '.subject')
    ellipsisedInsideItsColumn(long, '.arrow')
    expect(
      host.querySelector('.proposal-list')?.scrollWidth ?? 0,
    ).toBeLessThanOrEqual(host.querySelector('main')?.clientWidth ?? 0)
  })

  it('leaves the arrow line off a proposal that names one series', async () => {
    // A row that drew it anyway reads `↳ related to null`,
    // and jsdom cannot tell that from a row one line shorter.
    const host = await inboxAt(460)
    const targetless = rows(host)[3]
    if (!targetless) throw new Error('no targetless row')

    expect(targetless.querySelector('.arrow')).toBeNull()
    expect(targetless.querySelector('.subject')?.textContent).toBe(
      'Kaguya-sama - Alt Translated',
    )
    const withTarget = rows(host)[0]?.getBoundingClientRect().height ?? 0
    expect(targetless.getBoundingClientRect().height).toBeLessThan(withTarget)
  })

  it.each([
    { width: 390, height: 844, evidence: ORDINARY_DETAIL, pointer: 'fine' },
    { width: 1280, height: 900, evidence: ORDINARY_DETAIL, pointer: 'fine' },
    { width: 390, height: 844, evidence: LIVE_DETAIL, pointer: 'fine' },
    { width: 1280, height: 900, evidence: LIVE_DETAIL, pointer: 'fine' },
    { width: 390, height: 844, evidence: LIVE_DETAIL, pointer: 'coarse' },
  ])(
    'holds the $evidence.target.title comparison steady while loading at $width px ($pointer pointer)',
    async ({ width, height, evidence, pointer }) => {
      const detail = deferred<curation.Detail>()
      const resolution = deferred<curation.Resolution>()
      vi.mocked(curation.proposalDetail).mockReturnValueOnce(detail.promise)
      vi.mocked(curation.resolution)
        .mockReset()
        .mockReturnValueOnce(resolution.promise)
      const run = `proposal-${evidence.proposal.id}-${width}-${pointer}`
      const imageIds = [evidence.subject, evidence.target].flatMap((side) => {
        const volume = side?.first_volume
        if (!volume) throw new Error('fixture must have a volume on both sides')
        return [0, ...volume.interior].map(
          (index) => `${volume.work_slug}-${index}`,
        )
      })
      vi.mocked(thumbUrl).mockImplementation(
        (work, _edition, index) =>
          `/served-image.svg?run=${run}&image=${work}-${index}&width=240&height=90`,
      )
      await commands.serveImages(run, imageIds)
      let restorePointer: (() => void) | undefined
      try {
        if (pointer === 'coarse') restorePointer = coarseRulesOn()
        const listed = ROWS.find((row) => row.id === evidence.proposal.id)
        if (!listed) throw new Error('fixture must have a listing')
        const host = await inboxAt(width, height, [
          { ...listed, reason: evidence.proposal.reason },
          ...ROWS.filter((row) => row.id !== listed.id),
        ])
        const [first, next] = rows(host)
        const header = element<HTMLButtonElement>(first, '.disclosure')
        const top = (el: Element) => el.getBoundingClientRect().top
        const headerTop = top(header)
        const steady = (el: Element, before: number) =>
          expect(Math.abs(top(el) - before)).toBeLessThanOrEqual(1)

        await flush(() => header.click())
        const loading = element(first, '.loading')
        expect(loading.textContent).toBe('Reading the evidence…')
        const nextTop = top(next)
        const placeholderFields = [
          ...first.querySelectorAll('.placeholder-control'),
        ].map(top)
        expect(placeholderFields).toHaveLength(5)
        const placeholderAccept = top(
          element(first, '.evidence-placeholder .accept'),
        )
        const targetSelector = '.side:nth-child(2) .side-title'
        const placeholderTarget = top(element(first, targetSelector))
        steady(header, headerTop)

        await flush(() => detail.resolve(evidence))
        const fields = [
          ...first.querySelectorAll('.rule-fields input, .rule-fields select'),
        ]
        expect(fields).toHaveLength(5)
        const accept = element<HTMLButtonElement>(first, 'button.accept')
        if (pointer === 'coarse') {
          expect(accept.getBoundingClientRect().height).toBeGreaterThanOrEqual(
            44,
          )
        }
        for (const [index, field] of fields.entries()) {
          expect
            .soft(
              Math.abs(top(field) - placeholderFields[index]),
              field.getAttribute('aria-label') ?? '',
            )
            .toBeLessThanOrEqual(1)
        }
        expect
          .soft(Math.abs(top(accept) - placeholderAccept), 'Accept')
          .toBeLessThanOrEqual(1)
        expect
          .soft(
            Math.abs(top(element(first, targetSelector)) - placeholderTarget),
            'target title',
          )
          .toBeLessThanOrEqual(1)
        const images = [...first.querySelectorAll('img')]
        expect(images).toHaveLength(6)
        await vi.waitFor(
          async () => expect(await commands.imagesAsked(run)).toHaveLength(6),
          ASKED_WITHIN,
        )
        expect(images.every((img) => !img.complete)).toBe(true)
        const fieldsTop = fields.map((field) => ({ field, before: top(field) }))
        const acceptTop = top(accept)
        steady(header, headerTop)
        expect
          .soft(Math.abs(top(next) - nextTop), 'after detail')
          .toBeLessThanOrEqual(1)
        expect(accept.disabled).toBe(true)

        await Promise.all(imageIds.map((id) => commands.releaseImage(run, id)))
        await Promise.all(images.map((img) => img.decode()))
        steady(header, headerTop)
        for (const { field, before } of fieldsTop) steady(field, before)
        expect
          .soft(Math.abs(top(next) - nextTop), 'after images')
          .toBeLessThanOrEqual(1)
        expect(accept.disabled).toBe(true)
        const warning = element(first, '.the-fold')
        expect.soft(warning.checkVisibility()).toBe(true)
        expect.soft(warning.textContent).toContain('reader positions')

        await vi.waitFor(() => expect(curation.resolution).toHaveBeenCalled())
        await flush(() =>
          resolution.resolve({
            also_resolves: [],
            collateral: [],
            targets_reached: [],
            entries_matched: evidence.subject.volume_count,
            subject_reached: true,
            works_moved: evidence.subject.volume_count,
          }),
        )
        steady(header, headerTop)
        for (const { field, before } of fieldsTop) steady(field, before)
        steady(accept, acceptTop)
        steady(next, nextTop)
        expect(accept.disabled).toBe(false)
      } finally {
        restorePointer?.()
        vi.mocked(thumbUrl).mockReset()
        await commands.stopServingImages(run)
      }
    },
  )
})

it('keeps the edited comparison steady when a warning report arrives', async () => {
  const warning: Batch = {
    first: 1,
    through: 1,
    outcome: 'updated',
    messages: [
      'The library could not write the hand metadata for this volume.',
    ],
  }
  let showWarning!: () => void
  function Inbox() {
    const [problem, setProblem] = useState<Batch | null>(null)
    showWarning = () => setProblem(warning)
    return (
      <ProposalProcessingContext.Provider
        value={{
          problem,
          recordAcceptance: () => {},
          notice: undefined,
          libraryActivity: [],
          retryThrough: undefined,
          dismissedReport: undefined,
          dismissReport: () => {},
        }}
      >
        <Proposals />
      </ProposalProcessingContext.Provider>
    )
  }

  vi.mocked(curation.proposalDetail).mockResolvedValueOnce({
    ...ORDINARY_DETAIL,
    subject: { ...ORDINARY_DETAIL.subject, first_volume: null },
    target: ORDINARY_DETAIL.target && {
      ...ORDINARY_DETAIL.target,
      first_volume: null,
    },
  })
  vi.mocked(curation.resolution).mockResolvedValue({
    also_resolves: [],
    collateral: [],
    targets_reached: [],
    entries_matched: 9,
    subject_reached: true,
    works_moved: 9,
  })
  const host = await inboxAt(390, 844, [ROWS[0]], <Inbox />)
  const first = element(host, '.proposal-list > li')
  const disclosure = element<HTMLButtonElement>(first, '.disclosure')
  vi.useFakeTimers()
  let pattern: HTMLInputElement
  let accept: HTMLButtonElement
  try {
    await flush(() => disclosure.click())
    pattern = element(first, '.pattern input')
    accept = element(first, '.accept')
    await flush(() => {
      pattern.focus({ preventScroll: true })
      Object.getOwnPropertyDescriptor(
        HTMLInputElement.prototype,
        'value',
      )?.set?.call(pattern, 'Edited prefix/')
      pattern.dispatchEvent(new Event('input', { bubbles: true }))
    })
    await act(async () => vi.advanceTimersByTimeAsync(300))
    expect(accept.disabled).toBe(false)
  } finally {
    vi.useRealTimers()
  }
  const measured = [disclosure, pattern, accept]
  const before = measured.map((el) => el.getBoundingClientRect().top)
  expect(host.querySelector('.proposal-update-problem')).toBeNull()

  await flush(showWarning)
  const report = element(host, '.proposal-update-problem')
  expect(report.textContent).toContain(warning.messages[0])
  expect(measured.map((el) => el.getBoundingClientRect().top)).toEqual(before)
  expect(pattern.value).toBe('Edited prefix/')
  expect(document.activeElement).toBe(pattern)
  const jump = page.getByRole('button', { name: 'View update report' })
  await expect.element(jump).toBeVisible()
  await flush(() =>
    element<HTMLButtonElement>(host, '.proposal-report-jump').click(),
  )
  expect(document.activeElement).toBe(report)
})
