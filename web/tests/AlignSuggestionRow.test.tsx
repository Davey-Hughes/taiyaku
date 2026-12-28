import { act, useLayoutEffect } from 'react'
import { MemoryRouter } from 'react-router'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { AlignSuggestionRow } from '../src/AlignSuggestionRow'
import * as align from '../src/alignSuggestions'
import type { ProposalState } from '../src/curation'
import { clearRuleAsk, peekRuleAsk } from '../src/ruleAsk'
import { ProposalProcessingContext } from '../src/shell'
import { deferred, flush } from './support/async'
import { holdOf } from './support/held'
import { mount, rerender } from './support/mount'

// `screen` and `userEvent` are not dependencies here (`ProposalRow.test.tsx`
// says why), so these tests read the drawn elements through `querySelector`.
vi.mock('../src/alignSuggestions', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/alignSuggestions')>()),
  alignSuggestionDetail: vi.fn(),
  acceptAlignSuggestion: vi.fn(),
  dismissAlignSuggestion: vi.fn(),
  unacceptAlignSuggestion: vi.fn(),
}))

/**
 * Every field differs from the other side's, so a panel that drew one side
 * twice would not draw the same pages and paths as the right one.
 */
const sideA: align.AlignSide = {
  sha256: 'a1'.repeat(32),
  slug: 'kaguya-sama-v01',
  series: 'Kaguya-sama wa Kokurasetai',
  volume: 1,
  volume_end: null,
  key: 'ja',
  kind: 'raw',
  path: '/srv/manga/Kaguya-sama wa Kokurasetai/v01.cbz',
  pages: 210,
  slots: 212,
}

const sideB: align.AlignSide = {
  sha256: 'b2'.repeat(32),
  slug: 'love-is-war-v01',
  series: 'Love Is War',
  volume: 2,
  volume_end: null,
  key: 'en',
  kind: 'official',
  path: '/srv/manga/Love Is War/v02.cbz',
  pages: 198,
  slots: 204,
}

const suggestion: align.AlignSuggestion = {
  id: 369,
  v: 0.7,
  long_paired: 152,
  a: sideA,
  b: sideB,
  decided_at: null,
  in_effect: false,
}

/** The evidence, its preview moving side b into side a's work as `edition`. */
const detail = (edition: string): align.AlignDetail => ({
  suggestion,
  pages: [
    [3, 5],
    [40, 44],
  ],
  preview: {
    moves: [
      {
        path: sideB.path,
        before: { series: sideB.series, work: sideB.slug, edition: 'en' },
        after: { series: sideA.series, work: sideA.slug, edition },
      },
    ],
    reason: null,
  },
})

const sentence = (edition: string) =>
  `Accepting makes Love Is War v02 the ${edition} edition of Kaguya-sama wa Kokurasetai v01.`

const row = ({
  expanded,
  libraryRevision = 0,
  state = 'open',
}: {
  expanded: boolean
  libraryRevision?: number
  state?: ProposalState
}) => (
  <AlignSuggestionRow
    suggestion={suggestion}
    state={state}
    expanded={expanded}
    libraryRevision={libraryRevision}
    onToggle={() => {}}
    onChanged={() => {}}
  />
)

const pageSources = (host: HTMLElement) =>
  [...host.querySelectorAll('.page-pairs img')].map((img) =>
    img.getAttribute('src'),
  )

const acceptButton = (host: HTMLElement) =>
  host.querySelector<HTMLButtonElement>('button.accept')

/** How Accept is held, if at all; `undefined` where none is drawn. */
function acceptHold(host: HTMLElement) {
  const button = acceptButton(host)
  return button === null ? undefined : holdOf(button)
}

/** Opens the row and lets its first answer, `edition`'s preview, land. */
async function openedOnce(edition = 'en'): Promise<HTMLElement> {
  vi.mocked(align.alignSuggestionDetail).mockResolvedValueOnce(detail(edition))
  const host = mount(row({ expanded: true }))
  await flush()
  return host
}

/** Holds the row's next question open, so a test sees what it draws meanwhile. */
function holdNextAnswer() {
  const held = deferred<align.AlignDetail>()
  vi.mocked(align.alignSuggestionDetail).mockReturnValueOnce(held.promise)
  return held
}

