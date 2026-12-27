import { act } from 'react'
import { beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { userEvent } from 'vitest/browser'
// **Required**, the same reason `Config.browser.test.tsx` gives.
import '../src/index.css'
import * as library from '../src/library'
import * as metadata from '../src/metadata'
import { deferred, settleUntil } from './support/async'
import { byHand, clickAt, pointAt } from './support/byHand'
import { mouse } from './support/mouse'
import { TO_TEXT_END } from './support/platform'
import { pointerRulesAs } from './support/pointer'
import { seriesPage } from './support/seriesPage'

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  oneSeries: vi.fn(),
  work: vi.fn(),
}))
vi.mock('../src/metadata', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/metadata')>()),
  patchWork: vi.fn(),
}))

/** 96 characters, as long as a series title with its edition runs. */
const LONG_TITLE =
  'Kagami no Kuni no Harisugawa: The Complete Digital Edition, Volume 01 (Collector’s Box Set, Ed.)'

const work = (id: number, title: string): library.WorkCard => ({
  id,
  slug: `kagami-v0${id}`,
  title,
  volume: id,
  aligned: false,
  pages: 180,
  editions: [
    {
      key: 'raw',
      label: 'Raw',
      members: 1,
      pages: 180,
      missing: 0,
      cover: null,
    },
  ],
  opens: 'raw',
  unread: true,
})

/** Ten volumes: two rows at 1280 px, so the first panel lies over a tile. */
const WORKS = [
  work(1, LONG_TITLE),
  ...Array.from({ length: 9 }, (_, n) => work(n + 2, `Volume ${n + 2}`)),
]

beforeEach(() => {
  vi.clearAllMocks()
  vi.mocked(library.oneSeries).mockResolvedValue({
    series: {
      id: 7,
      title: 'Kagami no Kuni no Harisugawa',
      works: WORKS.length,
      editions: WORKS.length,
      aligned: 0,
      added: 1,
      unread: WORKS.length,
      cover: null,
      titles: [],
    },
    works: WORKS,
  })
  vi.mocked(library.work).mockImplementation(async (slug) => ({
    ...(WORKS.find((w) => w.slug === slug) as library.WorkCard),
    series: null,
    alignments: [],
  }))
  // Reset, not only cleared: a once-answer a case left unused would
  // otherwise answer the next case's first call.
  vi.mocked(metadata.patchWork).mockReset()
  vi.mocked(metadata.patchWork).mockImplementation(async (_, fields) =>
    stored(fields.title ?? ''),
  )
})

/** The answer to a title save that stored `title`. */
const stored = (title: string): metadata.PatchResult => ({
  taiyaku_library: 1,
  updated: '2026-11-14T00:00:00Z',
  title,
  persisted: true,
})

/** A real input, the React updates it causes drawn inside `act`. */
const real = (input: () => Promise<unknown>) =>
  act(async () => {
    await input()
  })

/**
 * The Series page for an admin at 1280 px, in `.library > main` as the shell
 * draws it, the first volume's panel opened from its `i`.
 */
async function firstPanelOpen() {
  const shown = await seriesPage({
    width: 1280,
    panel: 'button',
    who: {
      user_id: 1,
      admin: true,
      can_download: false,
      can_stream: true,
      can_stamp: false,
    },
  })
  const tiles = () => [...shown.querySelectorAll('.volumes > li')]
  await settleUntil('the volumes', () => tiles().length === WORKS.length, 1000)
  await document.fonts.ready
  await openPanel(tiles()[0])
  await settleUntil(
    'the first volume’s editor',
    () => tiles()[0].querySelector('.metadata-editor') != null,
    1000,
  )
  const box = tiles()[0].querySelector<HTMLTextAreaElement>("[name='title']")
  if (box === null) throw new Error('no title box')
  return { host: shown, tiles, box }
}

/** A tile's panel opened as a hand opens it: hovering shows its `i`. */
async function openPanel(tile: Element) {
  await byHand(async () => {
    await pointAt(tile.querySelector('a') as Element)
    await clickAt(tile.querySelector('.panel-open') as Element)
  })
}

/** Which tiles draw an editor, in order. */
const editorIn = (tiles: Element[]) =>
  tiles.map((tile) => tile.querySelector('.metadata-editor') !== null)

