import type { MouseEvent } from 'react'
import {
  useCallback,
  useContext,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import {
  type Location,
  UNSAFE_NavigationContext,
  useLocation,
  useNavigate,
} from 'react-router'
import { narrowParam, sameNarrow } from './library'
import { libraryReads } from './pageReads'
import { useOnReveal } from './pageSlot'
import { entryOf, type PreparedReads, prepareReads } from './reads'
import { TO_TOP } from './scrollKeeper'

export type LibraryClick = (
  event: MouseEvent<HTMLAnchorElement>,
  to: string,
) => void

interface Handoff {
  from: Location
  to: string
  at?: Location
  entries: PreparedReads
}

/** Read an unseen Library destination before an ordinary link takes us there. */
export function useLibraryLinks() {
  const location = useLocation()
  const navigate = useNavigate()
  const { navigator } = useContext(UNSAFE_NavigationContext)
  // BrowserRouter and MemoryRouter supply history as the navigator. Read
  // its location only when completing a click: it has moved before React
  // necessarily commits a navigation's new location.
  const history =
    'location' in navigator ? (navigator as { location: Location }) : undefined
  const pending = useRef<{ to: string; cancel: () => void } | undefined>(
    undefined,
  )
  const [waiting, setWaiting] = useState<{ from: Location; to: string }>()
  const [handoff, setHandoff] = useState<Handoff>()
  const stopPending = useCallback(() => {
    pending.current?.cancel()
    pending.current = undefined
  }, [])
  const cancel = useCallback(() => {
    stopPending()
    setWaiting(undefined)
  }, [stopPending])
  useOnReveal(() => {
    cancel()
    setHandoff(undefined)
  })
  const address = `${location.pathname}${location.search}`
  const prepared = handoff?.to === address ? handoff.entries : undefined
  const waitingFor = waiting?.from === location ? waiting.to : undefined

  if (waiting !== undefined && waiting.from !== location) setWaiting(undefined)

  if (handoff !== undefined && handoff.from !== location) {
    if (handoff.at === undefined && prepared !== undefined) {
      setHandoff({ ...handoff, at: location })
    } else if (handoff.at !== location) {
      setHandoff(undefined)
    }
  }

  // biome-ignore lint/correctness/useExhaustiveDependencies: the location is a cancellation signal, including when the slot is hidden under a reader.
  useLayoutEffect(() => stopPending, [location, stopPending])

  const switching = waitingFor !== undefined
  useEffect(() => {
    if (!switching) return
    const onKey = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && !event.defaultPrevented) cancel()
    }
    document.addEventListener('keydown', onKey)
    return () => document.removeEventListener('keydown', onKey)
  }, [switching, cancel])

  const follow: LibraryClick = (event, to) => {
    if (
      event.defaultPrevented ||
      event.button !== 0 ||
      event.metaKey ||
      event.altKey ||
      event.ctrlKey ||
      event.shiftKey ||
      history === undefined ||
      location.pathname !== '/'
    ) {
      return
    }
    if (pending.current !== undefined && to === address) {
      event.preventDefault()
      cancel()
      return
    }
    if (pending.current?.to === to) {
      event.preventDefault()
      return
    }
    stopPending()
    const narrow = narrowParam(new URLSearchParams(to.split('?')[1]))
    const current = narrowParam(new URLSearchParams(location.search))
    if (
      narrow === 'invalid' ||
      (current !== 'invalid' && sameNarrow(narrow, current))
    ) {
      setWaiting(undefined)
      return
    }
    const reads = libraryReads(narrow)
    if (
      reads.every((read) => {
        const entry = entryOf<unknown>(read)
        return entry !== undefined && !entry.stale && entry.answer !== undefined
      })
    ) {
      setWaiting(undefined)
      return
    }

    event.preventDefault()
    const wanted = () => history.location.key === location.key
    const arrival = prepareReads(reads, wanted)
    const request = { to, cancel: arrival.cancel }
    pending.current = request
    setWaiting({ from: location, to })
    void arrival.entries.then((entries) => {
      if (pending.current !== request) return
      const canShow =
        wanted() &&
        entries !== undefined &&
        reads.every(
          (read) => entryOf<unknown>(read) === entries.get(read.address),
        )
      pending.current = undefined
      setWaiting(undefined)
      if (!canShow) return
      setHandoff({ from: location, to, entries })
      void navigate(to, { state: TO_TOP })
    })
  }

  return {
    cancel,
    follow,
    prepared,
    waitingFor,
  }
}