describe('AlignSuggestionRow: a reopened row', () => {
  beforeEach(() => {
    vi.mocked(align.alignSuggestionDetail).mockReset()
    vi.mocked(align.acceptAlignSuggestion).mockReset()
  })

  it('draws the pages and sides it was shown before its new answer arrives', async () => {
    const host = await openedOnce()
    const shown = pageSources(host)
    expect(shown).toHaveLength(4)
    expect(shown[0]).toContain(sideA.sha256)
    expect(shown[1]).toContain(sideB.sha256)

    rerender(row({ expanded: false }))
    expect(host.querySelector('.proposal-detail')).toBeNull()

    holdNextAnswer()
    rerender(row({ expanded: true }))
    // It does ask again: the kept answer is drawn, not trusted.
    expect(align.alignSuggestionDetail).toHaveBeenCalledTimes(2)
    expect(host.querySelector('.loading')).toBeNull()
    expect(pageSources(host)).toEqual(shown)
    expect(host.querySelector('.sides')?.textContent).toContain(sideB.path)
  })

  it('offers Accept only once the answer to this opening arrives, and draws that answer', async () => {
    const host = await openedOnce()
    expect(acceptHold(host)).toBe('free')

    rerender(row({ expanded: false }))
    const held = holdNextAnswer()
    rerender(row({ expanded: true }))
    expect(host.querySelector('.consequence')?.textContent).toBe(sentence('en'))
    expect(acceptHold(host)).toBe('held')
    expect(acceptButton(host)?.textContent).toBe('Checking…')
    act(() => acceptButton(host)?.click())
    expect(align.acceptAlignSuggestion).not.toHaveBeenCalled()

    await flush(() => held.resolve(detail('en-digital')))
    expect(acceptHold(host)).toBe('free')
    expect(acceptButton(host)?.textContent).toBe('Accept')
    expect(host.querySelector('.consequence')?.textContent).toBe(
      sentence('en-digital'),
    )
  })

  it('does not draw an answer from before a library update', async () => {
    const host = await openedOnce()
    rerender(row({ expanded: false }))
    rerender(row({ expanded: false, libraryRevision: 1 }))

    holdNextAnswer()
    rerender(row({ expanded: true, libraryRevision: 1 }))
    expect(host.querySelector('.loading')?.textContent).toBe(
      'Reading the evidence…',
    )
    expect(pageSources(host)).toEqual([])
    expect(acceptButton(host)).toBeNull()
  })

  it('has no live Accept in any commit before its new answer', async () => {
    // Read in a parent's layout effect, which runs in the commit that drew the
    // row: `act` lands a counter moved by an effect before it returns, but a
    // browser can paint, and take a press on, the commit before that.
    const live: boolean[] = []
    let host: HTMLElement | undefined
    const Watched = ({ expanded }: { expanded: boolean }) => {
      useLayoutEffect(() => {
        const hold = host === undefined ? undefined : acceptHold(host)
        if (hold !== undefined) live.push(hold === 'free')
      })
      return row({ expanded })
    }
    vi.mocked(align.alignSuggestionDetail).mockResolvedValueOnce(detail('en'))
    host = mount(<Watched expanded />)
    await flush()
    expect(acceptHold(host)).toBe('free')
    rerender(<Watched expanded={false} />)

    // However often the row asks, so a second ask fails nothing by itself.
    const held = deferred<align.AlignDetail>()
    vi.mocked(align.alignSuggestionDetail).mockReturnValue(held.promise)
    live.length = 0
    rerender(<Watched expanded />)
    expect(live).toEqual([false])

    await flush(() => held.resolve(detail('en')))
    expect(acceptHold(host)).toBe('free')
  })

  it('does not draw an answer given for another state', async () => {
    const host = await openedOnce()
    rerender(row({ expanded: false }))
    holdNextAnswer()
    rerender(row({ expanded: true, state: 'dismissed' }))
    expect(host.querySelector('.loading')).not.toBeNull()
    expect(acceptButton(host)).toBeNull()
  })

  it('keeps the pages when asking again fails, with Try again where the preview was', async () => {
    const host = await openedOnce()
    const shown = pageSources(host)
    rerender(row({ expanded: false }))
    vi.mocked(align.alignSuggestionDetail).mockRejectedValueOnce(
      new Error('/api/library/matches/369/suggestion: 500'),
    )
    rerender(row({ expanded: true }))
    await flush()
    expect(pageSources(host)).toEqual(shown)
    expect(host.querySelector('.evidence-failure')).not.toBeNull()
    expect(acceptButton(host)).toBeNull()

    vi.mocked(align.alignSuggestionDetail).mockResolvedValueOnce(detail('en'))
    act(() => host.querySelector<HTMLButtonElement>('button.retry')?.click())
    await flush()
    expect(host.querySelector('.evidence-failure')).toBeNull()
    expect(acceptHold(host)).toBe('free')
  })
})

describe('AlignSuggestionRow: what a decision tells the shell', () => {
  const recordAcceptance = vi.fn()

  /** The row inside the shell's status, which keeps what this tab decided. */
  const kept = (state: ProposalState, over: Partial<align.AlignSuggestion>) => (
    <ProposalProcessingContext
      value={{
        recordAcceptance,
        notice: undefined,
        libraryActivity: [],
        problem: null,
        retryThrough: undefined,
        dismissedReport: undefined,
        dismissReport: () => {},
      }}
    >
      <AlignSuggestionRow
        suggestion={{ ...suggestion, ...over }}
        state={state}
        expanded={state === 'open'}
        onToggle={() => {}}
        onChanged={() => {}}
      />
    </ProposalProcessingContext>
  )

  beforeEach(() => {
    recordAcceptance.mockReset()
    vi.mocked(align.alignSuggestionDetail).mockReset()
    vi.mocked(align.acceptAlignSuggestion).mockReset()
    vi.mocked(align.unacceptAlignSuggestion).mockReset()
  })

  it('is the answered sequence and the title of the volume that moves', async () => {
    vi.mocked(align.alignSuggestionDetail).mockResolvedValue(detail('en'))
    vi.mocked(align.acceptAlignSuggestion).mockResolvedValue({ sequence: 41 })
    const host = mount(kept('open', {}))
    await flush()
    await flush(() => acceptButton(host)?.click())
    expect(align.acceptAlignSuggestion).toHaveBeenCalledWith(369)
    expect(recordAcceptance.mock.calls).toEqual([
      [41, 'Love Is War v02', 'suggestion'],
    ])
  })

  it('says of each accepted row whether it is in effect, and undoes its accept', async () => {
    vi.mocked(align.unacceptAlignSuggestion).mockResolvedValue({ sequence: 42 })
    const effect = (host: HTMLElement) =>
      host.querySelector('.effect')?.textContent
    expect(effect(mount(kept('accepted', {})))).toBe('not in effect')
    const host = mount(kept('accepted', { in_effect: true }))
    expect(effect(host)).toBe('in effect')

    const undo = host.querySelector<HTMLButtonElement>('button.reopen')
    expect(undo?.textContent).toBe('Undo accept')
    await flush(() => undo?.click())
    expect(align.unacceptAlignSuggestion).toHaveBeenCalledWith(369)
    expect(recordAcceptance.mock.calls).toEqual([
      [42, 'Kaguya-sama wa Kokurasetai v01 ⇄ Love Is War v02', 'undo'],
    ])
  })
})

