import { act } from 'react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import * as align from '../src/alignSuggestions'
import * as curation from '../src/curation'
import { WAIT_DRAWN_AFTER_MS } from '../src/hooks'
import { OPEN_PROPOSALS } from '../src/pageReads'
import { Proposals } from '../src/Proposals'
import { askScanFeed, useScanFeed } from '../src/scanFeed'
import { usePage } from '../src/usePage'
import { deferred, flush, land } from './support/async'
import { typeInto } from './support/input'
import { mount } from './support/mount'
import { serveFeed } from './support/scanFeed'

// Following `Series.test.tsx`'s `vi.mock` shape. `screen`/`userEvent` are not
// used here — this repo has no `@testing-library/*` dependency at all
// (`support/mount.ts`'s own doc comment says why: a second mounting API earns
// nothing over the `querySelector`/`act` lines already working here), so the
// interactions below drive real DOM elements and events the way every other
// component test in this tree does.
//
// **Every route this screen can reach, not only the one it calls itself.**
// Without a mock for the rows' `proposalDetail` and `dismissProposal`, they
// would be the *real* functions calling the real global `fetch`: jsdom
// inherits Node's undici, and `/api/library/proposals/1` is a relative URL
// undici rejects with `TypeError: Failed to parse URL` before a socket opens.
// A test such as the one that shows a row its own evidence would then assert
// against a failed load, and the day anything binds `fetch` to jsdom's window
// it would become a real request out of a unit test. A screen's mock has to
// cover what the components it mounts call.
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
  dismissAlignSuggestion: vi.fn(),
  reopenAlignSuggestion: vi.fn(),
  alignSuggestionDetail: vi.fn(),
}))

const proposal = (
  over: Partial<curation.ListedProposal> = {},
): curation.ListedProposal => ({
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
  ...over,
})

/** A side with nothing in it: this file's tests are about the list, not the panel. */
const side = (title: string): curation.Side => ({
  series_id: 1,
  title,
  directories: [],
  volume_count: 0,
  volumes: [],
  root_name: null,
  first_volume: null,
})

/**
 * The evidence a row's own request answers with, built from the row.
 *
 * The panel is `ProposalRow.test.tsx`'s subject; what this file needs is an
 * answer that renders *something* per row, so a test about which row is open
 * is not silently a test about a failed load.
 */
const evidenceFor = (p: curation.ListedProposal): curation.Detail => ({
  proposal: p,
  subject: side(p.subject_title),
  target: p.target_title === null ? null : side(p.target_title),
  reasons: [],
  rule: null,
})

/** Give the row a valid offer and let the form's first preview land. */
async function openDraft(host: HTMLElement, row: curation.ListedProposal) {
  vi.mocked(curation.proposalDetail).mockResolvedValue({
    ...evidenceFor(row),
    rule: {
      kind: 'prefix',
      pattern: 'Publisher/Go-Toubun no Hanayome - Full Color Edition/',
      root_id: 1,
      match_on: 'path',
      set_series: row.target_title,
      set_edition_key: 'full-color',
      set_kind: 'official',
      set_language: null,
      note: '',
    },
  })
  vi.mocked(curation.resolution).mockResolvedValue({
    also_resolves: [],
    collateral: [],
    targets_reached: [],
    entries_matched: 15,
    subject_reached: true,
    works_moved: 14,
  })
  const disclosure = host.querySelector<HTMLButtonElement>('.disclosure')
  if (!disclosure) throw new Error('no proposal rendered')
  await click(disclosure)
  await act(async () => vi.advanceTimersByTimeAsync(300))
  const pattern = host.querySelector<HTMLInputElement>(
    'input[aria-label="Pattern"]',
  )
  const accept = host.querySelector<HTMLButtonElement>('button.accept')
  if (!pattern || !accept) throw new Error('no form rendered')
  expect(accept.disabled).toBe(false)
  return { pattern, accept }
}

/** Mount and let the initial fetch settle — two flushes, as `Series.test.tsx` explains. */
async function settle(): Promise<HTMLElement> {
  let host: HTMLElement | undefined
  await act(async () => {
    host = mount(<Proposals />)
    await Promise.resolve()
    await Promise.resolve()
  })
  if (!host) throw new Error('nothing mounted')
  return host
}

const click = async (el: Element) => {
  await act(async () => {
    ;(el as HTMLElement).click()
    await Promise.resolve()
    await Promise.resolve()
  })
}

/** The one control that reveals weak proposals, by class rather than by label. */
function weakBox(host: HTMLElement): HTMLInputElement {
  const box = host.querySelector<HTMLInputElement>(
    '.weak-check input[type="checkbox"]',
  )
  if (!box) throw new Error('no weak-proposals control rendered')
  return box
}

/** The state control's buttons, in order. */
const stateButtons = (host: HTMLElement) => [
  ...host.querySelectorAll<HTMLElement>('.proposal-states button.state'),
]

const stateButton = (host: HTMLElement, label: string): HTMLElement => {
  const found = stateButtons(host).find((b) => b.textContent === label)
  if (!found) throw new Error(`no state control labelled ${label}`)
  return found
}

/** A sibling `OPEN_PROPOSALS` subscriber standing in for `Shell`'s badge. */
function openCountBadge() {
  function Badge() {
    const {
      answers: [openInbox],
    } = usePage<[curation.Inbox]>([OPEN_PROPOSALS])
    return (
      <span data-testid="badge">
        {openInbox === undefined ? '' : curation.inboxTotal(openInbox.counts)}
      </span>
    )
  }
  return <Badge />
}

/**
 * The filter object the most recent `listProposals` call carried.
 *
 * Reads `.mock.calls` directly rather than going through
 * `toHaveBeenLastCalledWith`, so the object can be handed to `toEqual`
 * *whole*. Reading it whole is the point: the kind tabs and the score
 * threshold are two independent filters, and a tab that also moved the
 * threshold — or a toggle that also cleared the kind — passes any assertion
 * that inspects the one field the click was about. Only comparing every
 * field the screen sends can tell those apart.
 */
function lastCall(): curation.ProposalsFilter {
  const calls = vi.mocked(curation.listProposals).mock.calls
  const last = calls.at(-1)
  if (last === undefined || last[0] === undefined) {
    throw new Error('listProposals was never called')
  }
  return last[0]
}

