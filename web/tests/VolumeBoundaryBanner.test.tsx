import { act } from 'react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import * as library from '../src/library'
import type {
  EditionCard,
  SeriesDetail,
  WorkCard,
  WorkDetail,
} from '../src/library'
import type { AdjacentVolumeHint, ReaderMediaKind } from '../src/nextVolume'
import { useVolumeBoundary } from '../src/useVolumeBoundary'
import {
  VolumeBoundaryBanner,
  VolumeLoadingPill,
} from '../src/VolumeBoundaryBanner'
import {
  bannerMessage,
  type VolumeBoundaryBannerState,
  type VolumeBoundaryDirection,
} from '../src/volumeBoundary'
import { deferred, flush } from './support/async'
import { mount, rerender } from './support/mount'

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  oneSeries: vi.fn(),
}))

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

const V1 = work()
const V2 = work({
  id: 2,
  slug: 'series-v02',
  title: 'Series Vol. 2',
  volume: 2,
})

const detailOf = (
  card: WorkCard,
  series: WorkDetail['series'] = { id: 7, title: 'Series' },
): WorkDetail => ({ ...card, alignments: [], series })

const SERIES: SeriesDetail = {
  id: 7,
  title: 'Series',
  works: 2,
  editions: 2,
  aligned: 0,
  added: 2,
  unread: 2,
  cover: null,
  titles: [],
}

const answer = (works: WorkCard[]) => ({ series: SERIES, works })

const HINT: AdjacentVolumeHint = {
  slug: 'series-v02',
  currentShortLabel: 'Vol. 1',
  targetShortLabel: 'Vol. 2',
  targetTitle: 'Series Vol. 2',
  carriedEditionKey: 'raw',
}

