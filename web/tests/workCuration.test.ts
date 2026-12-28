import { afterEach, describe, expect, it, vi } from 'vitest'
import {
  bySplit,
  chapterPickedSha,
  compareCopyOrder,
  type EditionCuration,
  fetchWorkCuration,
  filterTargetVolumes,
  type KeptApartItem,
  matchedLabel,
  placementText,
  readerCurationUrl,
  setHow,
  shortName,
  spareHow,
  splitWords,
  type TargetVolume,
  targetVolumeOptionLabel,
  volumeCopyHow,
  volumeTag,
  workLabel,
} from '../src/workCuration'

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json' },
  })

function serve(answer: () => Response) {
  const sent: { url: string; init: RequestInit | undefined }[] = []
  vi.stubGlobal('fetch', (input: RequestInfo | URL, init?: RequestInit) => {
    sent.push({ url: String(input), init })
    return Promise.resolve(answer())
  })
  return sent
}

afterEach(() => {
  vi.unstubAllGlobals()
})

describe('workCuration client and helpers', () => {
  it('fetches /api/library/works/{slug}/curation with URI encoding', async () => {
    const payload = {
      slug: 'frieren v01',
      title: 'Frieren v01',
      volume: 1,
      volume_end: null,
      chapter_entry: false,
      between_volume: 14,
      between_side: 1,
      between_order: 100.5,
      between_extra: true,
      between_end: null,
      series: { id: 3, title: 'Frieren' },
      editions: [],
      kept_apart: [],
      target_volumes: [],
    }
    const sent = serve(() => json(payload))
    await expect(fetchWorkCuration('frieren v01')).resolves.toEqual(payload)
    expect(sent.map(({ url, init }) => [url, init?.method])).toEqual([
      ['/api/library/works/frieren%20v01/curation', undefined],
    ])
  })

  it('carries HTTP status and body when curation fetch is refused or missing', async () => {
    serve(() => new Response('this needs an administrator', { status: 403 }))
    await expect(fetchWorkCuration('frieren-v01')).rejects.toThrow(
      '/api/library/works/frieren-v01/curation: 403 this needs an administrator',
    )

    serve(() => new Response('no work `missing`', { status: 404 }))
    await expect(fetchWorkCuration('missing')).rejects.toThrow(
      '/api/library/works/missing/curation: 404 no work `missing`',
    )
  })

  it('formats chapter placement provenance without claiming name placement for null', () => {
    expect(placementText(null)).toBeNull()
    expect(placementText(undefined)).toBeNull()
    expect(placementText({ kind: 'pages', pair_id: 42, c: 0.954 })).toBe(
      'Placed by its pages · 0.95',
    )
    expect(placementText({ kind: 'copy_anchor', pair_id: 43, c: 0.941 })).toBe(
      'Placed by its pages · 0.94',
    )
    expect(placementText({ kind: 'hand', series: 'Frieren', volume: 1 })).toBe(
      'Placed by hand',
    )
    expect(placementText({ kind: 'name' })).toBe('Found by its name')
  })

  it('formats volume copy and volume-spare chapter provenance', () => {
    expect(
      volumeCopyHow({
        how: 'name',
        pair: null,
        placed: null,
        placement: null,
      }),
    ).toBe('Found by its name')
    expect(
      volumeCopyHow({
        how: 'bytes',
        pair: null,
        placed: null,
        placement: null,
      }),
    ).toBe('Same bytes as the shown copy')
    expect(
      volumeCopyHow({
        how: 'content',
        pair: null,
        placed: null,
        placement: null,
      }),
    ).toBe('Came in with its set')
    expect(
      volumeCopyHow({
        how: 'content',
        pair: { id: 9, score: 0.961, accepted: false },
        placed: null,
        placement: null,
      }),
    ).toBe('Matched by content · 0.96')
    expect(
      volumeCopyHow({
        how: 'name',
        pair: null,
        placed: { id: 10, c: 0.923 },
        placement: { kind: 'pages', pair_id: 10, c: 0.923 },
      }),
    ).toBe('Placed by its pages · 0.92')
    expect(
      volumeCopyHow({
        how: 'name',
        pair: null,
        placed: null,
        placement: { kind: 'hand', series: 'Frieren', volume: 1 },
      }),
    ).toBe('Placed by hand')
    expect(
      volumeCopyHow({
        how: 'bytes',
        pair: null,
        placed: { id: 10, c: 0.923 },
        placement: { kind: 'pages', pair_id: 10, c: 0.923 },
      }),
    ).toBe('Same bytes as the shown copy')
  })

  it('formats copy-set provenance including bytes', () => {
    expect(setHow({ how: 'name', pair: null })).toBe('Found by its name')
    expect(setHow({ how: 'bytes', pair: null })).toBe(
      'Same bytes as the shown copy',
    )
    expect(setHow({ how: 'content', pair: null })).toBe('Came in with its set')
    expect(
      setHow({
        how: 'content',
        pair: { id: 5, score: 0.934, accepted: false },
      }),
    ).toBe('Matched by content · 0.93')
  })

  it('labels a content match, saying where an admin accepted it, on every copy row', () => {
    expect(matchedLabel({ id: 5, score: 0.738, accepted: false })).toBe(
      'Matched by content · 0.74',
    )
    expect(matchedLabel({ id: 5, score: 0.738, accepted: true })).toBe(
      'Matched by content · 0.74 · accepted',
    )
    const accepted = { id: 5, score: 0.738, accepted: true }
    expect([
      setHow({ how: 'content', pair: accepted }),
      spareHow({ how: 'content', pair: accepted, placed: null }),
      volumeCopyHow({
        how: 'content',
        pair: accepted,
        placed: null,
        placement: null,
      }),
    ]).toEqual([
      'Matched by content · 0.74 · accepted',
      'Matched by content · 0.74 · accepted',
      'Matched by content · 0.74 · accepted',
    ])
  })

  it('resolves the picked digest for a chapter copy group', () => {
    expect(
      chapterPickedSha({
        sha256: 'shown',
        picked: false,
        spares: [{ sha256: 'spare1', picked: false }],
      }),
    ).toBeUndefined()
    expect(
      chapterPickedSha({
        sha256: 'shown',
        picked: true,
        spares: [{ sha256: 'spare1', picked: false }],
      }),
    ).toBe('shown')
    expect(
      chapterPickedSha({
        sha256: 'shown',
        picked: false,
        spares: [
          { sha256: 'spare1', picked: false },
          { sha256: 'spare2', picked: true },
        ],
      }),
    ).toBe('spare2')
  })

  it('keeps volume and chapter kept_apart splits distinct even with matching split ids', () => {
    const kept: KeptApartItem[] = [
      {
        kind: 'volume',
        id: 1,
        split: 1,
        series: 'Frieren',
        volume: 2,
        volume_end: null,
        slug: 'frieren-v02',
      },
      {
        kind: 'chapter',
        id: 1,
        split: 1,
        chapter_sha256: 'a'.repeat(64),
        chapter_path: '/manga/Frieren/c001.cbz',
        series: 'Frieren',
        volume: null,
        volume_end: null,
        slug: 'frieren-chapters',
        is_volume_side: true,
      },
    ]
    const groups = bySplit(kept)
    expect(groups).toHaveLength(2)
    expect(groups[0]).toMatchObject({ kind: 'volume', split: 1, pairs: [1] })
    expect(groups[1]).toMatchObject({ kind: 'chapter', split: 1, pairs: [1] })
  })

  it('formats volume tags, work labels, and short names', () => {
    expect(volumeTag(1)).toBe('v01')
    expect(volumeTag(5.5)).toBe('v05.5')
    expect(volumeTag(1, 3)).toBe('v01–03')

    expect(
      workLabel({
        chapter_entry: true,
        volume: null,
        volume_end: null,
        title: 'Frieren Chapters',
      }),
    ).toBe('Chapters')
    expect(
      workLabel({
        chapter_entry: false,
        volume: 1,
        volume_end: null,
        title: 'Frieren v01',
      }),
    ).toBe('Volume 1')
    expect(
      workLabel({
        chapter_entry: false,
        volume: 1,
        volume_end: 3,
        title: 'Frieren v01-03',
      }),
    ).toBe('Volumes 1–3')
    expect(
      workLabel({
        chapter_entry: false,
        volume: null,
        volume_end: null,
        title: 'Autumn Lamp',
      }),
    ).toBe('Autumn Lamp')

    expect(
      shortName('/srv/manga/a/v01.cbz', [
        '/srv/manga/a/v01.cbz',
        '/srv/manga/b/v01.cbz',
      ]),
    ).toBe('a/v01')
  })

  it('sorts copies deterministically by natural path then digest, independent of selection', () => {
    const items = [
      { path: '/srv/b/ch10.cbz', sha256: 'c', shown: true, picked: true },
      { path: '/srv/b/ch2.cbz', sha256: 'b', shown: false, picked: false },
      { path: '/srv/b/ch2.cbz', sha256: 'a', shown: false, picked: false },
      { path: '/srv/a/ch1.cbz', sha256: 'd', shown: false, picked: false },
    ]
    const first = [...items]
      .sort(compareCopyOrder)
      .map((x) => `${x.path}#${x.sha256}`)
    const reversed = [...items]
      .reverse()
      .map((x, i) => ({ ...x, shown: i === 2, picked: i === 2 }))
      .sort(compareCopyOrder)
      .map((x) => `${x.path}#${x.sha256}`)
    expect(first).toEqual([
      '/srv/a/ch1.cbz#d',
      '/srv/b/ch2.cbz#a',
      '/srv/b/ch2.cbz#b',
      '/srv/b/ch10.cbz#c',
    ])
    expect(reversed).toEqual(first)
  })

  it('builds encoded reader URLs with edition and optional 0-based page', () => {
    expect(readerCurationUrl('frieren v01', 'raw')).toBe(
      '/read/frieren%20v01?edition=raw',
    )
    expect(readerCurationUrl('frieren v01', 'alt&1', 0)).toBe(
      '/read/frieren%20v01?edition=alt%261&page=0',
    )
    expect(readerCurationUrl('bisque ♡', 'en', 24)).toBe(
      '/read/bisque%20%E2%99%A1?edition=en&page=24',
    )
  })

  it('formats chapter spare provenance and single/multi-file/set split copy', () => {
    expect(spareHow({ how: 'bytes', pair: null, placed: null })).toBe(
      'Same bytes as the shown copy',
    )
    expect(
      spareHow({ how: 'name', pair: null, placed: { id: 4, c: 0.916 } }),
    ).toBe('Placed by its pages · 0.92')
    expect(spareHow({ how: 'content', pair: null, placed: null })).toBe(
      'Came in with its set',
    )
    expect(
      spareHow({
        how: 'content',
        pair: { id: 7, score: 0.946, accepted: false },
        placed: null,
      }),
    ).toBe('Matched by content · 0.95')

    const baseEd = (over: Partial<EditionCuration>): EditionCuration => ({
      key: 'en',
      label: 'en',
      is_chapter_edition: false,
      matched: null,
      set: null,
      automatic: null,
      ...over,
    })
    expect(splitWords(baseEd({ copies: undefined }), [], 'volume')).toEqual({
      names: 'en',
      question:
        'Split en off this volume? Its file goes back to where its own name puts it, unless it matches another book or volume.',
    })
    expect(
      splitWords(
        baseEd({
          copies: [
            {
              sha256: '1',
              path: '/a.cbz',
              pages: 10,
              height: 1400,
              shown: true,
              chapter: false,
              how: 'name',
              pair: null,
              placed: null,
              picked: false,
              can_pick: true,
              chapter_label: null,
              placement: null,
              can_split: false,
              split_pair_id: null,
              can_undo_hand: false,
              hand_sha256: null,
            },
            {
              sha256: '2',
              path: '/b.cbz',
              pages: 10,
              height: 1400,
              shown: false,
              chapter: false,
              how: 'name',
              pair: null,
              placed: null,
              picked: false,
              can_pick: true,
              chapter_label: null,
              placement: null,
              can_split: false,
              split_pair_id: null,
              can_undo_hand: false,
              hand_sha256: null,
            },
          ],
        }),
        [],
        'book',
      ),
    ).toEqual({
      names: 'en',
      question:
        'Split en off this book? Its 2 files go back to where their names put them, unless they match another book or volume.',
    })

    // Deterministic tie-breakers when Intl.Collator returns 0.
    expect(
      compareCopyOrder(
        { path: 'café.cbz', sha256: 'b' },
        { path: 'cafe\u0301.cbz', sha256: 'a' },
      ),
    ).toBeGreaterThan(0)
    expect(
      compareCopyOrder(
        { path: '/a.cbz', sha256: 'a' },
        { path: '/a.cbz', sha256: 'a' },
      ),
    ).toBe(0)
  })

  it('formats same-series and other-series target volume option labels', () => {
    const same: TargetVolume = {
      series: 'frieren-sort-key',
      series_label: 'Frieren',
      volume: 3,
      title: 'Frieren v03',
      slug: 'frieren-v03',
      same_series: true,
    }
    const other: TargetVolume = {
      series: 'spin-off-sort-key',
      series_label: 'Spin-off',
      volume: 2.5,
      title: 'Side Story',
      slug: 'spinoff-v02-5',
      same_series: false,
    }
    expect(targetVolumeOptionLabel(same)).toBe('v03 — Frieren v03')
    expect(targetVolumeOptionLabel(other)).toBe('Spin-off · v02.5 — Side Story')
  })

  it('filters target volumes by empty, multi-token case-insensitive, and title queries', () => {
    const frieren1: TargetVolume = {
      series: 'frieren-sort-key',
      series_label: 'Frieren',
      volume: 1,
      title: 'Beyond Journey',
      slug: 'frieren-v01',
      same_series: true,
    }
    const frieren3: TargetVolume = {
      series: 'frieren-sort-key',
      series_label: 'Frieren',
      volume: 3,
      title: 'Northern Plateau',
      slug: 'frieren-v03',
      same_series: true,
    }
    const other2: TargetVolume = {
      series: 'kagami-sort',
      series_label: 'Kagami no Kuni',
      volume: 2,
      title: 'Harisugawa Mirror',
      slug: 'kagami-v02',
      same_series: false,
    }
    const targets = [frieren1, frieren3, other2]

    expect(filterTargetVolumes(targets, '')).toEqual(targets)
    expect(filterTargetVolumes(targets, '   ')).toEqual(targets)
    expect(filterTargetVolumes(targets, 'frieren 3')).toEqual([frieren3])
    expect(filterTargetVolumes(targets, 'FRIEREN   v03')).toEqual([frieren3])
    expect(filterTargetVolumes(targets, 'sort-key 1')).toEqual([frieren1])
    expect(filterTargetVolumes(targets, 'mirror')).toEqual([other2])
    expect(filterTargetVolumes(targets, 'frieren missing')).toEqual([])
    expect(filterTargetVolumes(targets, 'kagami 3')).toEqual([])
  })
})
