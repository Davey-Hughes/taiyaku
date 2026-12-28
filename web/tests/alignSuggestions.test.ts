import { afterEach, describe, expect, it, vi } from 'vitest'
import * as align from '../src/alignSuggestions'
import type { ProposalState } from '../src/curation'

const side = (
  series: string,
  volume: number | null,
  volume_end: number | null = null,
): align.AlignSide => ({
  sha256: series.toLowerCase().padEnd(64, '0'),
  slug: `${series.toLowerCase()}-v${volume}`,
  series,
  volume,
  volume_end,
  key: 'en',
  kind: null,
  path: `/srv/manga/${series}/v${volume}.cbz`,
  pages: 200,
  slots: 204,
})

const pair = (
  a: align.AlignSide,
  b: align.AlignSide,
): align.AlignSuggestion => ({
  id: 12,
  v: 0.7,
  long_paired: 140,
  a,
  b,
  decided_at: null,
  in_effect: false,
})

describe('the addresses of the align suggestions', () => {
  afterEach(() => vi.unstubAllGlobals())

  /** What `call` asked the server for, as its method and address. */
  async function asked(call: () => Promise<unknown>): Promise<string> {
    const fetched = vi.fn<typeof fetch>(async () => Response.json({}))
    vi.stubGlobal('fetch', fetched)
    await call()
    expect(fetched).toHaveBeenCalledTimes(1)
    const [address, init] = fetched.mock.calls[0]
    return `${init?.method ?? 'GET'} ${address}`
  }

  it.each<ProposalState>(['open', 'accepted', 'dismissed'])(
    'ask for the %s list by its state',
    async (state) => {
      expect(await asked(() => align.listAlignSuggestions(state))).toBe(
        `GET /api/library/align-suggestions?state=${state}`,
      )
    },
  )

  it.each<[string, () => Promise<unknown>, string]>([
    ['the evidence', () => align.alignSuggestionDetail(12), 'GET suggestion'],
    ['Accept', () => align.acceptAlignSuggestion(12), 'POST accept'],
    ['Undo accept', () => align.unacceptAlignSuggestion(12), 'DELETE accept'],
    ['Dismiss', () => align.dismissAlignSuggestion(12), 'POST dismiss'],
    ['Reopen', () => align.reopenAlignSuggestion(12), 'DELETE dismiss'],
  ])('ask for %s under its own match', async (_, call, expected) => {
    const [method, last] = expected.split(' ')
    expect(await asked(call)).toBe(`${method} /api/library/matches/12/${last}`)
  })
})

describe('sideTitle', () => {
  it.each([
    ['a volume', side('Oshinoko', 3), 'Oshinoko v03'],
    ['no volume', side('Oshinoko', null), 'Oshinoko'],
  ])('names %s as the series screens do', (_, one, title) => {
    expect(align.sideTitle(one)).toBe(title)
  })

  it('names both ends of a range', () => {
    expect(align.sideTitle(side('Oshinoko', 1, 3))).toMatch(
      /^Oshinoko v01.*03$/,
    )
  })
})

describe('the title an accept is kept under', () => {
  const [a, b] = [side('Kaguya', 1), side('Love', 2)]
  const move = (path: string): align.AlignMove => ({
    path,
    before: { series: null, work: 'before', edition: 'en' },
    after: { series: null, work: a.slug, edition: 'en' },
  })

  it('is the volume of the pair that moves, whatever moves before it', () => {
    const titled = (...paths: string[]) =>
      align.acceptedTitle(pair(a, b), { moves: paths.map(move), reason: null })
    expect(titled(b.path)).toBe('Love v02')
    expect(titled(a.path)).toBe('Kaguya v01')
    expect(titled('/srv/extra.cbz', b.path)).toBe('Love v02')
  })

  it('is one title for an undo where the pair shares it, else both', () => {
    expect(align.undoneTitle(pair(a, a))).toBe('Kaguya v01')
    expect(align.undoneTitle(pair(a, b))).toBe('Kaguya v01 ⇄ Love v02')
  })
})

describe('placedIn', () => {
  const both = pair(side('Kaguya', 1), side('Love', 1))

  it.each([
    ['one of the pair by its title', both.a.slug, 'Kaguya', 1, 'Kaguya v01'],
    ['any other by its series and volume', 'new', 'Kaguya', 2, 'Kaguya v02'],
    ['one in no series by its slug', 'loose-v2', null, 2, 'loose-v2'],
  ])('names %s', (_, work, series, volume, title) => {
    expect(align.placedIn(both, { series, work, edition: 'en', volume })).toBe(
      title,
    )
  })

  it('names both ends of a range', () => {
    const omnibus = { series: 'Kaguya', work: 'new', edition: 'en' }
    expect(align.placedIn(both, { ...omnibus, volume: 4, volume_end: 6 })).toBe(
      align.sideTitle(side('Kaguya', 4, 6)),
    )
  })
})

describe('strandedSentence', () => {
  const left = (stranded?: align.AlignPreview['stranded']) =>
    align.strandedSentence({ moves: [], reason: null, stranded })

  it('says nothing where no volume is left without a file', () => {
    expect(left()).toBeUndefined()
    expect(left([])).toBeUndefined()
  })

  it('names each volume left without one', () => {
    const [love, range] = [side('Love', 2), side('Kaguya', 4, 6)]
    expect(left([love])).toBe(
      'After this, places or notes saved in Love v02 open nothing. Undo accept usually brings them back.',
    )
    expect(left([love, range])).toContain(
      `saved in Love v02 and ${align.sideTitle(range)} open nothing`,
    )
  })
})

describe('previewSentence', () => {
  const [a, b] = [side('Kaguya', 1), side('Love', 2)]
  const moved = (path: string): align.AlignMove => ({
    path,
    before: { series: b.series, work: b.slug, edition: 'en' },
    after: { series: a.series, work: a.slug, edition: 'en' },
  })
  const say = (moves: string[], reason: string | null = null) =>
    align.previewSentence(pair(a, b), { moves: moves.map(moved), reason })

  it('says nothing would change, with the reason where one is known', () => {
    expect(say([])).toBe('Accepting would change nothing.')
    expect(say([], 'a Split keeps these files apart')).toBe(
      'Accepting would change nothing: a Split keeps these files apart.',
    )
  })

  it('says the files would not stay, and not that nothing would change', () => {
    const preview = { moves: [], reason: 'not shown', moves_again: true }
    expect(align.previewSentence(pair(a, b), preview)).toBe(
      'Accepting would make library updates keep moving these files.',
    )
  })

  it('names the file of the pair by its new volume and counts those that follow', () => {
    const makes = 'Accepting makes Love v02 the en edition of Kaguya v01'
    expect(say([b.path])).toBe(`${makes}.`)
    expect(say([b.path, '/x/1'])).toBe(`${makes}, and 1 more file moves.`)
    expect(say([b.path, '/x/1', '/x/2'])).toBe(
      `${makes}, and 2 more files move.`,
    )
    expect(say(['/x/1', '/x/2'])).toBe('Accepting moves 2 files.')
  })
})