describe('VolumeBoundaryBanner', () => {
  const draw = (state: VolumeBoundaryBannerState, onConfirm = vi.fn()) =>
    mount(
      <VolumeBoundaryBanner
        state={state}
        chromeVisible={false}
        onConfirm={onConfirm}
      />,
    )

  it('draws no pill and announces nothing while hidden', () => {
    const host = draw({ kind: 'hidden' })
    expect(host.querySelector('.volume-boundary-pill')).toBeNull()
    expect(host.querySelector('[role="status"]')?.textContent ?? '').toBe('')
  })

  it('draws the armed next pill as a button naming both volumes, chevron trailing', () => {
    const onConfirm = vi.fn()
    const host = draw(
      { kind: 'armed-next', hint: HINT, interaction: 'click' },
      onConfirm,
    )
    const button = host.querySelector<HTMLButtonElement>(
      'button.volume-boundary-pill.volume-boundary-pill-armed',
    )
    expect(button).not.toBeNull()
    expect(button?.getAttribute('aria-label')).toBe(
      'End of Vol. 1. Next volume: Series Vol. 2. Activate to open.',
    )
    expect(button?.textContent).toBe('End of Vol. 1 · Click again for Vol. 2›')
    expect(button?.lastElementChild?.textContent).toBe('›')
    act(() => button?.click())
    expect(onConfirm).toHaveBeenCalledTimes(1)
  })

  it('draws the armed previous pill with its chevron leading', () => {
    const host = draw({
      kind: 'armed-previous',
      hint: {
        ...HINT,
        currentShortLabel: 'Vol. 2',
        targetShortLabel: 'Vol. 1',
        targetTitle: 'Series Vol. 1',
      },
      interaction: 'tap',
    })
    const button = host.querySelector('button.volume-boundary-pill')
    expect(button?.getAttribute('aria-label')).toBe(
      'Start of Vol. 2. Previous volume: Series Vol. 1. Activate to open.',
    )
    expect(button?.firstElementChild?.textContent).toBe('‹')
    expect(button?.textContent).toBe('‹Start of Vol. 2 · Tap again for Vol. 1')
  })

  it.each([
    ['armed-next', 'End of #236. Next issue: Batman #237. Activate to open.'],
    [
      'armed-previous',
      'Start of #236. Previous issue: Batman #237. Activate to open.',
    ],
  ] as const)('calls an issue an issue on the %s pill', (kind, name) => {
    const host = draw({
      kind,
      hint: {
        slug: 'batman-237',
        currentShortLabel: '#236',
        targetShortLabel: '#237',
        targetTitle: 'Batman #237',
        targetIsIssue: true,
      },
      interaction: 'click',
    })
    expect(
      host
        .querySelector('button.volume-boundary-pill')
        ?.getAttribute('aria-label'),
    ).toBe(name)
  })

  it('truncates the current volume before the repeat prompt', () => {
    const host = draw({
      kind: 'armed-next',
      hint: {
        ...HINT,
        currentShortLabel:
          'A very long unnumbered side story title that cannot fit',
      },
      interaction: 'swipe',
    })
    const current = host.querySelector<HTMLElement>(
      '.volume-boundary-pill-armed > span:not([aria-hidden]):not(.volume-boundary-action)',
    )
    const action = host.querySelector<HTMLElement>('.volume-boundary-action')
    expect(current?.textContent).toBe(
      'End of A very long unnumbered side story title that cannot fit',
    )
    expect(current?.style.minWidth).toBe('0px')
    expect(current?.style.overflow).toBe('hidden')
    expect(current?.style.textOverflow).toBe('ellipsis')
    expect(current?.style.whiteSpace).toBe('nowrap')
    expect(action?.textContent).toBe(' · Swipe again for Vol. 2')
    expect(action?.style.flexShrink).toBe('0')
  })

  for (const kind of ['end-of-series', 'start-of-series'] as const) {
    for (const inSeries of [true, false]) {
      it(`draws ${kind} (inSeries ${inSeries}) as a still pill, announced politely`, () => {
        const host = draw({ kind, currentShortLabel: 'Vol. 3', inSeries })
        const word = kind === 'end-of-series' ? 'End' : 'Start'
        const message = inSeries
          ? `${word} of Vol. 3 · ${word} of series`
          : `${word} of Vol. 3`
        expect(host.querySelector('button')).toBeNull()
        const pill = host.querySelector('div.volume-boundary-pill')
        expect(pill?.textContent).toBe(message)
        const status = host.querySelector('[role="status"]')
        expect(status?.getAttribute('aria-live')).toBe('polite')
        expect(status?.className).toBe('visually-hidden')
        expect(status?.textContent).toBe(message)
      })
    }
  }

  it('centers the pill above the bottom margin when layout is unavailable', () => {
    const host = draw({
      kind: 'armed-next',
      hint: HINT,
      interaction: 'keyboard',
    })
    const overlay = host.querySelector('.volume-boundary-overlay')
    const anchor = host.querySelector<HTMLElement>(
      '.volume-boundary-pill-anchor',
    )
    expect(overlay).not.toBeNull()
    expect(anchor?.parentElement).toBe(overlay)
    expect(anchor?.style.left).toBe(`${window.innerWidth / 2}px`)
    expect(anchor?.style.top).toBe(`${window.innerHeight - 20}px`)
  })

  it('places the measured pill below the pointer when open chrome blocks the space above', () => {
    const rect = vi
      .spyOn(HTMLElement.prototype, 'getBoundingClientRect')
      .mockImplementation(function (this: HTMLElement) {
        return this.classList.contains('volume-boundary-overlay')
          ? new DOMRect(0, 0, 400, 500)
          : new DOMRect(0, 0, 200, 40)
      })
    try {
      const host = mount(
        <VolumeBoundaryBanner
          state={{ kind: 'armed-next', hint: HINT, interaction: 'tap' }}
          anchor={{ normalizedX: 0.98, normalizedY: 0.35 }}
          chromeVisible
          topClearance={80}
          bottomClearance={80}
          animated={false}
          onConfirm={vi.fn()}
        />,
      )
      const anchor = host.querySelector<HTMLElement>(
        '.volume-boundary-pill-anchor',
      )
      expect(anchor?.style.left).toBe('284px')
      expect(anchor?.style.top).toBe('267px')
      expect(anchor?.querySelector('[data-animated]')).toBeNull()
    } finally {
      rect.mockRestore()
    }
  })
})

