import { act } from 'react'
import { MemoryRouter, useNavigate } from 'react-router'
import { beforeEach, expect, it, vi } from 'vitest'
import { GateContext } from '../src/gate'
import { AppRoutes } from '../src/Routes'
import { LazyApp, LazyProposals } from '../src/routeChunks'
import { askScanFeed, FEED_IDLE_MS } from '../src/scanFeed'
import { ABOUT } from './support/about'
import { deferred, land } from './support/async'
import { mount, unmount } from './support/mount'
import { matchPass, serveFeed } from './support/scanFeed'

vi.mock('../src/App', () => ({
  default: () => <article aria-label="Comic reader" />,
}))

const idle = {
  requested: 0,
  completed: 0,
  applying_through: null,
  retryable_through: null,
  phase: 'idle' as const,
  latest: null,
  problem: null,
}
const waiting = { ...idle, requested: 1, phase: 'waiting' as const }
const clean = {
  first: 1,
  through: 1,
  outcome: 'updated' as const,
  messages: [],
}
const complete = { ...idle, requested: 1, completed: 1, latest: clean }
const warning = { ...clean, messages: ['A volume could not be moved.'] }
const failed = {
  ...complete,
  requested: 2,
  phase: 'failed' as const,
  problem: {
    ...clean,
    first: 2,
    through: 2,
    outcome: 'refresh_failed' as const,
    messages: ['Catalog read failed.'],
  },
}

const feed = <T,>(proposal_update: T) => ({
  ended: 0,
  libraries: [],
  proposal_update,
})
const who = {
  user_id: 1,
  admin: true,
  can_download: false,
  can_stream: false,
  can_stamp: false,
}

const listed = {
  id: 7,
  kind: 'edition-of',
  subject_id: 2,
  target_id: 1,
  score: 2,
  reason: 'The titles differ only by an edition label.',
  state: 'open',
  created_rule_id: null,
  subject_title: 'Oshi no Ko - Color',
  target_title: 'Oshi no Ko',
}
const side = {
  series_id: 1,
  title: 'Oshi no Ko',
  directories: ['Manga/Oshi no Ko'],
  volume_count: 2,
  volumes: [1, 2],
  root_name: 'Manga',
  first_volume: null,
}

async function openInbox(
  onNavigate?: (navigate: ReturnType<typeof useNavigate>) => void,
) {
  await LazyProposals.load()
  function InboxRoutes() {
    const navigate = useNavigate()
    onNavigate?.(navigate)
    return <AppRoutes />
  }
  let host!: HTMLElement
  await act(async () => {
    host = mount(
      <MemoryRouter initialEntries={['/proposals']}>
        <GateContext.Provider value={{ who, signOut: () => {} }}>
          <InboxRoutes />
        </GateContext.Provider>
      </MemoryRouter>,
    )
  })
  await land()
  return host
}

const status = (host: HTMLElement) =>
  host.querySelector('.proposal-status [role="status"]')?.textContent

async function poll() {
  await act(async () => {
    await askScanFeed()
  })
}

function json(body: unknown) {
  return Response.json(body)
}

beforeEach(() => {
  vi.stubGlobal(
    'fetch',
    vi.fn(async (input: RequestInfo | URL) => {
      const path = String(input)
      if (path === '/api/about') return json(ABOUT)
      if (path === '/api/library/status')
        return json({ libraries: [], arrangement: [], restricted: false })
      if (path.startsWith('/api/library/proposals?'))
        return json({ proposals: [], counts: {} })
      return new Response(null, { status: 404 })
    }),
  )
})

it('failed poll is not completion', async () => {
  const server = serveFeed(
    feed({ ...waiting, requested: 2, completed: 1, problem: warning }),
  )
  const host = await openInbox()
  const problem = () => host.querySelector('.proposal-update-problem')
  expect(status(host)).toContain('1 proposal · Accepted — waiting to apply')
  expect(problem()?.textContent).toContain(warning.messages[0])
  server.answer(503)
  await poll()
  expect(status(host)).toBe('Proposal processing status unavailable')
  expect(problem()?.textContent).toContain(warning.messages[0])

  server.answer({ ended: 0, libraries: [] })
  await poll()
  expect(status(host)).toBe('Proposal processing status unavailable')
  expect(problem()).toBeNull()

  server.answer(
    feed({
      ...complete,
      requested: 2,
      completed: 2,
      latest: { ...clean, first: 2, through: 2 },
      problem: warning,
    }),
  )
  await poll()
  expect(status(host)).toBe('Library updated after accepting 1 proposal')
})

