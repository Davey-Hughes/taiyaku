/**
 * The sign-in gate: the one place a 401 is noticed, above the router.
 *
 * **The gate sits above the router, not inside `App`.** `main.tsx` renders
 * `<AppRoutes>`, and `/` is the library rather than the reader — so a
 * signed-out visitor landing on `/` would reach a screen that had never
 * registered `api.ts`'s `whenSignedOut` hook, see `library.ts`'s 401 turn into
 * "not signed in" in an alert banner, and have nowhere to go:
 * `<Navigate to="/" replace/>` sends every unknown path back to the same
 * place, and the only `<Login>` in the app would be mounted inside a reader
 * you had to already know a slug to reach. Spec C1 §5 says a 401 routes to the
 * login screen; §10's test list names it too.
 *
 * Three properties follow from the gate sitting above the router rather than
 * inside a screen:
 *
 * - **One registration of `whenSignedOut`.** That hook is a single module-level
 *   slot (see its doc for why), so two components registering means the last
 *   one to mount silently wins. One gate above every route is the only shape
 *   where that cannot happen.
 * - **Signing out unmounts everything below.** Resetting the reader's state by
 *   hand on sign-out would mean keeping a list of every field and every
 *   debounced writer to cancel, and an item missing from it — a pending
 *   correction, say — would write the previous reader's pairing into the
 *   shared sidecar under the next reader's session. An unmount cannot forget a
 *   field. The debounced writers, which unmounting alone would leave armed,
 *   are flushed by `hooks.ts`'s `useFlushOnHide` cleanup — at the unmount
 *   commit, which is before any next account can possibly have signed in, and
 *   against a session the server has just ended.
 * - **`me()` is asked once per page load, not once per screen.** Its answer is
 *   also the account's capabilities, which is what `Library` reads to decide
 *   whether the roots list belongs on screen at all.
 *
 * **Which page signs a person in is known before either is drawn.** A demo
 * server's offers a visit, or the form at `/?sign-in` (`Login.tsx`), and any
 * other's is the name and password form, so signed out and which of the two
 * are one state, and nothing is drawn while the server is asked, up to
 * `DEMO_WAIT_MS`. It is asked beside the account rather than after it, or
 * every signed-out load would wait a second round trip for its form.
 *
 * **Nothing here may import `App`.** `App` value-imports `resolver.ts`, which
 * value-imports `taiyaku-wasm` out of a gitignored directory — a module that
 * reaches it passes locally and breaks CI and every fresh clone. The gate takes
 * `children`, so the composition happens in `main.tsx` and this file stays
 * importable on its own.
 */
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
} from 'react'
import { useLocation, useNavigate } from 'react-router'
import {
  Unauthenticated,
  askDemo,
  me,
  whenSignedOut,
  type DemoAnswer,
  type Me,
} from './api'
import { forgetBack } from './back'
import { cancelBookHover } from './bookHover'
import { leaveBookPreload } from './bookPreload'
import { FORM_QUERY, GateContext } from './gate'
import { Login } from './Login'
import { forgetPositionSaves } from './positionSaves'
import { forgetDirectionSaves } from './readingDirection'
import { emptyReads } from './reads'
import { resetScanFeed } from './scanFeed'
import { forgetScroll } from './scrollKeeper'
import { forgetArrangementSaves } from './useArrangementSaves'
import { forgetVisitor, signedInAs, whenVisitorLeaves } from './visitorNotes'
import { forgetNotesWrites } from './notesTurns'

/** Nobody is signed in, and whether the server lets a demo's visitors in. */
interface SignedOut {
  demo: boolean
  /** The privacy policy the demo's page links to, where the server named one. */
  privacyUrl?: string
  /**
   * That may be wrong, so the server is asked while the page is on screen: a
   * session was refused, and the demo may have ended with it, or this page has
   * not heard which kind of server it is, or which policy it names.
   */
  asks?: boolean
}

/** The signed-out page that `answer` calls for. */
const pageFor = (answer: DemoAnswer | undefined): SignedOut => ({
  demo: answer?.open === true,
  privacyUrl: answer?.privacyUrl,
})