describe('VolumeLoadingPill', () => {
  it('reserves the open bottom HUD height plus the chrome gap', () => {
    const host = mount(
      <VolumeLoadingPill
        label="Vol. 2"
        bottomClearance={80}
        onCancel={vi.fn()}
      />,
    )
    const pill = host.querySelector<HTMLElement>('.volume-boundary-loading')
    expect(
      pill?.style.getPropertyValue('--volume-loading-bottom-clearance'),
    ).toBe('90px')
  })

  it('says which volume is opening and cancels on the button', () => {
    const onCancel = vi.fn()
    const host = mount(<VolumeLoadingPill label="Vol. 2" onCancel={onCancel} />)
    const pill = host.querySelector('.volume-boundary-loading')
    expect(pill?.textContent).toContain('Opening Vol. 2…')
    const cancel = [...host.querySelectorAll('button')].find(
      (b) => b.textContent === 'Cancel',
    )
    expect(cancel).toBeDefined()
    act(() => cancel?.click())
    expect(onCancel).toHaveBeenCalledTimes(1)
  })
})

interface ProbeProps {
  detail: WorkDetail | undefined
  activeEditionKey?: string
  staged?: boolean
  disabled?: boolean
  narrow?: library.Narrow
  kind?: ReaderMediaKind
  onConfirm: (
    direction: VolumeBoundaryDirection,
    hint: AdjacentVolumeHint,
  ) => void
}

let boundary: ReturnType<typeof useVolumeBoundary> | undefined

// biome-ignore lint/style/useComponentExportOnlyModules: The probe is private to this test module.
function Probe(props: ProbeProps) {
  boundary = useVolumeBoundary({
    work: props.detail?.slug ?? 'series-v01',
    kind: props.kind ?? 'comic',
    detail: props.detail,
    activeEditionKey: props.activeEditionKey ?? 'raw',
    staged: props.staged ?? false,
    disabled: props.disabled ?? false,
    narrow: props.narrow,
    onConfirm: props.onConfirm,
  })
  return null
}

const live = () => {
  if (!boundary) throw new Error('the probe has not drawn')
  return boundary
}

