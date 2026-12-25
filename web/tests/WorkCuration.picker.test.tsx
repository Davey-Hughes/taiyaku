import { act } from 'react'
import { MemoryRouter, Route, Routes } from 'react-router'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { forgetBack } from '../src/back'
import { workCurationRead } from '../src/pageReads'
import { type PreparedReads, seedReads } from '../src/reads'
import { DocumentReads } from '../src/usePage'
import {
  type ChapterLine,
  filterTargetVolumes,
  type TargetVolume,
  type WorkCuration as WorkCurationData,
} from '../src/workCuration'
import { WorkCuration } from '../src/WorkCuration.tsx'
import { flush } from './support/async'
import { mount } from './support/mount'

// The real filter, counted: the page's chapter rows share one query, and only
// the row whose picker is open has a list to filter by it.
vi.mock('../src/workCuration', async (importOriginal) => {
  const real = await importOriginal<typeof import('../src/workCuration')>()
  return { ...real, filterTargetVolumes: vi.fn(real.filterTargetVolumes) }
})

const sha = (letter: string) => letter.repeat(64)

const chapter = (
  letter: string,
  label: string,
  over: Partial<ChapterLine> = {},
): ChapterLine => ({
  sha256: sha(letter),
  path: `/srv/raw/${label}.cbz`,
  chapter_label: label,
  pages: 20,
  start_page: 0,
  height: 1400,
  picked: false,
  shown_by: null,
  placement: null,
  can_split: false,
  split_pair_id: null,
  can_undo_hand: false,
  hand_sha256: null,
  spares: [],
  ...over,
})

const target = (
  series_label: string,
  volume: number,
  title: string,
  slug: string,
  same_series: boolean,
): TargetVolume => ({
  series: `${series_label.toLowerCase()}-sort`,
  series_label,
  volume,
  title,
  slug,
  same_series,
})

const work = (
  slug: string,
  chapters: ChapterLine[],
  target_volumes: TargetVolume[],
): WorkCurationData => ({
  slug,
  title: 'Frieren',
  volume: 1,
  volume_end: null,
  chapter_entry: false,
  between_volume: null,
  between_side: null,
  between_order: null,
  between_extra: false,
  between_end: null,
  series: { id: 3, title: 'Frieren' },
  editions: [
    {
      key: 'raw',
      label: 'raw',
      is_chapter_edition: true,
      matched: null,
      set: null,
      automatic: null,
      chapters,
    },
  ],
  kept_apart: [],
  target_volumes,
})

function mountWork(data: WorkCurationData): HTMLElement {
  const read = workCurationRead(data.slug)
  const reads: PreparedReads = new Map([
    [read.address, { answer: data, stale: false, failure: undefined }],
  ])
  seedReads(reads, [read])
  return mount(
    <MemoryRouter initialEntries={[`/works/${data.slug}`]}>
      <DocumentReads value={reads}>
        <Routes>
          <Route path="/works/:slug" element={<WorkCuration />} />
        </Routes>
      </DocumentReads>
    </MemoryRouter>,
  )
}

function type(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(
    HTMLInputElement.prototype,
    'value',
  )?.set
  setter?.call(input, value)
  input.dispatchEvent(new Event('input', { bubbles: true }))
}

const options = (host: ParentNode) =>
  [...host.querySelectorAll('[role="option"]')].map((el) => el.textContent)

const rows = (host: ParentNode) => [
  ...host.querySelectorAll<HTMLElement>('li.chapter-row'),
]

afterEach(() => {
  vi.unstubAllGlobals()
  vi.mocked(filterTargetVolumes).mockClear()
  window.history.replaceState(null, '')
  forgetBack()
})