it('completion between polls is shown once without replay on reload', async () => {
  const server = serveFeed(feed(complete))
  let host = await openInbox()
  expect(status(host) ?? '').toBe('')

  vi.useFakeTimers()
  try {
    const done = (sequence: number) =>
      feed({
        ...complete,
        requested: sequence,
        completed: sequence,
        latest: { ...clean, first: sequence, through: sequence },
      })
    server.answer(done(2))
    await poll()
    expect(status(host)).toBe('Library updated after accepting 1 proposal')
    server.answer(503)
    await poll()
    server.answer(done(2))
    await poll()
    expect(status(host)).toBe('')

    server.answer(done(3))
    await poll()
    expect(status(host)).toBe('Library updated after accepting 1 proposal')
    await act(async () => vi.advanceTimersByTimeAsync(2 * FEED_IDLE_MS))
    expect(status(host)).toBe('')
    await poll()
    expect(status(host)).toBe('')
  } finally {
    vi.useRealTimers()
  }
  unmount(host)
  host = await openInbox()
  expect(status(host)).toBe('')
})

it('a local catalog catching up after startup does not replay historical completion', async () => {
  const server = serveFeed(
    feed({ ...idle, requested: 1, startup_completed: 1 }),
  )
  const host = await openInbox()
  expect(status(host)).toBe('')
  server.answer(feed({ ...complete, startup_completed: 1 }))
  await poll()
  expect(status(host)).toBe('')
})

it('counts only outstanding decisions while the startup catalog is stale', async () => {
  serveFeed(feed({ ...waiting, requested: 3, startup_completed: 2 }))
  const host = await openInbox()
  expect(status(host)).toBe('1 proposal · Accepted — waiting to apply')
})

it('a completion in the reader gets four seconds on returning to the library', async () => {
  await LazyApp.load()
  const server = serveFeed(feed(waiting))
  let navigate!: ReturnType<typeof useNavigate>
  const host = await openInbox((go) => {
    navigate = go
  })
  await act(async () => navigate('/read/some-work'))
  expect(host.querySelector('[aria-label="Comic reader"]')).not.toBeNull()

  vi.useFakeTimers()
  try {
    server.answer(feed(complete))
    await poll()
    const shellStatus = host.querySelector('.proposal-status')
    if (shellStatus) {
      expect(shellStatus.closest('[style*="display: none"]')).not.toBeNull()
    }
    await act(async () => vi.advanceTimersByTimeAsync(5000))

    await act(async () => navigate(-1))
    expect(status(host)).toBe('Library updated after accepting 1 proposal')
    await act(async () => vi.advanceTimersByTimeAsync(3999))
    expect(status(host)).toBe('Library updated after accepting 1 proposal')
    await act(async () => vi.advanceTimersByTimeAsync(1))
    expect(status(host)).toBe('')
  } finally {
    vi.useRealTimers()
  }
})

it('warning survives clean result and dismissal follows the specific report', async () => {
  const server = serveFeed(
    feed({
      ...complete,
      requested: 2,
      completed: 2,
      latest: { ...clean, first: 2, through: 2 },
      problem: warning,
    }),
  )
  const host = await openInbox()
  const problem = () => host.querySelector('.proposal-update-problem')
  expect(problem()?.textContent).toContain('Decision 1')
  expect(problem()?.textContent).toContain(warning.messages[0])
  await act(async () => problem()?.querySelector('button')?.click())
  expect(problem()).toBeNull()
  await poll()
  expect(problem()).toBeNull()
  server.answer(
    feed({
      ...complete,
      problem: { ...warning, first: 2, through: 2 },
      requested: 2,
      completed: 2,
    }),
  )
  await poll()
  expect(problem()?.textContent).toContain('Decision 2')
})