describe('the Series page’s panel while its Title field is edited (O283)', () => {
  it('saves the typed title, then closes the panel, on Tab past the panel’s controls to the next tile’s link', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const save = deferred<metadata.PatchResult>()
    vi.mocked(metadata.patchWork).mockReturnValueOnce(save.promise)
    const { tiles, box } = await firstPanelOpen()
    await real(() => userEvent.click(box))
    await real(() => userEvent.keyboard(`${TO_TEXT_END} (2)`))

    // One Tab leaves the Title field (starting the save) onto Upload cover;
    // the next leaves the panel onto the next tile's link.
    await real(() => userEvent.keyboard('{Tab}{Tab}'))
    const next = tiles()[1].querySelector(':scope > .tile-body > a')
    expect({
      focused: document.activeElement === next,
      editors: editorIn(tiles()),
      calls: vi.mocked(metadata.patchWork).mock.calls,
    }).toEqual({
      focused: true,
      editors: tiles().map((_, n) => n === 0),
      calls: [['kagami-v01', { title: `${LONG_TITLE} (2)` }]],
    })

    await real(async () => {
      save.resolve(stored(`${LONG_TITLE} (2)`))
    })
    await settleUntil(
      'the first editor gone',
      () => !editorIn(tiles())[0],
      1000,
    )
    expect({
      focused: document.activeElement === next,
      editors: editorIn(tiles()),
      calls: vi.mocked(metadata.patchWork).mock.calls.length,
    }).toEqual({ focused: true, editors: tiles().map(() => false), calls: 1 })
  })

  it('lets the same Select button cancel entry while the real editor saves', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const save = deferred<metadata.PatchResult>()
    vi.mocked(metadata.patchWork).mockReturnValueOnce(save.promise)
    const { host, tiles, box } = await firstPanelOpen()
    await real(() => userEvent.click(box))
    await real(() => userEvent.keyboard(`${TO_TEXT_END} (2)`))

    const select = host.querySelector('.select-entry') as HTMLButtonElement
    await byHand(() => clickAt(select))
    expect(select.textContent).toBe('Select')
    expect(select.getAttribute('aria-pressed')).toBe('true')
    expect(host.querySelector('.select-row')).toBeNull()
    expect(editorIn(tiles())[0]).toBe(true)
    expect(vi.mocked(metadata.patchWork).mock.calls).toEqual([
      ['kagami-v01', { title: `${LONG_TITLE} (2)` }],
    ])

    await byHand(async () => {
      await mouse.press()
      await mouse.release()
    })
    expect(select.getAttribute('aria-pressed')).toBe('false')
    await real(async () => {
      save.resolve(stored(`${LONG_TITLE} (2)`))
    })
    expect(host.querySelector('.select-row')).toBeNull()
    expect(tiles()[0].querySelector('a')).not.toBeNull()
    await openPanel(tiles()[1])
    await settleUntil(
      'the second volume’s editor',
      () => editorIn(tiles())[1],
      1000,
    )
  })

  it('opens no volume from a cover pressed while entry waits on the editor’s save', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const save = deferred<metadata.PatchResult>()
    vi.mocked(metadata.patchWork).mockReturnValueOnce(save.promise)
    const { host, tiles, box } = await firstPanelOpen()
    await real(() => userEvent.click(box))
    await real(() => userEvent.keyboard(`${TO_TEXT_END} (2)`))

    const select = host.querySelector('.select-entry') as HTMLButtonElement
    await byHand(() => clickAt(select))
    expect(select.getAttribute('aria-pressed')).toBe('true')
    expect(host.querySelector('.select-row')).toBeNull()
    // Select shows pressed, so no cover opens, though entry still waits.
    expect(
      tiles().map((tile) => tile.querySelector('a') !== null),
      'links while entering',
    ).toEqual(tiles().map(() => false))
    const cover = tiles()[1].querySelector('.cover-box')
    if (cover === null) throw new Error('no cover on the second volume')
    await byHand(() => clickAt(cover))
    // The Series route is the harness's only one: leaving it draws nothing.
    expect(host.querySelector('.volumes'), 'still on the series').not.toBeNull()

    await real(async () => {
      save.resolve(stored(`${LONG_TITLE} (2)`))
    })
    expect(host.querySelector('.select-row')).not.toBeNull()
    expect(select.getAttribute('aria-pressed')).toBe('true')
  })
})