/** The double just under `x`. */
function justUnder(x: number): number {
  const bits = new BigInt64Array(new Float64Array([x]).buffer)
  bits[0] -= 1n
  return new Float64Array(bits.buffer)[0]
}

describe('AlignSuggestionRow: the edition each side is in', () => {
  it('names a stored kind in the word the other screens use', async () => {
    vi.mocked(align.alignSuggestionDetail).mockResolvedValueOnce({
      ...detail('en'),
      suggestion: { ...suggestion, b: { ...sideB, kind: 'fan' } },
    })
    const host = mount(row({ expanded: true }))
    await flush()
    const facts = [...host.querySelectorAll('.side .fact:last-child dd')].map(
      (dd) => dd.textContent,
    )
    expect(facts).toEqual(['ja · raw', 'en · other'])
  })
})

describe('AlignSuggestionRow: V as shown', () => {
  // `suggestions::OPEN_THRESHOLD` on the server: the least V two decimals show
  // as 0.65. A pair it lists must not read 0.64 here, nor one it leaves out
  // read 0.65.
  const THRESHOLD = 0.645

  it.each([
    [THRESHOLD, 'V 0.65'],
    [justUnder(THRESHOLD), 'V 0.64'],
  ])('shows V %s as %s', (v, words) => {
    const host = mount(
      <AlignSuggestionRow
        suggestion={{ ...suggestion, v }}
        state="open"
        expanded={false}
        onToggle={() => {}}
        onChanged={() => {}}
      />,
    )
    expect(justUnder(THRESHOLD)).toBeLessThan(THRESHOLD)
    expect(host.querySelector('.score')?.textContent).toBe(words)
  })
})

describe('AlignSuggestionRow: what an accept cannot apply', () => {
  const line = (over: Partial<align.AlignSuggestion>, state: ProposalState) =>
    mount(
      <AlignSuggestionRow
        suggestion={{ ...suggestion, ...over }}
        state={state}
        expanded={false}
        onToggle={() => {}}
        onChanged={() => {}}
      />,
    )

  it.each([
    ['key-taken', 'cannot apply: edition key taken'],
    ['held-by-rule', 'cannot apply: held by a rule'],
    ['held-by-hand', 'cannot apply: held by hand'],
    ['split', 'cannot apply: kept apart by a Split'],
    ['part-of-a-copy', 'cannot apply: part of a copy in several files'],
  ] as const)('says %s on the collapsed line, after V', (code, words) => {
    const host = line({ cannot_apply: code }, 'open')
    const mark = host.querySelector('.align-line .cannot-apply')
    expect(mark?.textContent).toBe(words)
    expect(
      host
        .querySelector('.align-line .score')
        ?.compareDocumentPosition(mark as Node),
    ).toBe(Node.DOCUMENT_POSITION_FOLLOWING)
  })

  it('says nothing of a pair that applies, nor of a decided one', () => {
    expect(line({}, 'open').querySelector('.cannot-apply')).toBeNull()
    expect(
      line({ cannot_apply: 'key-taken' }, 'dismissed').querySelector(
        '.cannot-apply',
      ),
    ).toBeNull()
  })
})

describe('AlignSuggestionRow: an open row when the library changes', () => {
  beforeEach(() => {
    vi.mocked(align.alignSuggestionDetail).mockReset()
  })

  it('keeps drawing its answer but offers Accept only on the new one', async () => {
    const host = await openedOnce()
    const shown = pageSources(host)
    const held = holdNextAnswer()
    rerender(row({ expanded: true, libraryRevision: 1 }))
    expect(pageSources(host)).toEqual(shown)
    expect(acceptHold(host)).toBe('held')

    await flush(() => held.resolve(detail('en')))
    expect(acceptHold(host)).toBe('free')
  })

  it('draws the answer to its last question, whichever lands last', async () => {
    const first = holdNextAnswer()
    const host = mount(row({ expanded: true }))
    const second = holdNextAnswer()
    rerender(row({ expanded: true, libraryRevision: 1 }))
    await flush(() => second.resolve(detail('en-digital')))
    await flush(() => first.resolve(detail('en')))
    expect(host.querySelector('.consequence')?.textContent).toBe(
      sentence('en-digital'),
    )
    expect(acceptHold(host)).toBe('free')
  })

  it('moves the focus from Accept to the row where the new answer moves nothing', async () => {
    const host = await openedOnce()
    acceptButton(host)?.focus()
    const held = holdNextAnswer()
    rerender(row({ expanded: true, libraryRevision: 1 }))
    expect(document.activeElement).toBe(acceptButton(host))
    await flush(() =>
      held.resolve({
        ...detail('en'),
        preview: { moves: [], reason: 'a Split keeps these files apart' },
      }),
    )
    expect(acceptButton(host)?.disabled).toBe(true)
    expect(document.activeElement).toBe(host.querySelector('.align-line'))
  })
})