describe('WorkCuration target picker', () => {
  it('reads and filters the target volumes once for a key typed or pressed, however many chapters the page lists', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => new Response(null, { status: 404 })),
    )
    const targets = [
      target('Spin-off', 2, 'Side Quest', 'spinoff-v02', false),
      target('Frieren', 1, 'Journey Starts', 'frieren-v01', true),
      target('Frieren', 3, 'Northern Plateau', 'frieren-v03', true),
    ]
    // Reads of the last target: a row asking only whether there is one stops
    // at the first, so each read is a row that went through the whole list.
    const last = targets[2]
    const readLast = vi.fn(() => last)
    Object.defineProperty(targets, 2, { get: readLast, enumerable: true })
    const host = mountWork(
      work(
        'frieren-chapters',
        ['a', 'b', 'c', 'd', 'e'].map((letter, i) =>
          chapter(letter, `Chapter ${i + 1}`),
        ),
        targets,
      ),
    )
    expect(rows(host)).toHaveLength(5)
    const put = rows(host)[2].querySelector<HTMLButtonElement>(
      'button[name="put-in-volume"]',
    )
    await flush(() => put?.click())
    const combobox = host.querySelector<HTMLInputElement>(
      '.placement-picker input[role="combobox"]',
    )
    if (combobox === null) throw new Error('no picker opened')
    // One picker, in the row asked, listing every target: its own series'
    // first, then the others'.
    expect(host.querySelectorAll('.placement-picker')).toHaveLength(1)
    expect(rows(host)[2].contains(combobox)).toBe(true)
    expect(options(host)).toEqual([
      'v01 — Journey Starts',
      'v03 — Northern Plateau',
      'Spin-off · v02 — Side Quest',
    ])

    const filter = vi.mocked(filterTargetVolumes)
    filter.mockClear()
    readLast.mockClear()
    await act(async () => {
      type(combobox, 'o')
    })
    expect(filter).toHaveBeenCalledTimes(1)
    expect(readLast).toHaveBeenCalledTimes(1)
    expect(options(host)).toEqual([
      'v01 — Journey Starts',
      'v03 — Northern Plateau',
      'Spin-off · v02 — Side Quest',
    ])

    filter.mockClear()
    readLast.mockClear()
    await act(async () => {
      type(combobox, 'north')
    })
    expect(filter).toHaveBeenCalledTimes(1)
    expect(readLast).toHaveBeenCalledTimes(1)
    expect(options(host)).toEqual(['v03 — Northern Plateau'])

    filter.mockClear()
    readLast.mockClear()
    await act(async () => {
      combobox.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'ArrowDown',
          bubbles: true,
          cancelable: true,
        }),
      )
    })
    expect(filter).toHaveBeenCalledTimes(1)
    expect(readLast).toHaveBeenCalledTimes(1)
    expect(
      document.getElementById(
        combobox.getAttribute('aria-activedescendant') ?? '',
      )?.textContent,
    ).toBe('v03 — Northern Plateau')
    // Every row still offers its own picker while one is open.
    expect(host.querySelectorAll('button[name="put-in-volume"]')).toHaveLength(
      5,
    )
  })

  it('offers no picker to a chapter placed by hand in the only volume there is, and one to its neighbour', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => new Response(null, { status: 404 })),
    )
    const host = mountWork(
      work(
        'frieren-v01',
        [
          chapter('a', 'Chapter 1', {
            placement: { kind: 'hand', series: 'frieren-sort', volume: 1 },
          }),
          chapter('b', 'Chapter 2'),
        ],
        [target('Frieren', 1, 'Journey Starts', 'frieren-v01', true)],
      ),
    )
    const [byHand, free] = rows(host)
    expect(byHand.querySelector('button[name="put-in-volume"]')).toBeNull()
    const put = free.querySelector<HTMLButtonElement>(
      'button[name="put-in-volume"]',
    )
    await flush(() => put?.click())
    expect(options(host)).toEqual(['v01 — Journey Starts'])
  })

  it('leaves its own volume out of the list for a chapter placed by hand', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => new Response(null, { status: 404 })),
    )
    const host = mountWork(
      work(
        'frieren-v01',
        [
          chapter('a', 'Chapter 1', {
            placement: { kind: 'hand', series: 'frieren-sort', volume: 1 },
          }),
          chapter('b', 'Chapter 2'),
        ],
        [
          target('Frieren', 1, 'Journey Starts', 'frieren-v01', true),
          target('Frieren', 3, 'Northern Plateau', 'frieren-v03', true),
        ],
      ),
    )
    const put = rows(host)[0].querySelector<HTMLButtonElement>(
      'button[name="put-in-volume"]',
    )
    await flush(() => put?.click())
    expect(options(host)).toEqual(['v03 — Northern Plateau'])
  })
})