it.each([
  [
    204,
    'derive_failed',
    'The rule was saved, but the library may be partly updated.',
  ],
  [
    409,
    'refresh_failed',
    'The store was updated, but the catalog could not be refreshed.',
  ],
] as const)(
  'retry does not post accept (%s)',
  async (response, outcome, words) => {
    const posts: [string, unknown][] = []
    const before = globalThis.fetch
    const problemBatch = { ...failed.problem, outcome }
    vi.stubGlobal(
      'fetch',
      async (input: RequestInfo | URL, init?: RequestInit) => {
        if (init?.method !== 'POST') return before(input, init)
        posts.push([String(input), JSON.parse(String(init.body))])
        server.answer(
          feed({
            ...failed,
            phase: response === 409 ? 'failed' : 'waiting',
            problem: problemBatch,
            retryable_through: null,
          }),
        )
        if (String(input) === '/api/library/proposals/retry')
          return new Response(null, { status: response })
        return before(input, init)
      },
    )
    const server = serveFeed(
      feed({ ...failed, problem: problemBatch, retryable_through: 2 }),
    )
    const host = await openInbox()
    const problem = () => host.querySelector('.proposal-update-problem')
    expect(problem()?.textContent).toContain(words)
    const retry = () =>
      problem()?.querySelector<HTMLButtonElement>('button.retry')
    expect(retry()).toBeInstanceOf(HTMLButtonElement)
    const beforeRetry = server.polls()
    await act(async () => retry()?.click())
    await land()
    expect(posts).toEqual([['/api/library/proposals/retry', { sequence: 2 }]])
    expect(server.polls()).toBeGreaterThan(beforeRetry)
    expect(retry()).toBeNull()
    expect(problem()?.textContent).toContain(words)
    expect(problem()?.querySelector('[role="alert"]')).toBeNull()
    expect(status(host)).toBe(
      response === 409
        ? 'Store updated · Catalog refresh failed'
        : '1 proposal · Accepted — waiting to apply',
    )
  },
)

it('library progress is separate and job disappearance never completes a decision', async () => {
  const job = matchPass({ done: 30, of: 363 })
  const server = serveFeed({ ...feed(idle), jobs: [job] })
  const host = await openInbox()
  expect(host.querySelector('.proposal-status')?.textContent).toBe('')
  server.answer({ ...feed(waiting), jobs: [job] })
  await poll()
  expect(status(host)).toBe('1 proposal · Accepted — waiting to apply')
  expect(
    host.querySelector('.proposal-status .proposal-library-progress')
      ?.textContent,
  ).toBe('Library · Matching editions · 30 of 363')
  server.answer(feed(waiting))
  await poll()
  expect(status(host)).toBe('1 proposal · Accepted — waiting to apply')
  expect(
    host.querySelector('.proposal-library-progress')?.textContent ?? '',
  ).toBe('')
})

it.each(['waiting', 'applying'] as const)(
  'shows the %s decision when the same poll reports a previous completion',
  async (phase) => {
    const server = serveFeed(feed(waiting))
    const host = await openInbox()
    server.answer(
      feed({
        ...complete,
        requested: 2,
        phase,
        applying_through: phase === 'applying' ? 2 : null,
      }),
    )
    await poll()
    expect(status(host)).toBe(
      phase === 'applying'
        ? '1 proposal · Applying edition changes…'
        : '1 proposal · Accepted — waiting to apply',
    )
  },
)

it.each([null, undefined])(
  'shows the failure report without Retry when the cutoff is %s',
  async (retryable_through) => {
    serveFeed(feed({ ...failed, retryable_through }))
    const host = await openInbox()
    const report = host.querySelector('.proposal-update-problem')
    expect(report?.textContent).toContain('Catalog read failed.')
    expect(report?.querySelector('button.retry')).toBeNull()
  },
)

it('counts decisions not rows after reload', async () => {
  serveFeed(
    feed({
      ...waiting,
      requested: 9,
      completed: 5,
      phase: 'applying',
      applying_through: 7,
    }),
  )
  const host = await openInbox()
  expect(status(host)).toBe('2 proposals · Applying edition changes…')
})