describe('AlignSuggestionRow: what the evidence says', () => {
  beforeEach(() => {
    vi.mocked(align.alignSuggestionDetail).mockReset()
    vi.mocked(align.acceptAlignSuggestion).mockReset()
  })

  it('numbers the pages from one, counts them of the longer file, and links each whole', async () => {
    const host = await openedOnce()
    expect(
      [...host.querySelectorAll('.page-pair-numbers')].map(
        (numbers) => numbers.textContent,
      ),
    ).toEqual(['page 4 ⇄ 6', 'page 41 ⇄ 45'])
    expect(host.querySelector('.paired-share')?.textContent).toMatch(
      /^152 of 212 pages pair/,
    )
    const links = [...host.querySelectorAll('.page-pairs a')].map((a) =>
      a.getAttribute('href'),
    )
    expect(links).toHaveLength(4)
    for (const href of links) expect(href).not.toContain('width=')
  })

  it('lists each other file that would follow, by the volume it would be in', async () => {
    const shown = detail('en')
    const moved = (n: number, series: string | null) => ({
      path: `/srv/manga/Love Is War/v0${n}.cbz`,
      before: { series: 'Love Is War', work: `love-v${n}`, edition: 'en' },
      after: {
        series,
        work: `kaguya-new-v${n}`,
        edition: 'en',
        volume: n,
        volume_end: null,
      },
    })
    vi.mocked(align.alignSuggestionDetail).mockResolvedValueOnce({
      ...shown,
      preview: {
        moves: [
          ...(shown.preview?.moves ?? []),
          moved(3, sideA.series),
          moved(4, null),
        ],
        reason: null,
      },
    })
    const host = mount(row({ expanded: true }))
    await flush()
    expect(
      [...host.querySelectorAll('.align-following li')].map(
        (li) => li.textContent,
      ),
    ).toEqual([
      '/srv/manga/Love Is War/v03.cbz to Kaguya-sama wa Kokurasetai v03 · en',
      '/srv/manga/Love Is War/v04.cbz to kaguya-new-v4 · en',
    ])
  })

  it('takes no second press of Accept once the first is answered', async () => {
    vi.mocked(align.acceptAlignSuggestion).mockResolvedValue({ sequence: 1 })
    const host = await openedOnce()
    await flush(() => acceptButton(host)?.click())
    expect(acceptHold(host)).toBe('held')
    await flush(() => acceptButton(host)?.click())
    expect(align.acceptAlignSuggestion).toHaveBeenCalledTimes(1)
  })
})

describe('AlignSuggestionRow: while another derive holds the library', () => {
  const BUSY = 'a library job is running'
  const busy = () =>
    new Error(`/api/library/matches/369/suggestion: 409 ${BUSY}`)
  const asks = () => vi.mocked(align.alignSuggestionDetail).mock.calls.length
  const wait = (ms: number) =>
    flush(() => {
      vi.advanceTimersByTime(ms)
    })
  let hidden: boolean

  beforeEach(() => {
    vi.useFakeTimers()
    hidden = false
    vi.spyOn(document, 'hidden', 'get').mockImplementation(() => hidden)
    vi.mocked(align.alignSuggestionDetail)
      .mockReset()
      .mockImplementation(async () => {
        throw busy()
      })
  })
  afterEach(() => {
    vi.restoreAllMocks()
    vi.useRealTimers()
  })

  const show = (now: boolean) =>
    flush(() => {
      hidden = !now
      document.dispatchEvent(new Event('visibilitychange'))
    })

  it('says why only once it is refused again, and draws the answer when it comes', async () => {
    const host = mount(row({ expanded: true }))
    await flush()
    expect(host.querySelector('.evidence-failure')).toBeNull()
    expect(host.querySelector('.loading')).not.toBeNull()

    await wait(1000)
    expect(asks()).toBe(2)
    expect(host.querySelector('.evidence-failure')?.textContent).toBe(BUSY)

    vi.mocked(align.alignSuggestionDetail).mockResolvedValue(detail('en'))
    await wait(2000)
    expect(host.querySelector('.evidence-failure')).toBeNull()
    expect(acceptHold(host)).toBe('free')
  })

  it('asks half as often each time, down to every 16 seconds', async () => {
    mount(row({ expanded: true }))
    await flush()
    const waits: number[] = []
    for (let n = 0; n < 6; n++) {
      const before = asks()
      let seconds = 0
      while (asks() === before && seconds < 60) {
        await wait(1000)
        seconds += 1
      }
      waits.push(seconds)
    }
    expect(waits).toEqual([1, 2, 4, 8, 16, 16])
  })

  it('does not ask while the page is hidden, and asks once as it is shown', async () => {
    mount(row({ expanded: true }))
    await flush()
    await show(false)
    await wait(60_000)
    expect(asks()).toBe(1)
    await show(true)
    expect(asks()).toBe(2)
    await show(true)
    expect(asks(), 'one listener, spent').toBe(2)
  })

  it('stops for good once it is closed, hidden or not', async () => {
    mount(row({ expanded: true }))
    await flush()
    await show(false)
    await wait(1000)
    rerender(row({ expanded: false }))
    await show(true)
    await wait(60_000)
    expect(asks()).toBe(1)
  })
})

