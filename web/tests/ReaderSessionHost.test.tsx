import { act, type ReactNode, use, useEffect, useLayoutEffect } from 'react'
import {
  MemoryRouter,
  Route,
  Routes,
  useLocation,
  useNavigate,
  useNavigationType,
} from 'react-router'
import { afterEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import {
  BENEATH,
  BENEATH_ADDRESS,
  CAME_FROM,
  useBackTracker,
} from '../src/back'
import { ReaderDrawn } from '../src/keptPage'
import type { ReaderMediaKind } from '../src/nextVolume'
import {
  type ReaderHostProps,
  ReaderSessionHost,
} from '../src/ReaderSessionHost'
import type { VolumeTransitionRequest } from '../src/useVolumeBoundary'
import { mount } from './support/mount'

const SERIES = { id: 7, title: 'Seven' }
const SERIES_PATH = '/series/7?edition=raw&library=2'
const BENEATH_STATE = { [BENEATH]: '/series/7', [BENEATH_ADDRESS]: SERIES_PATH }
const MISSING = { kind: 'missing', work: 'vol-2' } as const

function setup(
  kind: ReaderMediaKind = 'comic',
  beneath: string | null = SERIES_PATH,
  drawOnActivation = false,
) {
  const readerPath = kind === 'comic' ? '/read' : '/book'
  const reportDrawn = vi.fn(() => location.pathname)
  const commitOutgoing = vi.fn()
  const request: VolumeTransitionRequest = {
    direction: 'next',
    hint: {
      slug: 'vol-2',
      currentShortLabel: 'Vol. 1',
      targetShortLabel: 'Vol. 2',
      targetTitle: 'Seven Vol. 2',
      carriedEditionKey: 'raw',
    },
    commitOutgoing,
    bottomClearance: 64,
  }
  const readers = new Map<string, ReaderHostProps>()
  const mounts = vi.fn<(work: string) => void>()
  function StubReader(props: ReaderHostProps) {
    useLayoutEffect(() => {
      readers.set(props.work, props)
      return () => {
        readers.delete(props.work)
      }
    }, [props])
    const { work } = props
    useEffect(() => {
      mounts(work)
    }, [work])
    const { staged, onDrawn } = props
    useLayoutEffect(() => {
      if (drawOnActivation && !staged) onDrawn()
    }, [staged, onDrawn])
    return <p data-work={work}>{work}</p>
  }

  let navigate: ReturnType<typeof useNavigate>
  let location: ReturnType<typeof useLocation>
  let arrival: ReturnType<typeof useNavigationType>
  function TrackLocation() {
    useBackTracker()
    navigate = useNavigate()
    location = useLocation()
    arrival = useNavigationType()
    return null
  }

  const host = mount(
    <MemoryRouter
      useTransitions
      initialEntries={
        beneath === null
          ? [`${readerPath}/vol-1`]
          : [
              beneath,
              {
                pathname: `${readerPath}/vol-1`,
                state: { ...BENEATH_STATE, [BENEATH_ADDRESS]: beneath },
              },
            ]
      }
    >
      <TrackLocation />
      <ReaderDrawn value={reportDrawn}>
        <Routes>
          <Route
            path={`${readerPath}/:work`}
            element={
              <ReaderSessionHost
                kind={kind}
                draw={(props) => <StubReader {...props} />}
              />
            }
          />
          <Route path="/series/:id" element={null} />
        </Routes>
      </ReaderDrawn>
    </MemoryRouter>,
  )
  const reader = (work: string) => {
    const props = readers.get(work)
    if (!props) throw new Error(`No reader for ${work}`)
    return props
  }
  const element = (work: string) => host.querySelector(`[data-work="${work}"]`)
  const button = (label: string) => {
    const button = [...host.querySelectorAll('button')].find(
      (element) => element.textContent === label,
    )
    if (!button) throw new Error(`No button named ${label}`)
    return button
  }
  return {
    host,
    reader,
    element,
    button,
    mounts,
    reportDrawn,
    commitOutgoing,
    location: () => location,
    arrival: () => arrival,
    navigate: (to: string) => navigate(to),
    start: (transition = request) =>
      act(() => reader('vol-1').onVolumeTransition?.(transition)),
  }
}

function pressEscape() {
  const event = new KeyboardEvent('keydown', {
    key: 'Escape',
    cancelable: true,
  })
  act(() => {
    window.dispatchEvent(event)
  })
  return event
}

afterEach(() => {
  window.history.replaceState(null, '')
  vi.useRealTimers()
})

describe('ReaderSessionHost', () => {
  it.each([
    ['comic', '/read/vol-2'],
    ['book', '/book/vol-2'],
  ] as const)(
    'promotes the mounted %s without losing the way back',
    (kind, path) => {
      const view = setup(kind)
      const outgoing = view.element('vol-1')
      act(() => view.reader('vol-1').onSeries(SERIES))
      view.start()

      const incoming = view.element('vol-2')
      const hidden = incoming?.closest('.reader-stage-hidden')
      expect(hidden?.getAttribute('aria-hidden')).toBe('true')
      expect(hidden?.hasAttribute('inert')).toBe(true)
      expect(view.element('vol-1')).toBe(outgoing)
      expect(outgoing?.parentElement?.hasAttribute('inert')).toBe(true)
      expect(outgoing?.parentElement?.style.pointerEvents).toBe('none')
      expect(outgoing?.closest('.reader-stage-hidden')).toBeNull()
      expect(view.reader('vol-1').inputLocked).toBe(true)
      const staged = view.reader('vol-2')
      expect(staged.staged).toBe(true)
      expect(staged.narrow).toStrictEqual({ library: 2 })
      expect(staged.handoff?.carriedEdition).toBe('raw')

      act(() => {
        staged.onSeries(null)
        staged.onDrawn()
        expect(view.reportDrawn).not.toHaveBeenCalled()
        expect(view.commitOutgoing).not.toHaveBeenCalled()
        staged.onReady?.()
        staged.onReady?.()
      })
      expect(view.commitOutgoing).toHaveBeenCalledTimes(1)
      expect(view.element('vol-1')).toBeNull()
      expect(view.element('vol-2')).toBe(incoming)
      expect(view.mounts.mock.calls).toEqual([['vol-1'], ['vol-2']])
      expect(incoming?.closest('.reader-stage-hidden')).toBeNull()
      expect(incoming?.parentElement?.hasAttribute('inert')).toBe(false)
      const promoted = view.reader('vol-2')
      expect(promoted.staged).toBe(false)
      expect(promoted.inputLocked).toBe(false)
      expect(promoted.leaveTo.phrase).toBe('the series')
      expect(view.location()).toMatchObject({
        pathname: path,
        state: BENEATH_STATE,
      })
      expect(view.arrival()).toBe('REPLACE')
      act(() => promoted.onDrawn())
      expect(view.reportDrawn).toHaveBeenCalledTimes(1)
      act(() => promoted.onLeave())
      expect(view.arrival()).toBe('POP')
      expect(view.location()).toMatchObject({
        pathname: '/series/7',
        search: '?edition=raw&library=2',
      })
    },
  )

  it('reports the promoted first draw against its new route', () => {
    const view = setup('book', SERIES_PATH, true)
    view.start()
    act(() => view.reader('vol-2').onReady?.())
    expect(view.reportDrawn.mock.results.map(({ value }) => value)).toEqual([
      '/book/vol-1',
      '/book/vol-2',
    ])
  })

  it('shows Cancel at 350 ms, clearing the outgoing chrome', () => {
    vi.useFakeTimers()
    const view = setup()
    view.start()
    const abandoned = view.reader('vol-2')
    act(() => vi.advanceTimersByTime(349))
    expect(view.host.querySelector('.volume-boundary-loading')).toBeNull()
    act(() => vi.advanceTimersByTime(1))
    const loading = view.host.querySelector<HTMLElement>(
      '.volume-boundary-loading',
    )
    expect(loading?.querySelector('[role="status"]')?.textContent).toBe(
      'Opening Vol. 2…',
    )
    expect(
      loading?.style.getPropertyValue('--volume-loading-bottom-clearance'),
    ).toBe('74px')
    act(() => view.button('Cancel').click())
    act(() => {
      abandoned.onReady?.()
      abandoned.onStageError?.(MISSING)
    })
    expect(view.host.querySelector('.volume-boundary-loading')).toBeNull()
    expect(view.host.querySelector('[role="dialog"]')).toBeNull()
    expect(view.element('vol-2')).toBeNull()
    expect(view.reader('vol-1').inputLocked).toBe(false)
    expect(view.commitOutgoing).not.toHaveBeenCalled()
    expect(view.location().pathname).toBe('/read/vol-1')
  })

  it('captures Escape before the active reader hears it', () => {
    const hear = vi.fn()
    window.addEventListener('keydown', hear)
    try {
      const view = setup()
      view.start()
      expect(pressEscape().defaultPrevented).toBe(true)
      expect(hear).not.toHaveBeenCalled()
      expect(view.element('vol-2')).toBeNull()
      expect(view.reader('vol-1').inputLocked).toBe(false)
      expect(view.commitOutgoing).not.toHaveBeenCalled()
      expect(view.location().pathname).toBe('/read/vol-1')
      expect(pressEscape().defaultPrevented).toBe(false)
      expect(hear).toHaveBeenCalledTimes(1)
    } finally {
      window.removeEventListener('keydown', hear)
    }
  })

  it.each(['Cancel', 'Back to Vol. 1'])(
    'leaves the history unchanged when %s is pressed with active user activation',
    (label) => {
      vi.useFakeTimers()
      const activation = { isActive: false }
      Object.defineProperty(navigator, 'userActivation', {
        configurable: true,
        value: activation,
      })
      try {
        const view = setup('comic', null)
        act(() => view.reader('vol-1').onSeries(SERIES))
        const before = view.location()
        view.start()
        act(() => {
          if (label === 'Cancel') vi.advanceTimersByTime(350)
          else view.reader('vol-2').onStageError?.(MISSING)
        })
        const button = view.button(label)
        activation.isActive = true
        act(() => {
          button.dispatchEvent(
            new PointerEvent('pointerdown', {
              bubbles: true,
              pointerType: 'mouse',
            }),
          )
        })
        expect(view.location()).toBe(before)
        act(() => button.click())
        expect(view.reader('vol-1').inputLocked).toBe(false)
        expect(view.location()).toBe(before)
        expect(view.arrival()).toBe('POP')

        act(() => {
          document.body.dispatchEvent(
            new KeyboardEvent('keydown', {
              key: 'ArrowRight',
              bubbles: true,
            }),
          )
        })
        expect(view.arrival()).toBe('PUSH')
        expect(view.location().state).toEqual({
          [BENEATH]: '/series/7',
          [BENEATH_ADDRESS]: '/series/7',
        })
      } finally {
        Reflect.deleteProperty(navigator, 'userActivation')
      }
    },
  )

  it('retries with a fresh staged reader and leaves through the original series', () => {
    const view = setup()
    act(() => view.reader('vol-1').onSeries(SERIES))
    view.start()
    const failed = view.reader('vol-2')
    act(() => failed.onStageError?.(MISSING))
    const dialog = view.host.querySelector('[role="dialog"]')
    expect(dialog?.getAttribute('aria-modal')).toBe('true')
    expect(dialog?.querySelector('h2')?.textContent).toBe(
      'Could not open Vol. 2',
    )
    expect(dialog?.querySelector('[role="alert"]')?.textContent).toBe(
      'The files of vol-2 are missing from every directory that held them. It opens again once a scan finds them.',
    )
    expect(document.activeElement).toBe(view.button('Back to Vol. 1'))
    expect(view.reader('vol-1').inputLocked).toBe(true)
    expect(view.element('vol-2')).toBeNull()
    act(() => view.button('Try again').click())
    expect(view.mounts.mock.calls).toEqual([['vol-1'], ['vol-2'], ['vol-2']])
    act(() => {
      failed.onReady?.()
      failed.onStageError?.(MISSING)
    })
    expect(view.host.querySelector('[role="dialog"]')).toBeNull()
    expect(view.reader('vol-2').staged).toBe(true)
    act(() => view.reader('vol-2').onStageError?.(MISSING))
    act(() => view.button('Back to the series').click())
    expect(view.location().pathname).toBe('/series/7')
    expect(view.commitOutgoing).not.toHaveBeenCalled()
  })

  it.each(['Back to Vol. 1', 'Escape'])(
    'recovers the still-mounted active reader with %s',
    (action) => {
      const view = setup()
      const outgoing = view.element('vol-1')
      view.start()
      act(() => view.reader('vol-2').onStageError?.(MISSING))
      if (action === 'Escape') pressEscape()
      else act(() => view.button(action).click())
      expect(view.host.querySelector('[role="dialog"]')).toBeNull()
      expect(view.element('vol-1')).toBe(outgoing)
      expect(view.reader('vol-1').inputLocked).toBe(false)
      expect(view.commitOutgoing).not.toHaveBeenCalled()
    },
  )

  it.each(['/read/vol-9', '/series/7'])(
    'ignores abandoned callbacks after navigating to %s',
    (path) => {
      const view = setup()
      view.start()
      const abandoned = view.reader('vol-2')
      act(() => view.navigate(path))
      expect(view.element('vol-2')).toBeNull()
      act(() => {
        abandoned.onReady?.()
        abandoned.onStageError?.(MISSING)
      })
      expect(view.location().pathname).toBe(path)
      expect(view.host.querySelector('[role="dialog"]')).toBeNull()
      expect(view.commitOutgoing).not.toHaveBeenCalled()
    },
  )

  it.each(['/read/vol-9', '/read/vol-1?another=entry'])(
    'does not let readiness replace %s before React commits the navigation',
    (path) => {
      const view = setup()
      view.start()
      const abandoned = view.reader('vol-2')
      act(() => {
        void view.navigate(path)
        abandoned.onReady?.()
        abandoned.onStageError?.(MISSING)
      })
      const { pathname, search } = view.location()
      expect(`${pathname}${search}`).toBe(path)
      expect(view.element('vol-2')).toBeNull()
      expect(view.host.querySelector('[role="dialog"]')).toBeNull()
      expect(view.commitOutgoing).not.toHaveBeenCalled()
    },
  )

  it('invalidates callbacks as soon as browser history traversal starts', () => {
    const view = setup()
    view.start()
    const abandoned = view.reader('vol-2')
    act(() => {
      window.dispatchEvent(new PopStateEvent('popstate'))
      abandoned.onReady?.()
      abandoned.onStageError?.(MISSING)
    })
    expect(view.location().pathname).toBe('/read/vol-1')
    expect(view.element('vol-2')).toBeNull()
    expect(view.host.querySelector('[role="dialog"]')).toBeNull()
    expect(view.commitOutgoing).not.toHaveBeenCalled()
  })

  it('shows Vol. 1 when a same-work navigation supersedes queued promotion', () => {
    const view = setup()
    view.start()
    const ready = view.reader('vol-2').onReady
    act(() => {
      ready?.()
      void view.navigate('/read/vol-1?another=entry')
    })
    expect(view.location()).toMatchObject({
      pathname: '/read/vol-1',
      search: '?another=entry',
    })
    expect(view.element('vol-2')).toBeNull()
    expect(view.reader('vol-1').inputLocked).toBe(false)
    expect(view.commitOutgoing).toHaveBeenCalledTimes(1)
  })

  it('stages a previous volume at its end without a malformed library grant', () => {
    const view = setup('comic', '/series/7?library=02')
    view.start({
      direction: 'previous',
      hint: {
        slug: 'earlier',
        currentShortLabel: 'Vol. 1',
        targetShortLabel: 'Vol. 0',
        targetTitle: 'Seven Vol. 0',
      },
      commitOutgoing: view.commitOutgoing,
    })
    expect(view.reader('vol-1').narrow).toBeUndefined()
    expect(view.reader('earlier').narrow).toBeUndefined()
    expect(view.reader('earlier').handoff?.landAtEnd).toBe(true)
  })

  it('passes ?edition=&page= handoff and preserves return to /works/:slug without rewriting to series', () => {
    const workAddress = '/works/vol-1'
    const view = setup('comic', workAddress)
    act(() => view.navigate('/read/vol-1?edition=en&page=14'))
    // Direct entry opened from /works/vol-1 via CAME_FROM state:
    expect(view.reader('vol-1').handoff).toEqual({
      startEdition: 'en',
      startPage: 14,
    })

    window.history.replaceState({ idx: 1 }, '')
    const fromWork = mount(
      <MemoryRouter
        initialEntries={[
          workAddress,
          {
            pathname: '/read/vol-1',
            search: '?edition=raw&page=7',
            state: {
              [CAME_FROM]: workAddress,
              [BENEATH_ADDRESS]: workAddress,
            },
          },
        ]}
      >
        <Routes>
          <Route
            path="/read/:work"
            element={
              <ReaderSessionHost
                kind="comic"
                draw={(props) => {
                  // Assert leaveTo phrase stays 'the work' even after series arrives.
                  return (
                    <button
                      type="button"
                      data-handoff={JSON.stringify(props.handoff)}
                      data-leave-to={props.leaveTo.phrase}
                      onClick={() => props.onSeries(SERIES)}
                    >
                      notify series
                    </button>
                  )
                }}
              />
            }
          />
        </Routes>
      </MemoryRouter>,
    )
    const btn = fromWork.querySelector('button')!
    expect(JSON.parse(btn.getAttribute('data-handoff')!)).toEqual({
      startEdition: 'raw',
      startPage: 7,
    })
    expect(btn.getAttribute('data-leave-to')).toBe('the work')
    act(() => btn.click())
    expect(
      fromWork.querySelector('button')?.getAttribute('data-leave-to'),
    ).toBe('the work')
  })

  describe('a book’s edition in a page reader’s address', () => {
    const WORK_PAGE = '/works/vol-1'
    const READ = '/read/vol-1?edition=novel&page=3'

    /** Both readers and the work page they are opened from, starting at `start`. */
    function setupReaders(start: string, book?: ReactNode) {
      const readers = new Map<string, ReaderHostProps>()
      const arrivals: string[] = []
      let navigate: ReturnType<typeof useNavigate>
      let location: ReturnType<typeof useLocation>
      function TrackLocation() {
        useBackTracker()
        navigate = useNavigate()
        const at = useLocation()
        location = at
        const arrival = useNavigationType()
        useEffect(() => {
          arrivals.push(`${arrival} ${at.pathname}${at.search}`)
        }, [arrival, at])
        return null
      }
      const host = (kind: ReaderMediaKind) => (
        <ReaderSessionHost
          kind={kind}
          draw={(props) => {
            readers.set(`${kind} ${props.work}`, props)
            return <p data-kind={kind}>{props.work}</p>
          }}
        />
      )
      const drawn = mount(
        <MemoryRouter useTransitions initialEntries={[start]}>
          <TrackLocation />
          <Routes>
            <Route path="/works/:slug" element={null} />
            <Route path="/series/:id" element={null} />
            <Route path="/read/:work" element={host('comic')} />
            <Route path="/book/:work" element={book ?? host('book')} />
          </Routes>
        </MemoryRouter>,
      )
      return {
        reader: (name: string) => {
          const props = readers.get(name)
          if (!props) throw new Error(`No reader for ${name}`)
          return props
        },
        kind: () =>
          drawn.querySelector('[data-kind]')?.getAttribute('data-kind'),
        arrivals,
        address: () => `${location.pathname}${location.search}`,
        state: () => location.state as unknown,
        open: (to: string, state?: object) =>
          act(async () => navigate(to, { state })),
        go: (steps: number) => act(async () => navigate(steps)),
        navigate: (to: string) => void navigate(to),
      }
    }

    /** A book reader whose code never arrives, so the page reader stays drawn. */
    const loading = new Promise<never>(() => {})
    const Loading = () => use(loading)

    /** With the page's activation live, as just after a click, or not. */
    function activated(isActive: boolean) {
      Object.defineProperty(navigator, 'userActivation', {
        configurable: true,
        value: { isActive },
      })
      onTestFinished(() => {
        Reflect.deleteProperty(navigator, 'userActivation')
      })
    }

    it.each([
      ['no state', undefined],
      ['a series page’s mark', BENEATH_STATE],
    ])(
      'replaces a book’s edition address with the book reader’s, and Back goes where the reader came from: %s',
      async (_, state) => {
        const view = setupReaders(WORK_PAGE)
        await view.open(READ, state)
        const before = view.state()
        await act(async () =>
          view.reader('comic vol-1').onBookEdition?.('novel'),
        )
        expect(view.address()).toBe('/book/vol-1?edition=novel')
        expect(view.arrivals.at(-1)).toBe('REPLACE /book/vol-1?edition=novel')
        expect(view.kind()).toBe('book')
        expect(view.reader('book vol-1').handoff).toEqual({
          startEdition: 'novel',
        })
        expect(view.state()).toEqual(before)
        await view.go(-1)
        expect(view.address()).toBe(WORK_PAGE)
      },
    )

    it('encodes the edition in the book reader’s address', async () => {
      const view = setupReaders('/read/vol-1?edition=a%26b')
      await act(async () => view.reader('comic vol-1').onBookEdition?.('a&b'))
      expect(view.reader('book vol-1').handoff).toEqual({ startEdition: 'a&b' })
    })

    it('leaves for the book reader once, and only from the address on screen', async () => {
      const twice = setupReaders(WORK_PAGE)
      await twice.open(READ)
      const { onBookEdition } = twice.reader('comic vol-1')
      expect(onBookEdition).toBeTypeOf('function')
      await act(async () => {
        onBookEdition?.('novel')
        onBookEdition?.('other')
      })
      expect(twice.address()).toBe('/book/vol-1?edition=novel')
      await act(async () => onBookEdition?.('other'))
      expect(twice.address()).toBe('/book/vol-1?edition=novel')

      const moved = setupReaders(WORK_PAGE)
      await moved.open(READ)
      const late = moved.reader('comic vol-1').onBookEdition
      await act(async () => {
        moved.navigate('/read/vol-9')
        late?.('novel')
      })
      expect(moved.address()).toBe('/read/vol-9')
      await act(async () => late?.('novel'))
      expect(moved.address()).toBe('/read/vol-9')
    })

    it('hands leaving for the book reader to no staged reader and to no book', () => {
      const pages = setup()
      pages.start()
      expect(pages.reader('vol-1').onBookEdition).toBeTypeOf('function')
      expect(pages.reader('vol-2').onBookEdition).toBeUndefined()
      expect(setup('book').reader('vol-1').onBookEdition).toBeUndefined()
    })

    it('puts no series page under a reader that is leaving for the book', async () => {
      activated(true)
      const view = setupReaders(READ)
      const { onBookEdition, onSeries } = view.reader('comic vol-1')
      await act(async () => {
        onBookEdition?.('novel')
        onSeries(SERIES)
      })
      expect(view.address()).toBe('/book/vol-1?edition=novel')
      expect(view.arrivals.filter((a) => a.startsWith('PUSH'))).toEqual([])
    })

    it('keeps the reader’s way out when the series arrives before the book is drawn', async () => {
      const view = setupReaders(READ, <Loading />)
      const { onBookEdition, onSeries } = view.reader('comic vol-1')
      await act(async () => {
        onBookEdition?.('novel')
        onSeries(SERIES)
      })
      expect(view.kind()).toBe('comic')
      expect(view.reader('comic vol-1').leavesToSeries).toBe(false)
    })

    it('puts no series page under it at an input before the book is drawn', async () => {
      activated(false)
      const view = setupReaders(READ, <Loading />)
      await act(async () => view.reader('comic vol-1').onSeries(SERIES))
      await act(async () => view.reader('comic vol-1').onBookEdition?.('novel'))
      expect(view.kind()).toBe('comic')
      activated(true)
      await act(async () => {
        document.body.dispatchEvent(
          new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true }),
        )
      })
      expect(view.arrivals).toEqual([`POP ${READ}`])
    })
  })
})