async function openAcceptance(reply: () => Response | Promise<Response>) {
  let accepted = false
  const before = globalThis.fetch
  vi.stubGlobal(
    'fetch',
    async (input: RequestInfo | URL, init?: RequestInit) => {
      const path = String(input)
      if (path.startsWith('/api/library/proposals?'))
        return accepted
          ? new Response('list reload failed', { status: 503 })
          : json({
              proposals: [listed, { ...listed, id: 8 }],
              counts: { 'edition-of': 2 },
            })
      if (path === '/api/library/proposals/7')
        return json({
          proposal: listed,
          subject: { ...side, series_id: 2, title: listed.subject_title },
          target: side,
          reasons: [],
          rule: {
            root_id: 1,
            kind: 'prefix',
            pattern: 'Manga/Oshi no Ko - Color/',
            match_on: 'path',
            set_series: side.title,
            set_edition_key: 'color',
            set_kind: 'official',
            set_language: null,
            note: '',
          },
        })
      if (
        path === '/api/library/proposals/7/resolution' &&
        init?.method === 'POST'
      )
        return json({
          also_resolves: [8],
          collateral: [],
          targets_reached: [],
          entries_matched: 2,
          subject_reached: true,
          works_moved: 2,
        })
      if (
        path === '/api/library/proposals/7/accept' &&
        init?.method === 'POST'
      ) {
        accepted = true
        return reply()
      }
      return before(input, init)
    },
  )
  const server = serveFeed(feed(complete))
  const host = await openInbox()
  const button = (selector: string) =>
    host.querySelector<HTMLButtonElement>(selector)
  expect(button('.disclosure')).not.toBeNull()
  vi.useFakeTimers()
  await act(async () => button('.disclosure')?.click())
  try {
    await act(async () => vi.advanceTimersByTimeAsync(300))
  } finally {
    vi.useRealTimers()
  }
  expect(button('.accept')?.disabled).toBe(false)
  return { server, host, button }
}

it('records one local decision before its failed list reload and follows its sequence', async () => {
  const { server, host, button } = await openAcceptance(() =>
    json({ rule_id: 81, sequence: 2 }),
  )
  const release = server.hold()
  let olderPoll!: ReturnType<typeof askScanFeed>
  await act(async () => {
    olderPoll = askScanFeed()
  })
  const initialPolls = server.polls()
  await act(async () => button('.accept')?.click())
  await land()

  expect(server.polls()).toBe(initialPolls + 1)
  expect(host.querySelector('.failure [role="alert"]')?.textContent).toContain(
    'list reload failed',
  )
  expect(button('.accept')?.disabled).toBe(true)
  expect(host.querySelector('.accept-failure')).toBeNull()
  expect(status(host)).toBe('Oshi no Ko · Accepted — waiting to apply')
  await act(async () => {
    release()
    await olderPoll
  })

  server.answer(
    feed({
      ...complete,
      requested: 2,
      completed: 2,
      latest: { ...clean, first: 2, through: 2 },
    }),
  )
  await poll()
  expect(status(host)).toBe('Library updated after accepting Oshi no Ko')
})

it('updates the displayed title when the poll beats the accept response without announcing again', async () => {
  const acknowledgement = deferred<Response>()
  const { server, host, button } = await openAcceptance(
    () => acknowledgement.promise,
  )
  await act(async () => button('.accept')?.click())
  expect(button('.accept')?.textContent).toBe('Accepting…')

  server.answer(
    feed({
      ...complete,
      requested: 2,
      completed: 2,
      latest: { ...clean, first: 2, through: 2 },
    }),
  )
  vi.useFakeTimers()
  try {
    await poll()
    const announcement = host.querySelector('.proposal-status [role="status"]')
    expect(announcement?.textContent).toBe(
      'Library updated after accepting 1 proposal',
    )
    await act(async () => vi.advanceTimersByTimeAsync(3000))

    const liveChanges: MutationRecord[] = []
    const observe = new MutationObserver((changes) =>
      liveChanges.push(...changes),
    )
    if (!announcement) throw new Error('no completion announcement')
    observe.observe(announcement, {
      childList: true,
      characterData: true,
      subtree: true,
    })
    try {
      await act(async () =>
        acknowledgement.resolve(json({ rule_id: 81, sequence: 2 })),
      )
      await land()
      const title = host.querySelector('.proposal-status-line')
      expect(title?.textContent).toBe(
        'Library updated after accepting Oshi no Ko',
      )
      expect(
        title?.closest('[aria-hidden="true"], [aria-live], [role="status"]'),
      ).toBeNull()
      expect(host.querySelector('.proposal-status [role="status"]')).toBe(
        announcement,
      )
      expect(liveChanges).toHaveLength(0)
    } finally {
      observe.disconnect()
    }

    await act(async () => vi.advanceTimersByTimeAsync(1001))
    expect(host.querySelector('.proposal-status-line')?.textContent).toBe('')
  } finally {
    vi.useRealTimers()
  }
})