describe('AlignSuggestionRow: a pair the list no longer holds as it stands', () => {
  const CHANGED =
    'This suggestion has changed since this list was read, so there is nothing to answer here.'
  const AT = '2026-12-20T10:00:00Z'
  const onChanged = vi.fn()
  const listed = (state: ProposalState, decided_at: string | null) => (
    <AlignSuggestionRow
      suggestion={{ ...suggestion, decided_at }}
      state={state}
      expanded
      onToggle={() => {}}
      onChanged={onChanged}
    />
  )
  /** The pair as the server has it: open with a preview, else decided. */
  const now = (decided_at: string | null): align.AlignDetail => ({
    ...detail('en'),
    suggestion: { ...suggestion, decided_at },
    ...(decided_at === null ? {} : { preview: null }),
  })

  beforeEach(() => {
    onChanged.mockReset()
    vi.mocked(align.alignSuggestionDetail).mockReset()
    vi.mocked(align.dismissAlignSuggestion).mockReset()
  })

  it.each([
    ['open here and decided there', 'open', null, now(AT)],
    ['accepted here and open there', 'accepted', AT, now(null)],
    [
      'dismissed here and accepted since there',
      'dismissed',
      AT,
      now('2026-12-21T10:00:00Z'),
    ],
  ] as const)(
    'offers the list again, and no Accept: %s',
    async (_, state, at, there) => {
      vi.mocked(align.alignSuggestionDetail).mockResolvedValue(there)
      const host = mount(listed(state, at))
      await flush()
      expect(host.querySelectorAll('.page-pairs li')).toHaveLength(2)
      expect(host.querySelector('.align-unread p')?.textContent).toBe(CHANGED)
      expect(acceptButton(host)).toBeNull()

      const reload = host.querySelector<HTMLButtonElement>(
        '.align-unread button',
      )
      expect(reload?.textContent).toBe('Reload the list')
      await flush(() => reload?.click())
      expect(onChanged).toHaveBeenCalledTimes(1)
      // The list can hold the pair again, and then this row stays.
      expect(align.alignSuggestionDetail).toHaveBeenCalledTimes(2)
    },
  )

  it.each([
    ['open', null],
    ['accepted', AT],
    ['dismissed', AT],
  ] as const)(
    'says nothing of the kind where both agree: %s',
    async (state, at) => {
      vi.mocked(align.alignSuggestionDetail).mockResolvedValue(now(at))
      const host = mount(listed(state, at))
      await flush()
      expect(host.querySelector('.page-pairs')).not.toBeNull()
      expect(host.querySelector('.align-unread')).toBeNull()
      expect(acceptButton(host) !== null).toBe(state === 'open')
    },
  )

  it('offers the list again, not another try, where the pair is gone', async () => {
    vi.mocked(align.alignSuggestionDetail).mockRejectedValue(
      new Error(
        '/api/library/matches/369/suggestion: 404 match 369 is on no align list',
      ),
    )
    const host = mount(listed('open', null))
    await flush()
    expect(host.querySelector('.align-unread p')?.textContent).toBe(CHANGED)
    expect(host.querySelector('.align-unread button')?.textContent).toBe(
      'Reload the list',
    )
  })

  it('has the list read again when a dismissal finds the pair gone', async () => {
    vi.mocked(align.dismissAlignSuggestion).mockRejectedValue(
      new Error('/api/library/matches/369/dismiss: 404 no match 369'),
    )
    const onRefused = vi.fn()
    const host = mount(
      <AlignSuggestionRow
        suggestion={suggestion}
        state="open"
        expanded={false}
        onToggle={() => {}}
        onChanged={onChanged}
        onRefused={onRefused}
      />,
    )
    await flush(() =>
      host.querySelector<HTMLButtonElement>('.dismiss')?.click(),
    )
    expect(onRefused.mock.calls).toEqual([['no match 369']])
  })

  it('moves the focus to the row as the button that asked again goes', async () => {
    vi.mocked(align.alignSuggestionDetail).mockRejectedValueOnce(
      new Error('/api/library/matches/369/suggestion: 500 the store is locked'),
    )
    const host = mount(listed('open', null))
    await flush()
    const again = host.querySelector<HTMLButtonElement>('button.retry')
    expect(again?.textContent).toBe('Try again')
    again?.focus()
    vi.mocked(align.alignSuggestionDetail).mockResolvedValueOnce(now(null))
    await flush(() => again?.click())
    expect(host.querySelector('button.retry')).toBeNull()
    expect(document.activeElement).toBe(host.querySelector('.align-line'))
  })
})

