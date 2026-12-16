import { describe, expect, it } from 'vitest'
import type { EditionCard, WorkCard } from '../src/library'
import { resolveAdjacentVolumes, volumeShortLabel } from '../src/nextVolume'

const edition = (over: Partial<EditionCard> = {}): EditionCard => ({
  key: 'raw',
  label: 'Raw',
  members: 1,
  pages: 180,
  missing: 0,
  cover: null,
  ...over,
})

const work = (over: Partial<WorkCard> = {}): WorkCard => ({
  id: 1,
  slug: 'series-v01',
  title: 'Series Vol. 1',
  volume: 1,
  volume_end: null,
  aligned: false,
  pages: 180,
  editions: [edition()],
  opens: 'raw',
  unread: true,
  ...over,
})

describe('volumeShortLabel', () => {
  it('formats whole volume numbers', () => {
    expect(
      volumeShortLabel({ volume: 1, volume_end: null, title: 'Series 1' }),
    ).toBe('Vol. 1')
  })

  it('formats fractional volume numbers', () => {
    expect(
      volumeShortLabel({ volume: 1.5, volume_end: null, title: 'Extra' }),
    ).toBe('Vol. 1.5')
  })

  it('formats volume ranges', () => {
    expect(
      volumeShortLabel({ volume: 1, volume_end: 3, title: 'Omnibus' }),
    ).toBe('Vol. 1–3')
  })

  it('trims unnumbered work titles', () => {
    expect(
      volumeShortLabel({
        volume: null,
        volume_end: null,
        title: '  Side Story  ',
      }),
    ).toBe('Side Story')
  })

  it('falls back to "this volume" when unnumbered title is blank', () => {
    expect(
      volumeShortLabel({ volume: null, volume_end: null, title: '   ' }),
    ).toBe('this volume')
  })
})