/** Somebody is, and whether they came in through a demo's page. */
interface SignedIn {
  account: Me
  fromDemo: boolean
}

/**
 * What the server says of itself as a demo, as the page loads. Asked twice where
 * the first got no answer: the name and password form is no use to a visitor,
 * and says nothing of reloading.
 */
const offersVisits = async () => (await askDemo()) ?? (await askDemo())

/**
 * How long a signed-out page waits to be drawn, or may still turn from the form
 * into a demo's page. After that the form stays: a page changed later would
 * take what was being typed with it.
 */
const DEMO_WAIT_MS = 1000

/** `answer`, or `undefined` where it takes longer than `DEMO_WAIT_MS`. */
const soon = (answer: Promise<DemoAnswer | undefined>) =>
  Promise.race([
    answer,
    new Promise<undefined>((resolve) => {
      setTimeout(resolve, DEMO_WAIT_MS)
    }),
  ])

/**
 * `children`, once `?sign-in` is out of the address. It goes once it has done
 * its work: Home's address is one people share, and with the query it would show
 * a stranger a form they have no password for.
 *
 * **Nothing is drawn until it has gone.** A reader's Back record writes the
 * address it was first drawn with into the history, so a query taken out under
 * a reader already drawn would come back.
 */
function WithoutFormQuery({ children }: { children?: ReactNode }) {
  const { pathname, search, hash, state } = useLocation()
  const navigate = useNavigate()
  const params = new URLSearchParams(search)
  const asksForForm = params.has(FORM_QUERY)
  params.delete(FORM_QUERY)
  const rest = params.toString()

  useLayoutEffect(() => {
    if (!asksForForm) return
    void navigate({ pathname, search: rest, hash }, { replace: true, state })
  }, [asksForForm, navigate, pathname, rest, hash, state])

  return asksForForm ? null : children
}

export interface GateProps {
  children?: ReactNode
  initialAccount?: Me
}