/** A file a refusal names, in `series` volume `n` under `key`. */
const named = (
  series: string,
  n: number,
  key: string,
  path: string,
): align.AlignNamed => ({
  sha256: `${series}-${n}-${key}`.padEnd(64, '0'),
  slug: `${series.toLowerCase().replaceAll(' ', '-')}-v${n}`,
  series,
  volume: n,
  volume_end: null,
  key,
  path,
  root_id: 3,
})

const HOLDER = named('Monster', 13, 'ja', '/lib/Raw/Monster/Monster v13')
const MOVING = named(
  'Monster - Kanzenban',
  13,
  'ja',
  '/lib/Raw/Monster - Kanzenban/Monster - Kanzenban v13',
)
const KEY_TAKEN: Extract<align.AlignBlocked, { kind: 'key-taken' }> = {
  kind: 'key-taken',
  key: 'ja',
  holder: HOLDER,
  moving: MOVING,
  pattern: 'Monster - Kanzenban/',
  suggested_key: 'ja-kanzenban',
  ends_split: null,
  set_series: 'Monster',
  no_series: null,
}

/** The detail of a pair derive refuses, for `blocked`. */
const refusedDetail = (blocked: align.AlignBlocked): align.AlignDetail => ({
  ...detail('en'),
  preview: { moves: [], reason: 'refused', blocked_by: blocked },
})

/** The row open on `blocked`'s refusal, `sameDirectory` others beside it. */
async function openedOn(
  blocked: align.AlignBlocked,
  sameDirectory = 0,
  refused: align.AlignRefusal | undefined = undefined,
) {
  vi.mocked(align.alignSuggestionDetail).mockResolvedValueOnce(
    refusedDetail(blocked),
  )
  const host = mount(
    <MemoryRouter>
      <AlignSuggestionRow
        suggestion={{ ...suggestion, cannot_apply: refused }}
        state="open"
        expanded
        sameDirectory={sameDirectory}
        onToggle={() => {}}
        onChanged={() => {}}
      />
    </MemoryRouter>,
  )
  await flush()
  return host
}

const waysOf = (host: HTMLElement) =>
  [...host.querySelectorAll('.ways-out > li')].map((li) => li.textContent)

const hrefs = (host: HTMLElement) =>
  [...host.querySelectorAll('.blocked-by a')].map((a) => a.getAttribute('href'))

describe('AlignSuggestionRow: a volume an accept leaves empty', () => {
  beforeEach(() => {
    vi.mocked(align.alignSuggestionDetail).mockReset()
  })

  it('warns of places or notes saved in it and still offers the accept', async () => {
    const evidence = detail('en')
    const stranded = [{ series: 'Love Is War', volume: 2, volume_end: null }]
    const preview = {
      ...evidence.preview,
      moves: evidence.preview?.moves ?? [],
    }
    vi.mocked(align.alignSuggestionDetail).mockResolvedValueOnce({
      ...evidence,
      preview: { reason: null, ...preview, stranded },
    })
    const host = mount(row({ expanded: true }))
    await flush()
    expect(host.textContent).toContain(
      'After this, places or notes saved in Love Is War v02 open nothing. Undo accept usually brings them back.',
    )
    expect(acceptHold(host)).toBe('free')
  })

  it('says nothing of places where it leaves none', async () => {
    const host = await openedOnce()
    expect(host.textContent).not.toContain('open nothing')
  })
})

describe('AlignSuggestionRow: an accept whose files would not stay', () => {
  it('withholds Accept and says why', async () => {
    vi.mocked(align.alignSuggestionDetail).mockReset()
    vi.mocked(align.alignSuggestionDetail).mockResolvedValueOnce({
      ...detail('en'),
      preview: { moves: [], reason: 'not shown', moves_again: true },
    })
    const host = mount(row({ expanded: true }))
    await flush()
    expect(host.querySelector('.consequence')?.textContent).toBe(
      'Accepting would make library updates keep moving these files.',
    )
    expect(acceptButton(host)?.disabled).toBe(true)
  })
})

