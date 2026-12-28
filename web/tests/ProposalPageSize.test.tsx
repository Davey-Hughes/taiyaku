import { act } from 'react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import * as align from '../src/alignSuggestions'
import * as curation from '../src/curation'
import { Proposals } from '../src/Proposals'
import { PAGE_IMAGE_SIZE_PREF_ID } from '../src/proposalPageSize'
import { land } from './support/async'
import { mount, unmount } from './support/mount'

// The two lists and the two kinds of evidence the page draws, so a test can
// open a row of each. `Proposals.test.tsx` says why every route the screen
// can reach is mocked, not only the ones a test means to call.
vi.mock('../src/curation', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/curation')>()),
  listProposals: vi.fn(),
  proposalDetail: vi.fn(),
  dismissProposal: vi.fn(),
  reopenProposal: vi.fn(),
  resolution: vi.fn(),
  acceptProposal: vi.fn(),
}))
vi.mock('../src/alignSuggestions', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/alignSuggestions')>()),
  listAlignSuggestions: vi.fn(),
  alignSuggestionDetail: vi.fn(),
}))

const STORED_KEY = `taiyaku.prefs.${PAGE_IMAGE_SIZE_PREF_ID}`

const listed: curation.ListedProposal = {
  id: 1,
  kind: 'edition-of',
  subject_id: 10,
  target_id: 20,
  subject_title: 'Go-Toubun no Hanayome - Full Color Edition',
  target_title: 'Go-Toubun no Hanayome',
  score: 2,
  reason: 'suffix "- Full Color Edition" matches the vocabulary',
  state: 'open',
  created_rule_id: null,
}

const side = (
  series_id: number,
  title: string,
  work_slug: string,
  interior: number[],
): curation.Side => ({
  series_id,
  title,
  directories: [`/srv/manga/${title}/`],
  volume_count: 3,
  volumes: [1, 2, 3],
  root_name: 'Manga',
  first_volume: {
    work_slug,
    edition_key: 'en',
    page_count: 190,
    formats: ['zip'],
    interior,
  },
})

const evidence: curation.Detail = {
  proposal: listed,
  subject: side(10, listed.subject_title, 'gotoubun-fc-v01', [21, 96]),
  target: side(20, 'Go-Toubun no Hanayome', 'gotoubun-v01', [19, 88]),
  reasons: [],
  rule: null,
}

const alignSide = (
  sha: string,
  series: string,
  key: string,
): align.AlignSide => ({
  sha256: sha.repeat(32),
  slug: `${key}-v01`,
  series,
  volume: 1,
  volume_end: null,
  key,
  kind: null,
  path: `/srv/manga/${series}/v01.cbz`,
  pages: 200,
  slots: 204,
})

const suggestion: align.AlignSuggestion = {
  id: 7,
  v: 0.8,
  long_paired: 160,
  a: alignSide('a1', 'Kaguya-sama', 'ja'),
  b: alignSide('b2', 'Love Is War', 'en'),
  decided_at: null,
  in_effect: false,
}

const pairDetail: align.AlignDetail = {
  suggestion,
  pages: [
    [0, 0],
    [41, 40],
  ],
  preview: { moves: [], reason: 'the join would change nothing' },
}

/** The inbox's counts carry `alignCount` align suggestions beside one proposal. */
function serve(alignCount: number) {
  vi.mocked(curation.listProposals).mockResolvedValue({
    proposals: [listed],
    counts:
      alignCount === 0
        ? { 'edition-of': 1 }
        : { 'edition-of': 1, align: alignCount },
  })
  vi.mocked(curation.proposalDetail).mockResolvedValue(evidence)
  vi.mocked(align.listAlignSuggestions).mockResolvedValue({
    suggestions: [suggestion],
    counts: { volume: 1 },
  })
  vi.mocked(align.alignSuggestionDetail).mockResolvedValue(pairDetail)
}

async function opened(): Promise<HTMLElement> {
  let host: HTMLElement | undefined
  await act(async () => {
    host = mount(<Proposals />)
  })
  await land()
  if (!host) throw new Error('nothing mounted')
  return host
}

const click = async (el: Element | null) => {
  if (el === null) throw new Error('nothing to click')
  await act(async () => (el as HTMLElement).click())
  await land()
}

/** The page size's checkbox, found by its words: the row holds two. */
const sizeBox = (host: HTMLElement) => {
  const label = [...host.querySelectorAll('.weak-check label')].find(
    (l) => l.textContent === 'Show larger pages',
  )
  const box = label?.querySelector<HTMLInputElement>('input[type="checkbox"]')
  if (box == null) throw new Error('no page size control')
  return box
}

const sources = (host: HTMLElement, selector: string) =>
  [...host.querySelectorAll(selector)].map((img) => img.getAttribute('src'))