describe('Proposals', () => {
  // Several tests here read `.mock.calls` directly (`lastCall()`), and a call
  // left over from a previous test would let a broken implementation pass by
  // finding someone else's correct call instead of making its own.
  beforeEach(() => {
    vi.clearAllMocks()
    vi.mocked(curation.listProposals).mockReset()
    vi.mocked(curation.proposalDetail).mockResolvedValue(
      evidenceFor(proposal()),
    )
    vi.mocked(curation.dismissProposal).mockResolvedValue(undefined)
    vi.mocked(curation.reopenProposal).mockResolvedValue(undefined)
  })

  afterEach(() => {
    vi.useRealTimers()
  })

  it('draws only the title until the first answer lands, and shows Loading… only after 200 ms', async () => {
    vi.useFakeTimers()
    const pending = deferred<curation.Inbox>()
    vi.mocked(curation.listProposals).mockReturnValueOnce(pending.promise)

    const host = mount(<Proposals />)
    expect(host.querySelector('h1')?.textContent).toBe('Proposals')
    expect(host.querySelector('.proposal-tabs')).toBeNull()
    expect(host.querySelector('ul.proposal-list')).toBeNull()
    expect(host.querySelector('section.empty')).toBeNull()
    expect(host.querySelector('[role="status"]')).toBeNull()

    await act(async () => vi.advanceTimersByTimeAsync(WAIT_DRAWN_AFTER_MS - 1))
    expect(host.querySelector('[role="status"]')).toBeNull()

    await act(async () => vi.advanceTimersByTimeAsync(1))
    expect(host.querySelector('[role="status"]')?.textContent).toBe('Loading…')
    expect(host.querySelector('h1')?.textContent).toBe('Proposals')
    expect(host.querySelector('.proposal-tabs')).toBeNull()
    expect(host.querySelector('ul.proposal-list')).toBeNull()
    expect(host.querySelector('section.empty')).toBeNull()

    await flush(() =>
      pending.resolve({ proposals: [proposal()], counts: { 'edition-of': 1 } }),
    )
    expect(host.querySelector('[role="status"]')).toBeNull()
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 1 open')
    expect(host.querySelector('.proposal-tabs')).not.toBeNull()
    expect(host.querySelector('ul.proposal-list')).not.toBeNull()
  })

  it('refresh preserves active draft', async () => {
    vi.useFakeTimers()
    const feed = serveFeed({ ended: 0, libraries: [], jobs: [] })
    function InboxWithFeed() {
      useScanFeed()
      return <Proposals />
    }
    const row = proposal()
    const kept = { proposals: [row], counts: { 'edition-of': 1 } }
    const gone = { proposals: [], counts: {} }
    const list = vi.mocked(curation.listProposals).mockResolvedValue(kept)
    const host = mount(<InboxWithFeed />)
    await flush()
    await click(weakBox(host))
    const { pattern, accept } = await openDraft(host, row)
    pattern.focus()
    await typeInto(pattern, 'Publisher/')
    await act(async () => vi.advanceTimersByTimeAsync(300))
    expect(accept.disabled).toBe(false)

    const stale = deferred<curation.Inbox>()
    list.mockReturnValueOnce(stale.promise)
    const end = async (ended: number) => {
      feed.answer({ ended, libraries: [], jobs: [] })
      await act(async () => {
        await askScanFeed()
      })
    }
    await end(1)
    expect(accept.disabled).toBe(true)
    list.mockResolvedValueOnce({
      proposals: [{ ...row, subject_title: 'Go-Toubun — Full Color' }],
      counts: { 'edition-of': 1 },
    })
    await end(2)
    expect(host.querySelector('.disclosure')?.textContent).toContain(
      'Go-Toubun — Full Color',
    )
    await flush(() => stale.resolve(gone))
    expect(document.activeElement).toBe(pattern)
    expect(pattern.value).toBe('Publisher/')
    expect(weakBox(host).checked).toBe(true)
    expect(lastCall()).toEqual({ state: 'open', kind: undefined, min_score: 0 })
    await act(async () => vi.advanceTimersByTimeAsync(300))
    expect(accept.disabled).toBe(false)
    expect(curation.resolution).toHaveBeenLastCalledWith(
      1,
      expect.objectContaining({ pattern: 'Publisher/' }),
    )

    list.mockResolvedValueOnce(gone)
    await end(3)
    expect(host.querySelector('.proposal-detail')).toBeNull()
    await end(4)
    expect(
      host.querySelector('.disclosure')?.getAttribute('aria-expanded'),
    ).toBe('false')
    expect(host.querySelector('.proposal-detail')).toBeNull()
  })

  it('keeps an acknowledged form disabled when the list reload fails', async () => {
    vi.useFakeTimers()
    const row = proposal()
    vi.mocked(curation.listProposals)
      .mockResolvedValueOnce({ proposals: [row], counts: { 'edition-of': 1 } })
      .mockRejectedValueOnce(new Error('list reload failed'))
    const acknowledgement = { rule_id: 91, sequence: 1 }
    vi.mocked(curation.acceptProposal).mockResolvedValue(acknowledgement)
    const host = await settle()
    const { accept } = await openDraft(host, row)

    await click(accept)
    expect(host.querySelector('[role="alert"]')?.textContent).toBe(
      'list reload failed',
    )
    expect(host.querySelector('button.accept')).toBe(accept)
    expect(accept.disabled).toBe(true)
    await click(accept)
    expect(curation.acceptProposal).toHaveBeenCalledTimes(1)
  })

  it('gives every row its own proposal, not the first one three times', async () => {
    // Three rows differing in all three fields a line draws. A fixture whose
    // rows agreed could not tell "each row reads its own proposal" apart from
    // "every row reads `proposals[0]`", and neither of those apart from "the
    // line renders nothing at all": a test that counted `<li>`s and read only
    // their class would pass all three.
    //
    // Scores 2, 1 and 0 straddle `strength`'s own boundary (>= 2), so the
    // strength column is not constant either.
    //
    // **The titles are what a collapsed row says it is**, and the three rows
    // carry three different pairs of them. The third row has no target at
    // all, so its arrow line must be
    // absent rather than reading `↳ an edition of null`.
    vi.mocked(curation.listProposals).mockResolvedValue({
      proposals: [
        proposal({
          id: 1,
          kind: 'edition-of',
          subject_title: 'Go-Toubun no Hanayome - Full Color Edition',
          target_title: 'Go-Toubun no Hanayome',
          score: 2,
        }),
        proposal({
          id: 2,
          kind: 'same-series',
          subject_title: 'Alt Title For GTNH',
          target_title: 'Kobayashi-san Chi no Meidoragon',
          score: 1,
        }),
        proposal({
          id: 3,
          kind: 'align',
          subject_title: 'Sousou no Frieren - Alt Translated',
          target_title: null,
          score: 0,
        }),
      ],
      counts: { 'edition-of': 1, 'same-series': 1, align: 1 },
    })

    const host = await settle()

    expect(host.textContent).toContain('3 open')
    const rows = [...host.querySelectorAll('li')]
    expect(rows).toHaveLength(3)
    const column = (selector: string) =>
      rows.map((li) => li.querySelector(selector)?.textContent)
    expect(column('.kind')).toEqual(['Edition Of', 'Same Series', 'Align'])
    expect(column('.subject')).toEqual([
      'Go-Toubun no Hanayome - Full Color Edition',
      'Alt Title For GTNH',
      'Sousou no Frieren - Alt Translated',
    ])
    // The whole line, relation word included: the phrase is a claim about
    // the two series and differs by kind, so a row that printed one fixed
    // word — or the subject's title twice — reads identically to this one
    // against a fixture of a single kind.
    expect(column('.arrow')).toEqual([
      '↳ an edition of Go-Toubun no Hanayome',
      '↳ the same series as Kobayashi-san Chi no Meidoragon',
      undefined,
    ])
    expect(column('.score')).toEqual(['strong', 'maybe', 'weak'])
    expect(rows.map((li) => li.className)).toEqual(['strong', 'maybe', 'weak'])
  })

  it('asks for the open state at the default score threshold on the very first request', async () => {
    // Distinct from "keeps a weak proposal reachable" below: a mutation that
    // always sent `min_score: 0` regardless of `showWeak` would still pass
    // that test's post-click assertion, since 0 is what it checks for either
    // way. Only the *first* call, taken before any click, tells "defaults to
    // 1" apart from "always 0". `state: 'open'` is the default the state
    // control starts from (O72) — dropping it entirely would ask the server
    // for every state, not just open ones, and only the first call, before
    // any control is touched, can see which state the screen lands on.
    //
    // The whole object, including `kind: undefined`: an inbox that opened
    // pre-filtered to one kind is a real defect and reads identically to a
    // correct one through `objectContaining`.
    vi.mocked(curation.listProposals).mockResolvedValue({
      proposals: [],
      counts: {},
    })

    await settle()

    expect(lastCall()).toEqual({
      state: 'open',
      kind: undefined,
      min_score: 1,
    })
  })

  it('filters by kind through the tabs, each reading its own kind rather than a fixed one', async () => {
    // Two kinds with different counts (29 and 6, not equal) — a tab reading
    // the wrong key, or every tab reading the same key, would be caught by
    // checking both labels below rather than only the one that gets clicked.
    vi.mocked(curation.listProposals).mockResolvedValue({
      proposals: [proposal({ id: 1 })],
      counts: { 'edition-of': 29, 'same-series': 6 },
    })
    const host = await settle()

    // The header counts the *inbox*, not the rows currently listed. In this
    // fixture the two differ — 35 against a list of one — so it can tell
    // them apart, and with a kind tab selected they differ at runtime on
    // every screen.
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 35 open')

    // The kind row is one-of-N and wears the tab look; the state row is the
    // coarser filter and keeps pills; the threshold is neither and sits
    // outside both (O150, spec §12.3). jsdom computes no styles, so what a
    // test here can hold is that the three are three different elements —
    // `admin-proposals.css.test.ts` holds that they are drawn differently.
    expect(host.querySelector('.proposal-tabs')).not.toBeNull()
    // `.weak-toggle` is not in the app, so this line is a name guard: it is
    // the only thing here that would catch the old pill being reintroduced
    // under its old name, which the `input` line below cannot, a `<button>`
    // not being an `<input>`.
    expect(host.querySelector('.proposal-tabs .weak-toggle')).toBeNull()
    expect(host.querySelector('.proposal-tabs input')).toBeNull()
    expect(
      host.querySelector('.weak-check input[type="checkbox"]'),
    ).not.toBeNull()

    const tabs = [...host.querySelectorAll('.proposal-tabs button.tab')]
    const editionTab = tabs.find((b) =>
      /Edition Of 29/.test(b.textContent ?? ''),
    )
    const sameSeriesTab = tabs.find((b) =>
      /Same Series 6/.test(b.textContent ?? ''),
    )
    const allTab = tabs.find((b) => /^All/.test(b.textContent ?? ''))
    if (!editionTab) throw new Error('no "Edition Of 29" tab rendered')
    if (!sameSeriesTab) throw new Error('no "Same Series 6" tab rendered')
    if (!allTab) throw new Error('no "All" tab rendered')
    // The exact text, not just a substring match: catches the total being
    // computed some way other than a sum over every kind's own count (a
    // count of keys, or the largest single count, would both still contain
    // "All" and both disagree with 35 here).
    expect(allTab.textContent).toBe('All 35')

    // The whole filter object rather than `.kind` alone: a tab that also
    // dropped the threshold to 0 on its way past is exactly the kind of
    // coupling a one-field assertion cannot see.
    await click(sameSeriesTab)
    expect(lastCall()).toEqual({
      state: 'open',
      kind: 'same-series',
      min_score: 1,
    })
    expect(sameSeriesTab.getAttribute('aria-pressed')).toBe('true')
    expect(editionTab.getAttribute('aria-pressed')).toBe('false')
    expect(allTab.getAttribute('aria-pressed')).toBe('false')

    // Clicking a *different* tab afterwards must change the argument, not
    // just append to it — a fixture that only ever clicked one kind could
    // not tell "reads this tab's kind" apart from "always sends this one
    // kind".
    await click(editionTab)
    expect(lastCall()).toEqual({
      state: 'open',
      kind: 'edition-of',
      min_score: 1,
    })
    expect(editionTab.getAttribute('aria-pressed')).toBe('true')
    expect(sameSeriesTab.getAttribute('aria-pressed')).toBe('false')
    expect(allTab.getAttribute('aria-pressed')).toBe('false')

    // "All" clears the filter rather than sticking to the last kind clicked.
    await click(allTab)
    expect(lastCall()).toEqual({
      state: 'open',
      kind: undefined,
      min_score: 1,
    })
    expect(allTab.getAttribute('aria-pressed')).toBe('true')
    expect(editionTab.getAttribute('aria-pressed')).toBe('false')
  })

  it('keeps a weak proposal reachable behind the threshold, without disturbing the kind filter', async () => {
    // C3 §4: the pattern-level control is a score threshold, not a
    // suppression list — "a dismissal you disagree with later is a thing you
    // have to be able to find", and so is a proposal the threshold is
    // currently hiding.
    //
    // Non-empty `counts`: with `counts: {}` no kind tab renders at all, so a
    // threshold toggle that also cleared the kind would have nothing to clear
    // and the coupling would be unobservable. A kind is selected first here
    // for exactly that reason.
    vi.mocked(curation.listProposals).mockResolvedValue({
      proposals: [],
      counts: { 'edition-of': 29, 'same-series': 6 },
    })
    const host = await settle()

    const editionTab = [
      ...host.querySelectorAll('.proposal-tabs button.tab'),
    ].find((b) => /Edition Of 29/.test(b.textContent ?? ''))
    if (!editionTab) throw new Error('no "Edition Of 29" tab rendered')
    await click(editionTab)

    const weak = weakBox(host)
    expect(weak.checked).toBe(false)
    // The label is stable — asserted once, because a label that changed under
    // a state also drawn would be the defect (O150).
    expect(weak.closest('label')?.textContent?.trim()).toBe(
      'Show weak proposals',
    )

    await click(weak)
    expect(lastCall()).toEqual({
      state: 'open',
      kind: 'edition-of',
      min_score: 0,
    })
    expect(weak.checked).toBe(true)

    // A real toggle, not a one-way switch a fixture that clicked only once
    // could not tell apart from this: pressing it again must go back to the
    // default threshold — and must still not touch the kind.
    await click(weak)
    expect(lastCall()).toEqual({
      state: 'open',
      kind: 'edition-of',
      min_score: 1,
    })
    expect(weak.checked).toBe(false)
  })

  it('expands one row at a time, and shows that row its own evidence', async () => {
    // Each row's evidence answers from its own id, so "the second row's own
    // panel" is a thing this fixture can be wrong about — and the panel it
    // reads below is a real one: `proposalDetail` is mocked here, so it does
    // not reach the global `fetch` and reject. See this file's `vi.mock` for
    // the whole of that.
    const rowsIn = [
      proposal({ id: 1, subject_title: 'first subject' }),
      proposal({ id: 2, subject_title: 'second subject' }),
    ]
    vi.mocked(curation.listProposals).mockResolvedValue({
      proposals: rowsIn,
      counts: { 'edition-of': 2 },
    })
    vi.mocked(curation.proposalDetail).mockImplementation((id) => {
      const found = rowsIn.find((p) => p.id === id)
      if (!found) throw new Error(`no fixture proposal ${id}`)
      return Promise.resolve(evidenceFor(found))
    })
    const host = await settle()

    const rows = [...host.querySelectorAll('li')]
    expect(rows).toHaveLength(2)
    // The disclosure control *inside* the collapsed line, not the line
    // itself. The line is a plain element precisely so Dismiss or Reopen
    // can sit in it beside this button — an interactive descendant of a
    // `<button>` is invalid HTML.
    const buttons = rows.map((li) => li.querySelector('.row button.disclosure'))
    const [firstButton, secondButton] = buttons
    if (!firstButton || !secondButton) {
      throw new Error('row disclosure control missing')
    }
    // By class, not by `<p>` position: the panel's paragraph order is
    // `ProposalRow`'s business and a test here that depended on it would
    // fail for a change that had nothing to do with which row is open.
    const evidence = (i: number) =>
      rows[i]?.querySelector('.proposal-detail .side-title')?.textContent

    await click(firstButton)
    expect(evidence(0)).toBe('first subject')
    expect(rows[1]?.querySelector('.proposal-detail')).toBeNull()
    expect(firstButton.getAttribute('aria-expanded')).toBe('true')
    expect(secondButton.getAttribute('aria-expanded')).toBe('false')

    // Opening the second row must close the first — "one row expanded at a
    // time", not "every row opened stays open" — and the panel it opens must
    // be the second row's own, not the first row's shown twice.
    await click(secondButton)
    expect(rows[0]?.querySelector('.proposal-detail')).toBeNull()
    expect(evidence(1)).toBe('second subject')
    expect(firstButton.getAttribute('aria-expanded')).toBe('false')
    expect(secondButton.getAttribute('aria-expanded')).toBe('true')

    // And pressing the open row's own button again closes it.
    await click(secondButton)
    expect(rows[1]?.querySelector('.proposal-detail')).toBeNull()
    expect(secondButton.getAttribute('aria-expanded')).toBe('false')
  })

  it('re-reads the inbox when a row dismisses its own proposal', async () => {
    // **The seam between the row and the screen.** `ProposalRow.test.tsx`
    // proves a row calls `onChanged` after a dismissal; the test below proves
    // `reload` re-fetches. Neither sees the wiring between them: replacing
    // `onChanged={reload}` in `Proposals.tsx` with `() => {}` would leave the
    // list and every tab count stale after every dismissal, which is the
    // exact defect the reload counter exists to prevent.
    //
    // It has to live in this file: `Proposals` is what hands a row its
    // `onChanged`, so this is the only place both halves are on screen at
    // once. The counts move as well as the rows — a re-fetch that replaced
    // the list but not the counts would leave the header reading 2.
    vi.mocked(curation.listProposals)
      .mockResolvedValueOnce({
        proposals: [proposal({ id: 1 }), proposal({ id: 2 })],
        counts: { 'edition-of': 2 },
      })
      .mockResolvedValue({
        proposals: [proposal({ id: 2 })],
        counts: { 'edition-of': 1 },
      })

    const host = await settle()
    expect(host.querySelectorAll('li')).toHaveLength(2)
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 2 open')

    const dismiss = host.querySelector('li button.dismiss')
    if (!dismiss) throw new Error('no dismiss control rendered')
    await click(dismiss)

    // The row dismissed its own proposal, and the screen asked again.
    expect(curation.dismissProposal).toHaveBeenCalledWith(1)
    expect(curation.listProposals).toHaveBeenCalledTimes(2)
    expect(host.querySelectorAll('li')).toHaveLength(1)
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 1 open')
  })

  it('tells the chrome to re-count when a write moves the inbox', async () => {
    // **The sidebar's badge and this screen's header are the same number, on
    // screen together.** `Shell` and this screen share `OPEN_PROPOSALS` in
    // the read store, so dismissing a proposal invalidates and updates both
    // without context plumbing.
    vi.mocked(curation.listProposals)
      .mockResolvedValueOnce({
        proposals: [proposal({ id: 1 }), proposal({ id: 2 })],
        counts: { 'edition-of': 2 },
      })
      .mockResolvedValue({
        proposals: [proposal({ id: 2 })],
        counts: { 'edition-of': 1 },
      })

    let host: HTMLElement | undefined
    await act(async () => {
      host = mount(
        <>
          {openCountBadge()}
          <Proposals />
        </>,
      )
      await Promise.resolve()
      await Promise.resolve()
    })
    if (!host) throw new Error('nothing mounted')

    expect(host.querySelector('[data-testid="badge"]')?.textContent).toBe('2')

    const dismiss = host.querySelector('li button.dismiss')
    if (!dismiss) throw new Error('no dismiss control rendered')
    await click(dismiss)

    expect(host.querySelector('[data-testid="badge"]')?.textContent).toBe('1')
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 1 open')
  })

  it('re-asks on demand, and clears the failure once an answer arrives', async () => {
    // The reload seam. Accepting or dismissing a proposal changes both the
    // list and the counts, and an effect keyed on the filters alone would
    // show neither until a filter was touched — so the effect carries a
    // reload counter and `Retry` is its first caller.
    //
    // Two failures before the success, and two clicks: one click cannot tell
    // a counter that increments from one that is assigned a constant, since
    // both move the state the first time and only the second click asks the
    // difference. The failure text changes between them so the second
    // request is visible rather than merely assumed.
    vi.mocked(curation.listProposals)
      .mockRejectedValueOnce(new Error('/api/library/proposals: 500'))
      .mockRejectedValueOnce(new Error('/api/library/proposals: 503'))
      .mockResolvedValue({
        proposals: [proposal({ id: 1 })],
        counts: { 'edition-of': 1 },
      })

    const host = await settle()
    expect(host.querySelector('[role="alert"]')?.textContent).toBe(
      '/api/library/proposals: 500',
    )

    const retry = host.querySelector('button.retry')
    if (!retry) throw new Error('no retry control rendered')
    await click(retry)
    expect(host.querySelector('[role="alert"]')?.textContent).toBe(
      '/api/library/proposals: 503',
    )

    // The banner must clear on success rather than sitting above a list that
    // loaded correctly.
    await click(retry)
    expect(host.querySelector('[role="alert"]')).toBeNull()
    expect(host.textContent).toContain('1 open')
    expect(host.querySelectorAll('li')).toHaveLength(1)
  })

  it('drops the tab for a kind whose count has fallen to zero', async () => {
    // `setLoaded` replaces the counts; it does not merge them. The two read
    // identically on a first response, which is all every other fixture here
    // asks for — and a merge leaves a tab counting proposals that are no
    // longer there, since a kind with nothing open is *absent* from the
    // server's `counts` map rather than present with a zero.
    vi.mocked(curation.listProposals)
      .mockResolvedValueOnce({
        proposals: [],
        counts: { 'edition-of': 2, 'same-series': 1 },
      })
      .mockResolvedValue({ proposals: [], counts: { 'edition-of': 2 } })

    const host = await settle()
    const labels = () =>
      [...host.querySelectorAll('.proposal-tabs button.tab')].map(
        (b) => b.textContent,
      )
    expect(labels()).toEqual(['All 3', 'Edition Of 2', 'Same Series 1'])

    // Any filter change re-asks; the threshold toggle is always on screen.
    await click(weakBox(host))
    expect(labels()).toEqual(['All 2', 'Edition Of 2'])
  })

  it('discards a stale response that lands after a newer filter change', async () => {
    const initial = deferred<curation.Inbox>()
    const first = deferred<curation.Inbox>()
    const second = deferred<curation.Inbox>()
    vi.mocked(curation.listProposals)
      .mockReturnValueOnce(initial.promise)
      .mockReturnValueOnce(first.promise)
      .mockReturnValueOnce(second.promise)

    const host = await settle()
    expect(host.querySelector('h1')?.textContent).toBe('Proposals')
    expect(host.querySelectorAll('li')).toHaveLength(0)
    expect(host.querySelector('.proposal-tabs')).toBeNull()

    await flush(() => initial.resolve({ proposals: [], counts: {} }))

    await click(weakBox(host))
    await click(stateButton(host, 'Dismissed'))

    await flush(() =>
      second.resolve({
        proposals: [proposal({ id: 2, state: 'dismissed' })],
        counts: { 'edition-of': 1 },
      }),
    )
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 1 dismissed')

    await flush(() =>
      first.resolve({
        proposals: [proposal({ id: 1 }), proposal({ id: 99 })],
        counts: { 'edition-of': 2 },
      }),
    )
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 1 dismissed')
    expect(host.querySelectorAll('li')).toHaveLength(1)
  })

  it('discards a stale rejection that lands after a newer request already succeeded', async () => {
    const initial = deferred<curation.Inbox>()
    const first = deferred<curation.Inbox>()
    const second = deferred<curation.Inbox>()
    vi.mocked(curation.listProposals)
      .mockReturnValueOnce(initial.promise)
      .mockReturnValueOnce(first.promise)
      .mockReturnValueOnce(second.promise)

    const host = await settle()
    expect(host.querySelector('h1')?.textContent).toBe('Proposals')
    expect(host.querySelectorAll('li')).toHaveLength(0)
    expect(host.querySelector('.proposal-tabs')).toBeNull()

    await flush(() => initial.resolve({ proposals: [], counts: {} }))

    await click(weakBox(host))
    await click(stateButton(host, 'Dismissed'))

    await flush(() =>
      second.resolve({
        proposals: [proposal({ id: 2, state: 'dismissed' })],
        counts: { 'edition-of': 1 },
      }),
    )
    expect(host.querySelector('[role="alert"]')).toBeNull()

    await flush(() => first.reject(new Error('/api/library/proposals: 500')))
    expect(host.querySelector('[role="alert"]')).toBeNull()
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 1 dismissed')
  })

  it('says so when the inbox cannot be read', async () => {
    // The exact message, not a substring of it. Its sibling below asserts
    // `toBe('offline')`; a `toContain('500')` here would leave the pair
    // asymmetric, and `String(err)` — which renders this same rejection as
    // `Error: /api/library/proposals: 500` — satisfies it just as well as
    // `err.message` does.
    vi.mocked(curation.listProposals).mockRejectedValue(
      new Error('/api/library/proposals: 500'),
    )
    const host = await settle()
    expect(host.querySelector('[role="alert"]')?.textContent).toBe(
      '/api/library/proposals: 500',
    )
    expect(host.querySelector('h1')?.textContent).toBe('Proposals')
    expect(host.querySelector('.proposal-tabs')).toBeNull()
    expect(host.querySelector('ul.proposal-list')).toBeNull()
    expect(host.querySelector('section.empty')).toBeNull()
  })

  it('keeps the settled list on screen beside an alert when switching filters fails, and clears it on return', async () => {
    vi.mocked(curation.listProposals).mockImplementation(
      async (filter = {}) => {
        if (filter.state === 'dismissed') {
          throw new Error('/api/library/proposals: 500')
        }
        return {
          proposals: [proposal({ id: 1 }), proposal({ id: 2 })],
          counts: { 'edition-of': 2 },
        }
      },
    )
    const host = await settle()
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 2 open')
    expect(host.querySelectorAll('li')).toHaveLength(2)

    await click(stateButton(host, 'Dismissed'))
    expect(host.querySelector('[role="alert"]')?.textContent).toBe(
      '/api/library/proposals: 500',
    )
    expect(host.querySelector('button.retry')).not.toBeNull()
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 2 open')
    expect(host.querySelectorAll('li')).toHaveLength(2)

    await click(stateButton(host, 'Open'))
    expect(host.querySelector('[role="alert"]')).toBeNull()
    expect(host.querySelector('button.retry')).toBeNull()
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 2 open')
    expect(host.querySelectorAll('li')).toHaveLength(2)
  })

  /**
   * `Shell.test.tsx`'s "stringifies a rejection that is not an Error" pins
   * the same fallback there; every other failure fixture in this file
   * rejects with a real `Error`, so `String(err)` has never run here either.
   */
  it('stringifies a rejection that is not an Error, rather than losing it', async () => {
    vi.mocked(curation.listProposals).mockRejectedValue('offline')
    const host = await settle()
    expect(host.querySelector('[role="alert"]')?.textContent).toBe('offline')
  })

  it('falls back to the raw kind string for a kind the tab labels do not name', async () => {
    // `kindLabel`'s `?? kind` fallback: every fixture above uses one of the
    // four known kinds, so an unlisted one has never reached it.
    vi.mocked(curation.listProposals).mockResolvedValue({
      proposals: [proposal({ id: 1, kind: 'future-kind' })],
      counts: { 'future-kind': 1 },
    })
    const host = await settle()
    expect(host.textContent).toContain('future-kind')
  })

  it('draws no empty state until the first answer has landed', async () => {
    // The whole empty-state branch rests on telling "nothing came back" from
    // "nothing has come back *yet*", which an `[]`/`{}` initial state cannot
    // do — it reads identically to an inbox that answered with nothing in
    // it, so the message below would flash on every mount before the first
    // response. `Library.tsx`'s `gridData` and `searchHits.ts`'s `hits` hold
    // the same `undefined` for the same reason.
    let finish: (inbox: curation.Inbox) => void = () => {}
    vi.mocked(curation.listProposals).mockImplementation(
      () =>
        new Promise((resolve) => {
          finish = resolve
        }),
    )

    const host = await settle()
    expect(host.querySelector('section.empty')).toBe(null)

    await act(async () => {
      finish({ proposals: [], counts: {} })
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(host.querySelector('section.empty')).not.toBe(null)
  })

  it('tells a cleared inbox apart from one whose weak proposals are hidden', async () => {
    // Two situations, and the person can act on exactly one of each: "there
    // is nothing to answer" and "there may be something and the threshold is
    // holding it back". `EmptyState`'s own doc gives the rule — `no-libraries`
    // and `not-scanned` are split on it too — and collapsing the second into
    // the first tells somebody their work is finished while the control that
    // would show them otherwise sits unpressed a few pixels above the
    // message.
    //
    // Asserted on both directions of the toggle rather than on one: a screen
    // that printed either message unconditionally passes half of this.
    vi.mocked(curation.listProposals).mockResolvedValue({
      proposals: [],
      counts: {},
    })

    const host = await settle()
    const empty = () => host.querySelector('section.empty')

    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 0 open')
    expect(host.querySelectorAll('li')).toHaveLength(0)
    // Not "Nothing to answer": the line above it can say align suggestions
    // are open, which the threshold does not hide.
    expect(empty()?.querySelector('h2')?.textContent).toBe(
      'No proposals to show',
    )
    expect(empty()?.textContent).toContain('above the score threshold')
    expect(empty()?.textContent).toContain('Show weak proposals')
    expect(empty()?.textContent).not.toContain('taiyaku library scan')

    // With the threshold already dropped there is nothing left for that
    // control to reveal, so the message stops naming it.
    await click(weakBox(host))
    expect(empty()?.textContent).not.toContain('above the score threshold')
    expect(empty()?.textContent).toContain('taiyaku library scan')
  })

  it('keeps the tab for a selected kind answered down to nothing, and says where the rest are', async () => {
    // **The filter can empty its own list, and the tab it was set from is
    // absent from the next response.** `counts` comes from a SQL `GROUP BY`,
    // so a kind with nothing open is missing rather than zero: answering the
    // last `same-series` proposal would take that tab out of the row
    // *underneath the person's own selection*, leaving the list blank, no tab
    // pressed, the header still saying "2 open", and nothing saying what had
    // happened or how to get back.
    //
    // A stateful stub rather than a queue of canned answers, because the
    // recovery is half of the defect: a fixture answering the same empty
    // list to *every* filter cannot tell "All brings the others back" from
    // "nothing comes back at all".
    let sameSeries = 1
    vi.mocked(curation.listProposals).mockImplementation(
      async (filter = {}) => {
        const rows = [
          ...(sameSeries > 0 ? [proposal({ id: 1, kind: 'same-series' })] : []),
          proposal({ id: 2, kind: 'edition-of' }),
          proposal({ id: 3, kind: 'edition-of' }),
        ].filter((p) => filter.kind === undefined || p.kind === filter.kind)
        const counts: Record<string, number> = { 'edition-of': 2 }
        if (sameSeries > 0) counts['same-series'] = sameSeries
        return { proposals: rows, counts }
      },
    )
    vi.mocked(curation.dismissProposal).mockImplementation(async () => {
      sameSeries = 0
    })

    const host = await settle()
    const tabs = () => [
      ...host.querySelectorAll<HTMLElement>('.proposal-tabs button.tab'),
    ]
    const labels = () => tabs().map((b) => b.textContent)
    const pressed = () =>
      tabs()
        .filter((b) => b.getAttribute('aria-pressed') === 'true')
        .map((b) => b.textContent)
    const tab = (which: RegExp): HTMLElement => {
      const found = tabs().find((b) => which.test(b.textContent ?? ''))
      if (!found) throw new Error(`no tab matching ${which}`)
      return found
    }

    expect(labels()).toEqual(['All 3', 'Edition Of 2', 'Same Series 1'])

    await click(tab(/^Same Series/))
    expect(host.querySelectorAll('li')).toHaveLength(1)
    // Selecting a kind the server *is* still reporting adds nothing to the
    // row: the tab kept below is the one `counts` has stopped carrying, and
    // a version that appended unconditionally would draw this kind twice,
    // once at its real count and once at zero.
    expect(labels()).toEqual(['All 3', 'Edition Of 2', 'Same Series 1'])

    const dismiss = host.querySelector('li button.dismiss')
    if (!dismiss) throw new Error('no dismiss control rendered')
    await click(dismiss)

    // The tab stays, reading zero, and is still the one that reads pressed:
    // a filter in force with no control holding `aria-pressed` is a screen
    // keeping its own state somewhere nobody can see it.
    expect(labels()).toEqual(['All 2', 'Edition Of 2', 'Same Series 0'])
    expect(pressed()).toEqual(['Same Series 0'])
    expect(host.querySelectorAll('li')).toHaveLength(0)

    // And the list says what happened — naming the kind, and naming the
    // control that undoes it — rather than leaving a header reading "2 open"
    // over nothing at all.
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 2 open')
    expect(host.querySelector('section.empty')?.textContent).toContain(
      'No Same Series proposal is waiting on a decision.',
    )
    expect(host.querySelector('section.empty')?.textContent).toContain(
      'The other tabs hold what is.',
    )

    // The recovery it names works, and takes the zero tab with it.
    await click(tab(/^All/))
    expect(host.querySelectorAll('li')).toHaveLength(2)
    expect(labels()).toEqual(['All 2', 'Edition Of 2'])
    expect(host.querySelector('section.empty')).toBe(null)
  })
  it('asks for each state through its own control, keeping the kind and the threshold (O72)', async () => {
    // Spec C3 §4: accepted and dismissed proposals "stay listed under their
    // own filters". Every control is pressed, and the whole filter object is
    // compared each time, so a control sending a fixed state, or one that
    // reset the kind or the threshold on the way, fails here rather than
    // reading like a filter that works.
    vi.mocked(curation.listProposals).mockResolvedValue({
      proposals: [proposal({ id: 1, kind: 'edition-of' })],
      counts: { 'edition-of': 1 },
    })
    const host = await settle()

    expect(stateButtons(host).map((b) => b.textContent)).toEqual([
      'Open',
      'Accepted',
      'Dismissed',
    ])
    const pressed = () =>
      stateButtons(host)
        .filter((b) => b.getAttribute('aria-pressed') === 'true')
        .map((b) => b.textContent)
    expect(pressed()).toEqual(['Open'])

    // A kind and the weak toggle set first, so both have something to lose.
    const editionTab = [
      ...host.querySelectorAll<HTMLElement>('.proposal-tabs button.tab'),
    ].find((b) => b.textContent?.startsWith('Edition Of'))
    if (!editionTab) throw new Error('no Edition Of tab')
    await click(editionTab)
    await click(weakBox(host))

    await click(stateButton(host, 'Dismissed'))
    expect(lastCall()).toEqual({
      state: 'dismissed',
      kind: 'edition-of',
      min_score: 0,
    })
    expect(pressed()).toEqual(['Dismissed'])

    await click(stateButton(host, 'Accepted'))
    expect(lastCall()).toEqual({
      state: 'accepted',
      kind: 'edition-of',
      min_score: 0,
    })
    expect(pressed()).toEqual(['Accepted'])

    await click(stateButton(host, 'Open'))
    expect(lastCall()).toEqual({
      state: 'open',
      kind: 'edition-of',
      min_score: 0,
    })
    expect(pressed()).toEqual(['Open'])
  })

  it('heads a decided list with its own state, and says that state is empty in its own words', async () => {
    // `counts` is counted within the state the request carried, so the
    // header over a dismissed list is a count of dismissals: "2 open" there
    // would be a false number. And an empty decided list is not a cleared
    // inbox — see `EmptyState`'s `decided-*` kinds.
    vi.mocked(curation.listProposals).mockImplementation(
      async (filter = {}): Promise<curation.Inbox> =>
        filter.state === 'dismissed'
          ? {
              proposals: [
                proposal({ id: 4, state: 'dismissed' }),
                proposal({ id: 5, state: 'dismissed' }),
              ],
              counts: { 'edition-of': 2 },
            }
          : filter.state === 'accepted'
            ? { proposals: [], counts: {} }
            : { proposals: [proposal({ id: 1 })], counts: { 'edition-of': 1 } },
    )
    const host = await settle()
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 1 open')

    await click(stateButton(host, 'Dismissed'))
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 2 dismissed')
    expect(host.querySelectorAll('li')).toHaveLength(2)

    await click(stateButton(host, 'Accepted'))
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 0 accepted')
    const empty = host.querySelector('section.empty')
    expect(empty?.textContent).toContain(
      'No accepted proposal is above the score threshold.',
    )
    expect(empty?.textContent).not.toContain('Nothing to answer')

    await click(weakBox(host))
    expect(host.querySelector('section.empty')?.textContent).toContain(
      'No proposal in this library has been accepted.',
    )
  })

  it('names a kind with no dismissals as that kind, while other kinds hold some', async () => {
    // `decided-kind-none` rather than `kind-answered`: "waiting on a
    // decision" is false of a dismissed list, and a screen that picked its
    // empty state without reading `state` would print it.
    vi.mocked(curation.listProposals).mockImplementation(
      async (filter = {}) => {
        const rows =
          filter.state === 'dismissed'
            ? [proposal({ id: 4, kind: 'edition-of', state: 'dismissed' })]
            : [
                proposal({ id: 1, kind: 'edition-of' }),
                proposal({ id: 2, kind: 'same-series' }),
              ]
        const counts: Record<string, number> = {}
        for (const r of rows) counts[r.kind] = (counts[r.kind] ?? 0) + 1
        return {
          proposals: rows.filter(
            (p) => filter.kind === undefined || p.kind === filter.kind,
          ),
          counts,
        }
      },
    )
    const host = await settle()
    const sameSeries = [
      ...host.querySelectorAll<HTMLElement>('.proposal-tabs button.tab'),
    ].find((b) => b.textContent?.startsWith('Same Series'))
    if (!sameSeries) throw new Error('no Same Series tab')
    await click(sameSeries)
    await click(stateButton(host, 'Dismissed'))

    const empty = host.querySelector('section.empty')
    expect(empty?.textContent).toContain(
      'No Same Series proposal has been dismissed.',
    )
    expect(empty?.textContent).not.toContain('waiting on a decision')
  })

  it('re-reads the dismissed list, still dismissed, and re-counts the chrome, when a row reopens its proposal', async () => {
    // The Reopen half of the seam `re-reads the inbox when a row dismisses
    // its own proposal` pins for Dismiss. A reload that fell back to the
    // open state would show the reopened proposal where the person is not
    // looking and hide the rest of the dismissals they were reading — so the
    // second request's state is asserted, not only that there was one.
    let dismissed = [4, 5]
    let open = 0
    vi.mocked(curation.listProposals).mockImplementation(
      async (filter = {}): Promise<curation.Inbox> =>
        filter.state === 'dismissed'
          ? {
              proposals: dismissed.map((id) =>
                proposal({ id, state: 'dismissed' }),
              ),
              counts:
                dismissed.length === 0
                  ? {}
                  : { 'edition-of': dismissed.length },
            }
          : {
              proposals: [],
              counts: open === 0 ? {} : { 'edition-of': open },
            },
    )
    vi.mocked(curation.reopenProposal).mockImplementation(async (id) => {
      dismissed = dismissed.filter((d) => d !== id)
      open += 1
    })

    let host: HTMLElement | undefined
    await act(async () => {
      host = mount(
        <>
          {openCountBadge()}
          <Proposals />
        </>,
      )
      await Promise.resolve()
      await Promise.resolve()
    })
    if (!host) throw new Error('nothing mounted')
    expect(host.querySelector('[data-testid="badge"]')?.textContent).toBe('0')

    await click(stateButton(host, 'Dismissed'))
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 2 dismissed')
    const reopen = host.querySelector('li button.reopen')
    if (!reopen) throw new Error('no reopen control rendered')
    const calls = vi.mocked(curation.listProposals).mock.calls.length

    await click(reopen)

    expect(curation.reopenProposal).toHaveBeenCalledWith(4)
    const callsAfter = vi.mocked(curation.listProposals).mock.calls.slice(calls)
    expect(callsAfter.map(([filter]) => filter?.state)).toEqual([
      'dismissed',
      'open',
    ])
    expect(host.querySelector('h1')?.textContent).toBe('Proposals, 1 dismissed')
    expect(host.querySelector('[data-testid="badge"]')?.textContent).toBe('1')
  })
  it('heads the list with the state it was fetched for, while the next list is on its way', async () => {
    const held: Array<(inbox: curation.Inbox) => void> = []
    let first = true
    vi.mocked(curation.listProposals).mockImplementation(() => {
      if (first) {
        first = false
        return Promise.resolve({
          proposals: [proposal({ id: 1 }), proposal({ id: 2 })],
          counts: { 'edition-of': 2 },
        })
      }
      return new Promise<curation.Inbox>((resolve) => {
        held.push(resolve)
      })
    })
    const host = await settle()
    const header = () => host.querySelector('h1')?.textContent
    const empty = () => host.querySelector('section.empty')?.textContent
    const pressed = () =>
      stateButtons(host)
        .filter((b) => b.getAttribute('aria-pressed') === 'true')
        .map((b) => b.textContent)
    expect(header()).toBe('Proposals, 2 open')

    await click(stateButton(host, 'Dismissed'))
    expect(pressed()).toEqual(['Dismissed'])
    expect(lastCall().state).toBe('dismissed')
    expect(header()).toBe('Proposals, 2 open')
    expect(host.querySelectorAll('li')).toHaveLength(2)

    await flush(() => held[0]?.({ proposals: [], counts: {} }))
    expect(header()).toBe('Proposals, 0 dismissed')
    expect(empty()).toContain('No dismissed proposals')

    await click(stateButton(host, 'Accepted'))
    expect(pressed()).toEqual(['Accepted'])
    expect(lastCall().state).toBe('accepted')
    expect(header()).toBe('Proposals, 0 dismissed')
    expect(empty()).toContain('No dismissed proposals')
    expect(empty()).not.toContain('No accepted proposals')
    expect(empty()).not.toContain('Nothing to answer')

    await flush(() => held[1]?.({ proposals: [], counts: {} }))
    expect(header()).toBe('Proposals, 0 accepted')

    await click(stateButton(host, 'Open'))
    expect(pressed()).toEqual(['Open'])
    expect(lastCall().state).toBe('open')
    expect(held).toHaveLength(3)
    expect(header()).toBe('Proposals, 2 open')
    expect(host.querySelectorAll('li')).toHaveLength(2)
    expect(host.querySelector('section.empty')).toBeNull()

    await flush(() =>
      held[2]?.({
        proposals: [proposal({ id: 1 })],
        counts: { 'edition-of': 1 },
      }),
    )
    expect(header()).toBe('Proposals, 1 open')
    expect(host.querySelectorAll('li')).toHaveLength(1)
  })

  it('keeps settled empty-state copy steady while weak-toggle or kind filters are in flight', async () => {
    let weakPending: ((inbox: curation.Inbox) => void) | undefined
    let allPending: ((inbox: curation.Inbox) => void) | undefined
    let calls = 0
    vi.mocked(curation.listProposals).mockImplementation((filter = {}) => {
      calls += 1
      if (calls === 1) {
        return Promise.resolve({ proposals: [], counts: {} })
      }
      if (filter.min_score === 0 && filter.kind === undefined && calls === 2) {
        return new Promise<curation.Inbox>((resolve) => {
          weakPending = resolve
        })
      }
      if (filter.kind === 'same-series') {
        return Promise.resolve({
          proposals: [],
          counts: { 'edition-of': 1 },
        })
      }
      if (filter.state === 'dismissed' && filter.kind === undefined) {
        return new Promise<curation.Inbox>((resolve) => {
          allPending = resolve
        })
      }
      return Promise.resolve({
        proposals: [proposal({ id: 1, kind: 'edition-of' })],
        counts: { 'edition-of': 1 },
      })
    })

    const host = await settle()
    const emptyText = () => host.querySelector('section.empty')?.textContent
    expect(emptyText()).toContain(
      'No proposal is open above the score threshold.',
    )

    // Checking "Show weak proposals" while empty keeps inbox-weak-hidden until min_score=0 settles.
    await click(weakBox(host))
    expect(weakBox(host).checked).toBe(true)
    expect(emptyText()).toContain(
      'No proposal is open above the score threshold.',
    )
    expect(emptyText()).not.toContain('No proposal is waiting on a decision.')

    await flush(() =>
      weakPending?.({
        proposals: [
          proposal({ id: 1, kind: 'edition-of' }),
          proposal({ id: 2, kind: 'same-series' }),
        ],
        counts: { 'edition-of': 1, 'same-series': 1 },
      }),
    )
    expect(host.querySelectorAll('li')).toHaveLength(2)

    const sameSeriesTab = [
      ...host.querySelectorAll<HTMLElement>('.proposal-tabs button.tab'),
    ].find((b) => b.textContent?.startsWith('Same Series'))
    if (!sameSeriesTab) throw new Error('no Same Series tab')
    await click(sameSeriesTab)
    expect(emptyText()).toContain('No Same Series proposal is waiting')

    // Switch to Dismissed while Same Series is selected so All for Dismissed is cold,
    // then click All and hold its response: EmptyState must keep naming Same Series.
    await click(stateButton(host, 'Dismissed'))
    expect(emptyText()).toContain('No Same Series proposal has been dismissed.')

    const allTab = host.querySelector<HTMLElement>('.proposal-tabs button.tab')
    if (!allTab) throw new Error('no All tab')
    await click(allTab)
    expect(emptyText()).toContain('No Same Series proposal has been dismissed.')
    expect(emptyText()).not.toContain('No proposal in this library has been')

    await flush(() =>
      allPending?.({
        proposals: [
          proposal({ id: 1, kind: 'edition-of', state: 'dismissed' }),
        ],
        counts: { 'edition-of': 1 },
      }),
    )
    expect(host.querySelector('section.empty')).toBeNull()
    expect(host.querySelectorAll('li')).toHaveLength(1)
  })

  it('names its two filter rows as two groups — O156', async () => {
    vi.mocked(curation.listProposals).mockResolvedValue({
      proposals: [proposal({ id: 1 })],
      counts: { 'edition-of': 29, 'same-series': 6 },
    })
    const host = await settle()
    const buttons = (name: string) => [
      ...(host
        .querySelector(`[role="group"][aria-label="${name}"]`)
        ?.querySelectorAll('button') ?? []),
    ]
    expect(buttons('State').map((b) => b.textContent)).toEqual([
      'Open',
      'Accepted',
      'Dismissed',
    ])
    const kinds = buttons('Kind')
    expect(kinds).toHaveLength(3)
    expect(kinds[0].textContent).toBe('All 35')
    // Neither group holds the other's buttons, or the weak box.
    expect(host.querySelector('[role="group"] input')).toBeNull()
  })

  it('says which screen its h1 heads, for a screen reader alone — O163', async () => {
    vi.mocked(curation.listProposals).mockResolvedValue({
      proposals: [],
      counts: { 'edition-of': 2 },
    })
    const host = await settle()
    expect(host.querySelectorAll('h1')).toHaveLength(1)
    const hidden = host.querySelector('h1 > .visually-hidden')
    expect(hidden?.textContent).toBe('Proposals, ')
  })

  it('names its tab Proposals — O173', async () => {
    vi.mocked(curation.listProposals).mockResolvedValue({
      proposals: [],
      counts: {},
    })
    document.title = 'stale'
    await settle()
    expect(document.title).toBe('Proposals — taiyaku')
  })
})

describe('Proposals: the Align tab', () => {
  const side = (series: string, volume: number): align.AlignSide => ({
    sha256: `${series}${volume}`.toLowerCase().padEnd(64, '0'),
    slug: `${series.toLowerCase()}-v${volume}`,
    series,
    volume,
    volume_end: null,
    key: 'en',
    kind: null,
    path: `/srv/manga/${series}/v${volume}.cbz`,
    pages: 200,
    slots: 204,
  })
  const suggestion = (id: number): align.AlignSuggestion => ({
    id,
    v: 0.7,
    long_paired: 140,
    a: side('Kaguya', id),
    b: side('Love', id),
    decided_at: null,
    in_effect: false,
  })

  /** The ids the server holds in each state, moved as the writes move them. */
  let held: Record<curation.ProposalState, number[]>

  beforeEach(() => {
    held = { open: [1, 2, 3], accepted: [], dismissed: [] }
    vi.mocked(curation.listProposals)
      .mockReset()
      .mockImplementation(async (filter) => ({
        proposals: [],
        counts: {
          'edition-of': 5,
          align:
            held[(filter?.state ?? 'open') as curation.ProposalState].length,
        },
      }))
    vi.mocked(align.listAlignSuggestions)
      .mockReset()
      .mockImplementation(async (state) => ({
        suggestions: held[state].map(suggestion),
        counts: { volume: held[state].length },
      }))
    const move =
      (from: curation.ProposalState, to: curation.ProposalState) =>
      async (id: number) => {
        held[from] = held[from].filter((one) => one !== id)
        held[to] = [...held[to], id]
      }
    vi.mocked(align.dismissAlignSuggestion)
      .mockReset()
      .mockImplementation(move('open', 'dismissed'))
    vi.mocked(align.reopenAlignSuggestion)
      .mockReset()
      .mockImplementation(move('dismissed', 'open'))
  })

  const tabs = (host: HTMLElement) => [
    ...host.querySelectorAll<HTMLElement>('.proposal-tabs button'),
  ]
  const alignTab = (host: HTMLElement) => {
    const tab = tabs(host).find((b) => b.textContent?.startsWith('Align'))
    if (tab === undefined) throw new Error('no Align tab')
    return tab
  }
  const volumes = (host: HTMLElement) =>
    [...host.querySelectorAll('.align-line')].map(
      (line) => line.querySelector('.align-tag')?.textContent,
    )
  const press = async (el: HTMLElement | null | undefined) => {
    if (el == null) throw new Error('nothing to press')
    await flush(() => el.click())
    await land()
  }

  it('counts what the server counts, in All and in the shell’s badge too', async () => {
    let host: HTMLElement | undefined
    await flush(() => {
      host = mount(
        <>
          {openCountBadge()}
          <Proposals />
        </>,
      )
    })
    await land()
    if (host === undefined) throw new Error('nothing mounted')
    expect(tabs(host).map((b) => b.textContent)).toEqual([
      'All 8',
      'Edition Of 5',
      'Align 3',
    ])
    expect(host.querySelector('[data-testid="badge"]')?.textContent).toBe('8')
    expect(host.textContent).toContain('8 open')
  })

  it('takes a dismissed pair out of Open, and Reopen brings it back', async () => {
    const host = await settle()
    await press(alignTab(host))
    expect(volumes(host)).toEqual(['v01 · en', 'v02 · en', 'v03 · en'])

    const second = host.querySelectorAll<HTMLElement>('.proposal-list .dismiss')
    await press(second[1])
    expect(align.dismissAlignSuggestion).toHaveBeenCalledWith(2)
    expect(volumes(host)).toEqual(['v01 · en', 'v03 · en'])
    expect(alignTab(host).textContent).toBe('Align 2')

    await press(stateButton(host, 'Dismissed'))
    expect(volumes(host)).toEqual(['v02 · en'])
    const reopen = host.querySelector<HTMLElement>('.proposal-list .reopen')
    expect(reopen?.textContent).toBe('Reopen')
    await press(reopen)
    expect(align.reopenAlignSuggestion).toHaveBeenCalledWith(2)
    expect(volumes(host)).toEqual([])

    await press(stateButton(host, 'Open'))
    expect(volumes(host)).toEqual(['v01 · en', 'v03 · en', 'v02 · en'])
  })

  it('says which end of each list comes first', async () => {
    held.dismissed = [4]
    const host = await settle()
    await press(alignTab(host))
    const order = () => host.querySelector('.align-order')?.textContent
    expect(order()).toMatch(/^Best match first\./)
    await press(stateButton(host, 'Dismissed'))
    expect(order()).toMatch(/^Latest decision first\./)
  })

  it('says why its list could not be read, and reads it on Retry', async () => {
    vi.mocked(align.listAlignSuggestions).mockRejectedValue(
      new Error('/api/library/matches/suggestions: 500 the store is locked'),
    )
    const host = await settle()
    expect(host.querySelector('.failure')).toBeNull()
    await press(alignTab(host))
    expect(
      host.querySelector('.failure [role="alert"]')?.textContent,
    ).toContain('the store is locked')

    vi.mocked(align.listAlignSuggestions).mockImplementation(async (state) => ({
      suggestions: held[state].map(suggestion),
      counts: { volume: held[state].length },
    }))
    await press(host.querySelector<HTMLElement>('.failure .retry'))
    expect(host.querySelector('.failure')).toBeNull()
    expect(volumes(host)).toHaveLength(3)
  })

  it('asks for an open row’s evidence again once a library update ends', async () => {
    const feed = serveFeed({ ended: 0, libraries: [], jobs: [] })
    function InboxWithFeed() {
      useScanFeed()
      return <Proposals />
    }
    vi.mocked(align.alignSuggestionDetail)
      .mockReset()
      .mockImplementation(async (id) => ({
        suggestion: suggestion(id),
        pages: [[0, 0]],
        preview: { moves: [], reason: null },
      }))
    const host = mount(<InboxWithFeed />)
    await land()
    await press(alignTab(host))
    await press(host.querySelector<HTMLElement>('.align-line'))
    expect(align.alignSuggestionDetail).toHaveBeenCalledTimes(1)

    feed.answer({ ended: 1, libraries: [], jobs: [] })
    await act(async () => {
      await askScanFeed()
    })
    await land()
    expect(align.alignSuggestionDetail).toHaveBeenCalledTimes(2)
  })
})