describe('AlignSuggestionRow: what blocks an accept', () => {
  beforeEach(() => {
    vi.mocked(align.alignSuggestionDetail).mockReset()
    clearRuleAsk(peekRuleAsk())
  })

  it('names the file holding a taken key, the volume it is in and the one that would join it', async () => {
    const host = await openedOn(KEY_TAKEN)
    expect(host.querySelector('.blocked-by p')?.textContent).toBe(
      'Monster v13 already has a ja edition: /lib/Raw/Monster/Monster v13. Monster - Kanzenban v13 would be a second.',
    )
    expect(hrefs(host).slice(0, 2)).toEqual([
      '/works/monster-v13',
      '/works/monster---kanzenban-v13',
    ])
  })

  it('offers three ways out of a taken key, two of them rules on the moving file’s directory', async () => {
    const host = await openedOn(KEY_TAKEN, 8)
    expect(waysOf(host)).toEqual([
      'A different edition: give /lib/Raw/Monster - Kanzenban an edition key of its own, ja-kanzenban.Make a rule…',
      'Another copy of the same edition: give /lib/Raw/Monster - Kanzenban the series Monster.Make a rule…',
      'Neither: Dismiss this suggestion.',
    ])
    expect(host.querySelector('.same-directory')?.textContent).toBe(
      '8 other open rows are refused for a file in /lib/Raw/Monster - Kanzenban.',
    )
  })

  it('says of the first way that its rule makes a split title one series again, and of no other', async () => {
    const said = ' This rule makes the runs of X-Force one series again.'
    const split = { ...KEY_TAKEN, ends_split: 'X-Force' }
    expect(waysOf(await openedOn(split))).toEqual([
      `A different edition: give /lib/Raw/Monster - Kanzenban an edition key of its own, ja-kanzenban.${said}Make a rule…`,
      'Another copy of the same edition: give /lib/Raw/Monster - Kanzenban the series Monster.Make a rule…',
      'Neither: Dismiss this suggestion.',
    ])
    const fileAlone = await openedOn({ ...split, pattern: 'Shelf/one.cbz' })
    expect(waysOf(fileAlone)[0]).toContain(
      `ja-kanzenban.${said} If the file is renamed`,
    )
    const none = await openedOn(KEY_TAKEN)
    expect(none.querySelector('.blocked-by')?.textContent).not.toContain('runs')
  })

  it('asks the rule editor for each way’s rule, filled in', async () => {
    const host = await openedOn(KEY_TAKEN)
    const [ownKey, sameEdition] =
      host.querySelectorAll<HTMLAnchorElement>('.make-rule')
    const matching = {
      root_id: 3,
      kind: 'prefix',
      pattern: 'Monster - Kanzenban/',
      match_on: 'path',
    }
    act(() => ownKey.click())
    expect(peekRuleAsk()).toEqual({
      draft: {
        ...matching,
        set_edition_key: 'ja-kanzenban',
        note: 'An edition of its own for Monster - Kanzenban/, from align suggestion m369',
      },
    })
    act(() => sameEdition.click())
    expect(peekRuleAsk()).toEqual({
      draft: {
        ...matching,
        set_series: 'Monster',
        note: 'Another copy of Monster, from align suggestion m369',
      },
    })
    expect(ownKey.getAttribute('href')).toBe('/config/rules')
  })

  it('shows the holder’s title and sets the series the server names', async () => {
    const host = await openedOn({
      ...KEY_TAKEN,
      holder: { ...HOLDER, series: 'Naoki Monster' },
    })
    expect(waysOf(host)[1]).toContain('the series Naoki Monster.')
    act(() => host.querySelectorAll<HTMLAnchorElement>('.make-rule')[1].click())
    expect(peekRuleAsk()).toEqual({
      draft: expect.objectContaining({ set_series: 'Monster' }),
    })
  })

  it('names the file, not its directory, where the rules match it alone', async () => {
    const file = '/lib/Raw/Shelf/Kanzenban v13.cbz'
    const host = await openedOn({
      ...KEY_TAKEN,
      moving: { ...MOVING, path: file },
      pattern: 'Shelf/Kanzenban v13.cbz',
    })
    expect(waysOf(host).slice(0, 2)).toEqual([
      `A different edition: give ${file} an edition key of its own, ja-kanzenban. If the file is renamed and the rule is not, the volume can show it as two editions, and this pair is on no list.Make a rule…`,
      `Another copy of the same edition: give ${file} the series Monster.Make a rule…`,
    ])
    // Of both rules, so nothing here may be true of the first alone.
    expect(host.querySelector('.file-alone')?.textContent).toBe(
      'A rule here matches that file alone, as one on its directory could cover other editions. It stops applying if the file is renamed, so change the rule with the name.',
    )
    act(() => host.querySelector<HTMLAnchorElement>('.make-rule')?.click())
    expect(peekRuleAsk()).toEqual({
      draft: expect.objectContaining({ pattern: 'Shelf/Kanzenban v13.cbz' }),
    })
  })

  it('says nothing of a file alone where the rules match its directory', async () => {
    const host = await openedOn(KEY_TAKEN)
    expect(host.querySelector('.file-alone')).toBeNull()
  })

  it.each([
    ['no pattern reaches its files alone', { pattern: null }],
    ['no directory holds it now', { moving: { ...MOVING, root_id: null } }],
  ])('offers no rule where %s, and says so', async (_, over) => {
    const host = await openedOn({ ...KEY_TAKEN, ...over })
    expect(waysOf(host)).toEqual([
      "A different edition: no rule is offered, as none matches this edition's files and no others.",
      "Another copy of the same edition: no rule is offered, as none matches this edition's files and no others.",
      'Neither: Dismiss this suggestion.',
    ])
    expect(host.querySelector('.make-rule')).toBeNull()
  })

  it.each([
    ['volume', 'the two files’ names give different volumes'],
    [
      'holder',
      'the file holding the key has a name that gives another series or volume than the one it is in',
    ],
    ['moving', 'would take a file out of Monster - Kanzenban v13 that a join'],
    ['others', 'also move other files under /lib/Raw/Monster - Kanzenban, and'],
    [
      'unmatched',
      'also take a file it does not match out of the volume it is in',
    ],
    [
      'waiting',
      'a new or changed file has still to be read, so what the rule would move is not known yet.',
    ],
    ['hand', "an admin's hand value holds Monster - Kanzenban v13"],
  ] as const)(
    'offers a key of its own alone where no series would make a copy: %s',
    async (no_series, why) => {
      const host = await openedOn({ ...KEY_TAKEN, set_series: null, no_series })
      const [ownKey, copy] = waysOf(host)
      expect(ownKey).toContain('ja-kanzenban.Make a rule…')
      expect(copy).toContain(why)
      expect(host.querySelectorAll('.make-rule')).toHaveLength(1)
    },
  )

  it.each([
    ['others', 'Monster - Kanzenban/', true],
    ['unmatched', 'Monster - Kanzenban/', true],
    ['unmatched', 'Monster - Kanzenban/Monster - Kanzenban v13', false],
    ['moving', 'Monster - Kanzenban/', false],
  ] as const)(
    'says a rule for the file alone can be written where that is another rule: %s on %s',
    async (no_series, pattern, said) => {
      const host = await openedOn({
        ...KEY_TAKEN,
        set_series: null,
        no_series,
        pattern,
      })
      expect(
        waysOf(host)[1]?.includes(
          'a rule for this file alone can be written by hand',
        ),
      ).toBe(said)
    },
  )

  it('leaves the draft out of a press that opens another tab', async () => {
    const host = await openedOn(KEY_TAKEN)
    const link = host.querySelector<HTMLAnchorElement>('.make-rule')
    for (const key of ['ctrlKey', 'metaKey', 'shiftKey', 'altKey']) {
      act(() => {
        link?.dispatchEvent(
          new MouseEvent('click', {
            bubbles: true,
            cancelable: true,
            [key]: true,
          }),
        )
      })
      expect(peekRuleAsk(), key).toBeUndefined()
    }
    act(() => link?.click())
    expect(peekRuleAsk()).toBeDefined()
  })

  it('names a file the library no longer holds in words, with no link', async () => {
    const host = await openedOn({
      ...KEY_TAKEN,
      holder: { ...HOLDER, slug: '', series: '', path: '', volume: null },
    })
    expect(host.querySelector('.blocked-by p')?.textContent).toBe(
      'a volume the library no longer holds already has a ja edition: a file the library no longer holds. Monster - Kanzenban v13 would be a second.',
    )
    expect(hrefs(host)[0]).toBe('/works/monster---kanzenban-v13')
  })

  it('has no live Accept on a refused pair, however fresh its answer', async () => {
    const host = await openedOn(KEY_TAKEN, 0, 'key-taken')
    expect(acceptButton(host)?.textContent).toBe('Accept')
    expect(acceptButton(host)?.disabled).toBe(true)
  })

  it.each<[string, align.AlignBlocked, string, string[]]>([
    [
      'held by a rule',
      {
        kind: 'held-by-rule',
        file: MOVING,
        rule: {
          id: 12,
          kind: 'prefix',
          pattern: 'Monster - Kanzenban/',
          set_series: 'Monster - Kanzenban',
        },
      },
      'A rule holds /lib/Raw/Monster - Kanzenban/Monster - Kanzenban v13 in the series Monster - Kanzenban: prefix Monster - Kanzenban/. Open the rule',
      ['/config/rules'],
    ],
    [
      'held by hand',
      {
        kind: 'held-by-hand',
        file: MOVING,
        hand: { title: null, volume: 13, series: 'Monster - Kanzenban' },
      },
      "Monster - Kanzenban v13 is held where it is by an admin's hand value: series Monster - Kanzenban, volume 13.",
      ['/works/monster---kanzenban-v13'],
    ],
    [
      'a Split',
      { kind: 'split', files: [HOLDER, MOVING], pair: 40 },
      'An admin split Monster v13 (/lib/Raw/Monster/Monster v13) from Monster - Kanzenban v13 (/lib/Raw/Monster - Kanzenban/Monster - Kanzenban v13).',
      ['/works/monster-v13', '/works/monster---kanzenban-v13'],
    ],
    [
      'a part of a copy',
      { kind: 'part-of-a-copy', part: MOVING, copy: [MOVING, HOLDER] },
      'is one file of a copy in several, in Monster - Kanzenban v13, which joins only whole:',
      ['/works/monster---kanzenban-v13'],
    ],
  ])(
    'names what %s blocks it with, and offers no way out',
    async (_, blocked, words, links) => {
      const host = await openedOn(blocked, 8)
      expect(host.querySelector('.blocked-by p')?.textContent).toContain(words)
      expect(hrefs(host)).toEqual(links)
      expect(host.querySelector('.ways-out')).toBeNull()
      expect(host.querySelector('.make-rule')).toBeNull()
    },
  )
})

describe('refusedBeside', () => {
  const row = (id: number, blocked_in: string | null, refused = true) => ({
    ...suggestion,
    id,
    blocked_in,
    cannot_apply: refused ? ('key-taken' as const) : undefined,
  })

  it('counts the other rows refused for a file in one directory', () => {
    const list = [
      row(1, '/lib/Raw/K'),
      row(2, '/lib/Raw/K'),
      row(3, '/lib/Raw/Other'),
      row(4, '/lib/Raw/K', false),
      row(5, '/lib/Raw/K'),
    ]
    expect(list.map((one) => align.refusedBeside(list, one))).toEqual([
      2, 2, 0, 0, 2,
    ])
  })
})