describe('resolveAdjacentVolumes', () => {
  it('returns undefined when currentSlug is absent from works', () => {
    expect(
      resolveAdjacentVolumes('missing-slug', [work()], 'comic', 'raw'),
    ).toBeUndefined()
    expect(
      resolveAdjacentVolumes('series-v01', [], 'comic', undefined),
    ).toBeUndefined()
  })

  it('resolves immediate previous and next in works order', () => {
    const works = [
      work({ id: 1, slug: 'v1', title: 'First Arc', volume: 1 }),
      work({ id: 2, slug: 'v2', title: 'Second Arc', volume: 2 }),
      work({ id: 3, slug: 'v3', title: 'Third Arc', volume: 3 }),
    ]

    const first = resolveAdjacentVolumes('v1', works, 'comic', undefined)
    expect(first).toEqual({
      currentShortLabel: 'Vol. 1',
      previous: undefined,
      next: {
        slug: 'v2',
        currentShortLabel: 'Vol. 1',
        targetShortLabel: 'Vol. 2',
        targetTitle: 'Second Arc',
        comicEditionKeys: ['raw'],
      },
      inSeries: true,
    })

    const middle = resolveAdjacentVolumes('v2', works, 'comic', undefined)
    expect(middle).toEqual({
      currentShortLabel: 'Vol. 2',
      previous: {
        slug: 'v1',
        currentShortLabel: 'Vol. 2',
        targetShortLabel: 'Vol. 1',
        targetTitle: 'First Arc',
        comicEditionKeys: ['raw'],
      },
      next: {
        slug: 'v3',
        currentShortLabel: 'Vol. 2',
        targetShortLabel: 'Vol. 3',
        targetTitle: 'Third Arc',
        comicEditionKeys: ['raw'],
      },
      inSeries: true,
    })

    const last = resolveAdjacentVolumes('v3', works, 'comic', undefined)
    expect(last).toEqual({
      currentShortLabel: 'Vol. 3',
      previous: {
        slug: 'v2',
        currentShortLabel: 'Vol. 3',
        targetShortLabel: 'Vol. 2',
        targetTitle: 'Second Arc',
        comicEditionKeys: ['raw'],
      },
      next: undefined,
      inSeries: true,
    })
  })

  it('filters mixed series by media kind while matching mixed works for both', () => {
    const works = [
      work({
        id: 1,
        slug: 'v1-comic',
        title: 'Comic 1',
        volume: 1,
        editions: [edition({ key: 'jp' })],
      }),
      work({
        id: 2,
        slug: 'v2-book',
        title: 'Novel 2',
        volume: 2,
        editions: [edition({ key: 'epub', book: true })],
      }),
      work({
        id: 3,
        slug: 'v3-mixed',
        title: 'Mixed 3',
        volume: 3,
        editions: [
          edition({ key: 'jp' }),
          edition({ key: 'epub', book: true }),
        ],
      }),
      work({
        id: 4,
        slug: 'v4-comic',
        title: 'Comic 4',
        volume: 4,
        editions: [edition({ key: 'jp' })],
      }),
    ]

    const comicFromV1 = resolveAdjacentVolumes('v1-comic', works, 'comic', 'jp')
    expect(comicFromV1?.previous).toBeUndefined()
    expect(comicFromV1?.next?.slug).toBe('v3-mixed')
    expect(comicFromV1?.next?.comicEditionKeys).toEqual(['jp'])

    const comicFromBook = resolveAdjacentVolumes(
      'v2-book',
      works,
      'comic',
      'jp',
    )
    expect(comicFromBook?.previous?.slug).toBe('v1-comic')
    expect(comicFromBook?.next?.slug).toBe('v3-mixed')

    const comicFromMixed = resolveAdjacentVolumes(
      'v3-mixed',
      works,
      'comic',
      'jp',
    )
    expect(comicFromMixed?.previous?.slug).toBe('v1-comic')
    expect(comicFromMixed?.next?.slug).toBe('v4-comic')

    const bookFromV2 = resolveAdjacentVolumes('v2-book', works, 'book', 'epub')
    expect(bookFromV2?.previous).toBeUndefined()
    expect(bookFromV2?.next?.slug).toBe('v3-mixed')

    const bookFromMixed = resolveAdjacentVolumes(
      'v3-mixed',
      works,
      'book',
      'epub',
    )
    expect(bookFromMixed?.previous?.slug).toBe('v2-book')
    expect(bookFromMixed?.next).toBeUndefined()
  })

  it('carries activeEditionKey only when target has a matching edition key and media kind', () => {
    const works = [
      work({
        id: 1,
        slug: 'v1',
        volume: 1,
        editions: [edition({ key: 'en' })],
      }),
      work({
        id: 2,
        slug: 'v2',
        volume: 2,
        editions: [edition({ key: 'jp' }), edition({ key: 'en' })],
      }),
      work({
        id: 3,
        slug: 'v3',
        volume: 3,
        editions: [edition({ key: 'en', book: true }), edition({ key: 'jp' })],
      }),
    ]

    const fromV1 = resolveAdjacentVolumes('v1', works, 'comic', 'en')
    expect(fromV1?.next?.carriedEditionKey).toBe('en')

    const fromV2 = resolveAdjacentVolumes('v2', works, 'comic', 'en')
    // v3's 'en' edition is a book, so comic mode must not carry it over.
    expect(fromV2?.next?.carriedEditionKey).toBeUndefined()

    const fromV2NoActive = resolveAdjacentVolumes(
      'v2',
      works,
      'comic',
      undefined,
    )
    expect(fromV2NoActive?.previous?.carriedEditionKey).toBeUndefined()
    expect(fromV2NoActive?.next?.carriedEditionKey).toBeUndefined()

    const bookWorks = [
      work({
        id: 10,
        slug: 'b1',
        volume: 1,
        editions: [edition({ key: 'en-epub', book: true })],
      }),
      work({
        id: 11,
        slug: 'b2',
        volume: 2,
        editions: [edition({ key: 'en-epub', book: true })],
      }),
      work({
        id: 12,
        slug: 'b3',
        volume: 3,
        editions: [
          edition({ key: 'en-epub', book: false }),
          edition({ key: 'jp-epub', book: true }),
        ],
      }),
    ]

    const fromB2 = resolveAdjacentVolumes('b2', bookWorks, 'book', 'en-epub')
    expect(fromB2?.previous?.carriedEditionKey).toBe('en-epub')
    expect(fromB2?.next?.carriedEditionKey).toBeUndefined()
  })

  it('preserves missing-file volumes as immediate adjacent targets rather than skipping them', () => {
    const works = [
      work({ id: 1, slug: 'v1', title: 'Vol 1', volume: 1 }),
      work({
        id: 2,
        slug: 'v2-missing',
        title: 'Vol 2 Missing',
        volume: 2,
        editions: [edition({ key: 'raw', missing: 1 })],
      }),
      work({ id: 3, slug: 'v3', title: 'Vol 3', volume: 3 }),
    ]

    const fromV1 = resolveAdjacentVolumes('v1', works, 'comic', 'raw')
    expect(fromV1?.next).toEqual({
      slug: 'v2-missing',
      currentShortLabel: 'Vol. 1',
      targetShortLabel: 'Vol. 2',
      targetTitle: 'Vol 2 Missing',
      carriedEditionKey: 'raw',
      comicEditionKeys: ['raw'],
    })

    const fromV3 = resolveAdjacentVolumes('v3', works, 'comic', 'raw')
    expect(fromV3?.previous?.slug).toBe('v2-missing')
  })
})