/** The proposal's evidence pages, with its row opened. */
async function proposalPages(host: HTMLElement) {
  if (host.querySelector('.proposal-list .proposal-detail') === null) {
    await click(host.querySelector('.proposal-list .disclosure'))
  }
  return sources(host, '.proposal-detail .pages img')
}

/** The align row's paired pages, on the Align tab with its row opened. */
async function pairedPages(host: HTMLElement) {
  const tab = [...host.querySelectorAll('.proposal-tabs button')].find((b) =>
    b.textContent?.startsWith('Align'),
  )
  if (tab?.getAttribute('aria-pressed') !== 'true') await click(tab ?? null)
  if (host.querySelector('.page-pairs') === null) {
    await click(host.querySelector('.align-line'))
  }
  return sources(host, '.page-pairs img')
}

const tilesAt = (edge: number) =>
  new RegExp(`^/api/works/[^/]+/en/pages/\\d+/thumb\\?w=${edge}$`)
const fittedPagesAt = (edge: number) =>
  new RegExp(`^/api/works/[^/]+/en/pages/\\d+\\?w=${edge}$`)
const copyPagesAt = (edge: number) =>
  new RegExp(`^/api/library/copies/[0-9a-f]{64}/pages/\\d+\\?width=${edge}$`)

/** Every source matches `pattern`, and there are `n` of them. */
function allMatch(found: (string | null)[], n: number, pattern: RegExp) {
  expect(found).toHaveLength(n)
  for (const src of found) expect(src).toMatch(pattern)
}

describe("All's line for the Align tab", () => {
  beforeEach(() => vi.clearAllMocks())

  it('says how many align suggestions are open, with no button to open the tab', async () => {
    serve(18)
    const host = await opened()
    const line = host.querySelector('.align-pointer')
    expect(line?.textContent).toBe('18 align suggestions are open.')
    expect(line?.querySelector('button')).toBeNull()
    const named = [...host.querySelectorAll('button')].filter((b) =>
      /Open the Align tab/.test(b.textContent ?? ''),
    )
    expect(named).toEqual([])
  })

  it('is not drawn when no align suggestion is open', async () => {
    serve(0)
    const host = await opened()
    expect(host.querySelector('.align-pointer')).toBeNull()
  })

  it('stands beside the word that weak proposals are hidden, and alone once none is', async () => {
    serve(3)
    vi.mocked(curation.listProposals).mockResolvedValue({
      proposals: [],
      counts: { align: 3 },
    })
    const host = await opened()
    const said = () => host.querySelector('section.empty')?.textContent
    expect(said()).toContain('Show weak proposals')
    expect(host.querySelector('.align-pointer')).not.toBeNull()

    const weak = [...host.querySelectorAll('.weak-check label')].find(
      (l) => l.textContent === 'Show weak proposals',
    )
    await click(weak?.querySelector('input') ?? null)
    expect(said()).toBeUndefined()
    expect(host.querySelector('.align-pointer')).not.toBeNull()
  })
})

describe('the page size on the Proposals page', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    serve(1)
  })

  it('draws the small size by default, for both kinds of page', async () => {
    const host = await opened()
    expect(sizeBox(host).checked).toBe(false)
    expect(
      host.querySelector('.proposals')?.getAttribute('data-page-size'),
    ).toBe('small')
    allMatch(await proposalPages(host), 6, tilesAt(160))
    allMatch(await pairedPages(host), 4, copyPagesAt(600))
  })

  it('asks for both kinds at a larger edge once larger pages are chosen, and back', async () => {
    const host = await opened()
    await proposalPages(host)
    await click(sizeBox(host))
    expect(
      host.querySelector('.proposals')?.getAttribute('data-page-size'),
    ).toBe('large')
    allMatch(await proposalPages(host), 6, fittedPagesAt(512))
    allMatch(await pairedPages(host), 4, copyPagesAt(1200))

    await click(sizeBox(host))
    allMatch(sources(host, '.page-pairs img'), 4, copyPagesAt(600))
  })

  it('keeps the choice in this browser, and reads it back on the next visit', async () => {
    const first = await opened()
    await click(sizeBox(first))
    expect(JSON.parse(localStorage.getItem(STORED_KEY) ?? 'null')).toEqual({
      size: 'large',
    })
    unmount(first)

    const host = await opened()
    expect(sizeBox(host).checked).toBe(true)
    allMatch(await proposalPages(host), 6, fittedPagesAt(512))
    allMatch(await pairedPages(host), 4, copyPagesAt(1200))
  })

  it.each([
    ['a size it does not know', JSON.stringify({ size: 'huge' })],
    ['a bare string', JSON.stringify('large')],
    ['what is not JSON', 'large'],
  ])('falls back to the default for %s', async (_, stored) => {
    localStorage.setItem(STORED_KEY, stored)
    const host = await opened()
    expect(sizeBox(host).checked).toBe(false)
    allMatch(await proposalPages(host), 6, tilesAt(160))
    allMatch(await pairedPages(host), 4, copyPagesAt(600))
  })
})