export function Gate({ children, initialAccount }: GateProps) {
  // `undefined` — not known yet, so nothing is drawn. A `SignedOut` — asked,
  // and signed out. A `SignedIn` — and its account's capabilities are the
  // context value. Three states rather than a boolean beside an account,
  // because two pieces of state can disagree and this cannot.
  const [who, setWho] = useState<SignedIn | SignedOut | undefined>(
    initialAccount && { account: initialAccount, fromDemo: false },
  )

  // Which `me()` answer is still wanted. Bumped by every ask and by teardown,
  // so a slow first answer cannot overwrite the fast answer to a later ask —
  // which is exactly what signing in does: `Login` calls `ask()` again while
  // the original may still be in flight under StrictMode's double mount.
  const asked = useRef(0)

  // What the server last said of itself as a demo: for whoever signs out of a
  // page that loaded signed in. A ref, since nothing on such a page is drawn
  // from it.
  const visits = useRef<DemoAnswer>(undefined)

  /**
   * Read the account. `loading` is the page load's ask, which also finds out
   * which sign-in page to draw where there is none; the sign-in page's own, once
   * the server has accepted, leaves the page it was sent from as it is. The
   * demo's page stays held until the promise settles: with `'signed in'` once
   * the account is read, and with `'signed out'`, which that page has something
   * to say about, where the server let this browser in and then did not know it.
   */
  const ask = useCallback((loading: boolean) => {
    asked.current += 1
    const id = asked.current
    const reading = me()
    const visiting = loading ? offersVisits() : undefined
    void visiting?.then((answer) => {
      visits.current = answer
    })
    return reading
      .then((account) => {
        if (asked.current !== id) return
        // The read store, the scan feed, the scroll keeper and the Back
        // record outlive the unmount below the gate, and what they keep was
        // the account's that read it: the feed's may be an administrator's,
        // naming paths.
        cancelBookHover()
        leaveBookPreload()
        emptyReads()
        resetScanFeed()
        forgetScroll()
        forgetBack()
        forgetPositionSaves()
        setWho((held) => ({
          account,
          fromDemo: held !== undefined && 'demo' in held && held.demo,
        }))
        return 'signed in'
      })
      .catch((why: unknown) => {
        if (asked.current !== id) return
        // Anything that is not "signed out" is still a reason not to load, but
        // it is worth seeing: a server that is down and a server that wants a
        // password look the same from a login screen otherwise.
        const signedOut = why instanceof Unauthenticated
        if (!signedOut) console.error(why)
        if (!visiting) return signedOut ? 'signed out' : undefined
        // Whatever the account's read failed with: a demo's page is right for
        // a visitor then too, and for an account still signed in the server
        // makes no visit and keeps its session.
        //
        // No later ask can overtake this one: nothing is drawn until it
        // answers, so there is no page to sign in from.
        void soon(visiting).then((answer) => setWho(pageFor(answer)))
      })
  }, [])

  // The one sign-out path, a 401's included (`refused`): emptied here, so an
  // answer still in flight for the account signing out is dropped when it
  // lands, and a book's notes write, an arrangement's save or a reading
  // direction's it left queued never goes under the next account.
  const leave = useCallback((refused: boolean) => {
    cancelBookHover()
    leaveBookPreload()
    emptyReads()
    resetScanFeed()
    forgetScroll()
    forgetBack()
    forgetNotesWrites()
    forgetArrangementSaves()
    forgetDirectionSaves()
    forgetPositionSaves()
    forgetVisitor()
    // Still `undefined` when the 401 is the page load's own: `ask` then says
    // which page to draw, and one drawn here first could be the wrong one. A
    // visitor's account is itself the answer that this was a demo.
    const heard = visits.current
    setWho((held) => {
      if (held === undefined || 'demo' in held) return held
      const page = pageFor(heard)
      const demo = page.demo || held.account.visitor === true
      return { ...page, demo, asks: heard === undefined || (demo && refused) }
    })
  }, [])
  const signOut = useCallback(() => leave(false), [leave])

  // Registered before the first `me()` below, and by declaration order rather
  // than by hope: React runs a component's effects top to bottom, so the hook
  // is in place before anything can 401 through it.
  useEffect(() => {
    whenSignedOut(() => leave(true))
  }, [leave])

  useEffect(() => whenVisitorLeaves(() => leave(true)), [leave])

  useEffect(() => {
    if (who !== undefined && 'account' in who) signedInAs(who.account)
  }, [who])

  // A server started again without `--demo` refuses every visitor, and an
  // ordinary account's session can be refused after such a start too. No answer
  // leaves the demo's page, whose button says so where the demo has ended. A
  // page that the server drew signed in asked nothing, so it asks here.
  useEffect(() => {
    if (who === undefined || !('demo' in who) || !who.asks) return
    let wanted = true
    const asking = who.demo ? askDemo() : soon(askDemo())
    void asking.then((answer) => {
      if (!wanted || answer === undefined) return
      visits.current = answer
      // `wanted` falls only once an account just read is drawn, and an answer
      // can land before that.
      setWho((held) =>
        held !== undefined && 'demo' in held ? pageFor(answer) : held,
      )
    })
    return () => {
      wanted = false
    }
  }, [who])

  useEffect(() => {
    if (initialAccount !== undefined) return
    ask(true)
    return () => {
      asked.current += 1
    }
  }, [ask, initialAccount])

  // **Nothing is drawn until sign-in is known.** Rendering the library first
  // and replacing it once `me()` answers would flash a broken grid at every
  // signed-out visitor, and `undefined` here is "not known yet" rather than a
  // third state anyone below has to handle.
  if (who === undefined) return null
  // `ask` rather than an optimistic `setWho`: the sign-in response carries no
  // account, only whether it worked, so the capabilities have to be read from
  // the server that just issued the session. `Login` stays on screen for that
  // one round trip, which is a form that has not gone away yet rather than a
  // blank page that has.
  if ('demo' in who)
    return (
      <Login
        onSignedIn={() => ask(false)}
        demo={who.demo}
        privacyUrl={who.privacyUrl}
      />
    )
  const { account, fromDemo } = who
  const guarded = (
    <GateContext value={{ who: account, signOut }}>{children}</GateContext>
  )
  return fromDemo ? <WithoutFormQuery>{guarded}</WithoutFormQuery> : guarded
}