describe('useVolumeBoundary', () => {
  beforeEach(() => {
    vi.useFakeTimers()
    boundary = undefined
    vi.mocked(library.oneSeries).mockReset()
  })

  afterEach(() => {
    vi.useRealTimers()
  })

  async function ready(props: Partial<ProbeProps> = {}) {
    vi.mocked(library.oneSeries).mockResolvedValue(answer([V1, V2]))
    const onConfirm = vi.fn()
    mount(<Probe detail={detailOf(V1)} onConfirm={onConfirm} {...props} />)
    await flush()
    return onConfirm
  }

  it('ignores an attempt while the series is still being read, rather than claim the end', () => {
    const held = deferred<ReturnType<typeof answer>>()
    vi.mocked(library.oneSeries).mockReturnValue(held.promise)
    mount(<Probe detail={detailOf(V2)} onConfirm={vi.fn()} />)
    act(() => live().attempt('next', 'click'))
    expect(live().bannerState).toEqual({ kind: 'hidden' })
  })

  it('arms on the first attempt and disarms itself after 5000 ms', async () => {
    await ready()
    act(() =>
      live().attempt('next', 'click', { normalizedX: 0.9, normalizedY: 0.5 }),
    )
    expect(live().bannerState.kind).toBe('armed-next')
    expect(live().anchor).toEqual({ normalizedX: 0.9, normalizedY: 0.5 })
    act(() => vi.advanceTimersByTime(4999))
    expect(live().bannerState.kind).toBe('armed-next')
    act(() => vi.advanceTimersByTime(1))
    expect(live().bannerState).toEqual({ kind: 'hidden' })
  })

  it('confirms on a second attempt once the bounce guard has passed', async () => {
    const onConfirm = await ready()
    act(() => live().attempt('next', 'click'))
    act(() => vi.advanceTimersByTime(100))
    act(() => live().attempt('next', 'click'))
    expect(onConfirm).not.toHaveBeenCalled()
    act(() => vi.advanceTimersByTime(150))
    act(() => live().attempt('next', 'click'))
    expect(onConfirm).toHaveBeenCalledTimes(1)
    expect(onConfirm).toHaveBeenCalledWith('next', {
      slug: 'series-v02',
      currentShortLabel: 'Vol. 1',
      targetShortLabel: 'Vol. 2',
      targetTitle: 'Series Vol. 2',
      carriedEditionKey: 'raw',
      comicEditionKeys: ['raw'],
    })
    expect(live().bannerState).toEqual({ kind: 'hidden' })
  })

  it('confirms at once when the pill itself is activated', async () => {
    const onConfirm = await ready()
    act(() => live().attempt('next', 'tap'))
    act(() => live().confirmArmed())
    expect(onConfirm).toHaveBeenCalledWith(
      'next',
      expect.objectContaining({ slug: 'series-v02' }),
    )
  })

  it('disarming on movement clears the anchor and leaves a later attempt its full time', async () => {
    const onConfirm = await ready()
    act(() =>
      live().attempt('next', 'click', { normalizedX: 0.9, normalizedY: 0.5 }),
    )
    act(() => vi.advanceTimersByTime(1000))
    act(() => live().disarm())
    expect(live().bannerState.kind).toBe('hidden')
    expect(live().anchor).toBeUndefined()
    act(() => live().attempt('next', 'keyboard'))
    expect(onConfirm).not.toHaveBeenCalled()
    act(() => vi.advanceTimersByTime(4000))
    expect(live().bannerState.kind).toBe('armed-next')
  })

  it('shows the series edge and disarms it after 2500 ms', async () => {
    await ready()
    act(() => live().attempt('previous', 'keyboard'))
    expect(live().bannerState).toEqual({
      kind: 'start-of-series',
      currentShortLabel: 'Vol. 1',
      inSeries: true,
    })
    act(() => vi.advanceTimersByTime(2499))
    expect(live().bannerState.kind).toBe('start-of-series')
    act(() => vi.advanceTimersByTime(1))
    expect(live().bannerState).toEqual({ kind: 'hidden' })
  })

  it('says the series ends or starts only at its own edges, not at those of a run', async () => {
    const issue = (id: number, number: string, title: string, track: number) =>
      work({
        id,
        slug: `issue-${id}`,
        title: `${title} #${number}`,
        volume: null,
        issue: { number, title, track, tag: null },
      })
    const run = issue(3, '50', 'Batman', 0)
    const annual = issue(4, '1', 'Batman Annual', 1)
    const works = [run, annual]
    const edge = async (
      current: WorkCard,
      direction: VolumeBoundaryDirection,
    ) => {
      vi.mocked(library.oneSeries).mockResolvedValue(answer(works))
      mount(<Probe detail={detailOf(current)} onConfirm={vi.fn()} />)
      await flush()
      act(() => live().attempt(direction, 'keyboard'))
      return bannerMessage(live().bannerState)
    }
    expect([
      await edge(run, 'previous'),
      await edge(run, 'next'),
      await edge(annual, 'previous'),
      await edge(annual, 'next'),
    ]).toEqual([
      'Start of Batman #50 · Start of series',
      'End of Batman #50',
      'Start of Batman Annual #1',
      'End of Batman Annual #1 · End of series',
    ])
  })

  it('disarms the moment the viewed edition changes', async () => {
    const onConfirm = await ready()
    act(() => live().attempt('next', 'click'))
    rerender(
      <Probe
        detail={detailOf(V1)}
        activeEditionKey="en"
        onConfirm={onConfirm}
      />,
    )
    expect(live().bannerState).toEqual({ kind: 'hidden' })
    // And the next attempt arms afresh rather than confirming the old hint.
    act(() => vi.advanceTimersByTime(300))
    act(() => live().attempt('next', 'click'))
    expect(onConfirm).not.toHaveBeenCalled()
    expect(live().bannerState.kind).toBe('armed-next')
  })

  it('disarms the moment it is disabled, and ignores attempts while disabled', async () => {
    const onConfirm = await ready()
    act(() => live().attempt('next', 'click'))
    rerender(<Probe detail={detailOf(V1)} disabled onConfirm={onConfirm} />)
    expect(live().bannerState).toEqual({ kind: 'hidden' })
    act(() => live().attempt('next', 'click'))
    expect(live().bannerState).toEqual({ kind: 'hidden' })
  })

  it('asks for the series under the library it was opened from', async () => {
    await ready({ narrow: { library: 3 } })
    expect(library.oneSeries).toHaveBeenCalledWith(7, { library: 3 })
  })

  it('asks once, and stays armed, when the same narrowing comes again as a new object', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue(answer([V1, V2]))
    const detail = detailOf(V1)
    const onConfirm = vi.fn()
    mount(<Probe detail={detail} narrow={{ group: 3 }} onConfirm={onConfirm} />)
    await flush()
    act(() => live().attempt('next', 'click'))
    expect(live().bannerState.kind).toBe('armed-next')
    rerender(
      <Probe detail={detail} narrow={{ group: 3 }} onConfirm={onConfirm} />,
    )
    await flush()
    expect(live().bannerState.kind).toBe('armed-next')
    expect(vi.mocked(library.oneSeries).mock.calls).toEqual([[7, { group: 3 }]])
  })

  it('reads no series while staged', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue(answer([V1, V2]))
    mount(<Probe detail={detailOf(V1)} staged onConfirm={vi.fn()} />)
    await flush()
    expect(library.oneSeries).not.toHaveBeenCalled()
  })

  it('treats an unfiled work as outside any series, without asking for one', () => {
    mount(<Probe detail={detailOf(V1, null)} onConfirm={vi.fn()} />)
    act(() => live().attempt('next', 'click'))
    expect(library.oneSeries).not.toHaveBeenCalled()
    expect(live().bannerState).toEqual({
      kind: 'end-of-series',
      currentShortLabel: 'Vol. 1',
      inSeries: false,
    })
  })

  it('shows only the volume edge when the series cannot be read', async () => {
    vi.mocked(library.oneSeries).mockRejectedValue(new Error('offline'))
    mount(<Probe detail={detailOf(V1)} onConfirm={vi.fn()} />)
    await flush()
    act(() => live().attempt('next', 'click'))
    expect(live().bannerState).toEqual({
      kind: 'end-of-series',
      currentShortLabel: 'Vol. 1',
      inSeries: false,
    })
  })

  it('does not offer a target from a library visited before the current one', async () => {
    const old = deferred<ReturnType<typeof answer>>()
    vi.mocked(library.oneSeries)
      .mockReturnValueOnce(old.promise)
      .mockResolvedValueOnce(answer([V1]))
    const detail = detailOf(V1)
    const onConfirm = vi.fn()
    mount(
      <Probe detail={detail} narrow={{ library: 3 }} onConfirm={onConfirm} />,
    )
    rerender(
      <Probe detail={detail} narrow={{ library: 4 }} onConfirm={onConfirm} />,
    )
    await flush(() => old.resolve(answer([V1, V2])))
    act(() => live().attempt('next', 'click'))
    expect(live().bannerState).toEqual({
      kind: 'end-of-series',
      currentShortLabel: 'Vol. 1',
      inSeries: true,
    })
  })
})
