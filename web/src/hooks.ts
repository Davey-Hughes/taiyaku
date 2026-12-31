import {
  type RefObject,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import { createDecodeQueue, type DecodeQueue } from './decode'
import { initialPrefs, persistPrefs, type ReaderModule } from './module'
import { controlKind } from './keys'
import { nextTurns } from './modules/readouts'
import type { Mode } from './pairing'
import { markStrip, type StripMark } from './stripMotion'

/**
 * The plumbing `App.tsx` cannot express as a pure module: refs that mirror
 * state for a listener frozen at subscription, values built once for the
 * component's life, and subscriptions whose only decision is when to
 * re-subscribe.
 *
 * **This file is where the extraction map's Rule 2 is spent, and it is spent
 * on the condition that made it affordable.** That rule — a pure module beats
 * a custom hook — exists because a hook's branches can only be reached by
 * mounting something, so moving branching logic into one relabels uncovered
 * statements rather than covering them. Every hook below is mounted and
 * exercised by `hooks.test.tsx`, in `jsdom`, which is a project CI runs. A
 * hook added here without a test in that file is the failure Rule 2 names,
 * and the rule stands against it.
 *
 * **Nothing here reaches for a `Resolver`, a `Session` or the network.** Each
 * hook takes the plain values its own subscription depends on — the three
 * primitives a reading position is made of rather than the session holding
 * them — which is what keeps the dependency arrays honest: with the triggers
 * passed in as scalars, most of these need no `useExhaustiveDependencies`
 * suppression at all.
 */

/**
 * A ref that always holds the latest `value`, for a listener that cannot see
 * the render it was subscribed from.
 *
 * `App.tsx` subscribes its keydown listener once per load — deliberately, so
 * that a keypress does not tear the listener down and put it back — which
 * freezes that closure's view of every piece of state at the moment of
 * subscription. This is how each one the handler's guards read reaches it:
 * written in an effect after every commit, read through `.current` when a key
 * is actually pressed.
 *
 * The initial value is `value` itself rather than a separate seed, so there
 * is no window — however brief — where the ref disagrees with the render it
 * was created in.
 */
export function useLatest<T>(value: T): { readonly current: T } {
  const ref = useRef(value)
  useEffect(() => {
    ref.current = value
  }, [value])
  return ref
}

/**
 * A value built on the first render and kept for the component's life.
 *
 * `useRef(create())` is the wrong shape: a `useRef` argument is not lazy the
 * way `useState`'s initializer is, so it evaluates `create()` on *every*
 * render and throws all but the first away. For the two debounced writers
 * `App.tsx` builds that is not merely wasteful — each allocation carries its
 * own timer variable, and only the retained one's timer is ever armed.
 *
 * `useState(create)[0]` would also work and is rejected for what it implies:
 * a state slot advertises that something may set it, and nothing ever sets
 * these.
 *
 * `null` is the "not built yet" marker, so a `create` that returns `null`
 * would be called again on every render. Nothing here does, and a caller
 * that wanted to should say so with a wrapper object rather than teaching
 * this hook a second sentinel.
 */
export function useConstant<T>(create: () => T): T {
  const ref = useRef<T | null>(null)
  if (ref.current === null) ref.current = create()
  return ref.current
}

/**
 * True while the component that calls it is drawn. A write's answer that
 * comes once it is not has no form left to be drawn in, so the component
 * hands a refusal up instead of drawing it.
 */
export function useDrawn(): { readonly current: boolean } {
  const drawn = useRef(false)
  useEffect(() => {
    drawn.current = true
    return () => {
      drawn.current = false
    }
  }, [])
  return drawn
}

/**
 * How long a write may be out before what sent it is drawn waiting. One that
 * answers sooner is never drawn so: a wait painted for a frame or two reads
 * as the buttons flashing their words and borders, not as a wait.
 */
export const WAIT_DRAWN_AFTER_MS = 200

/**
 * Whether `waiting` has held for `WAIT_DRAWN_AFTER_MS`, and so is drawn: a
 * button's "…ing" words and the held look of what the wait holds, or a
 * sentence that says what is awaited. False from the render in which
 * `waiting` falls. Only the drawing waits: what keeps a second press from
 * sending again, or a held control from acting, is the caller's, and must
 * hold from the first press.
 */
export function useDrawnWait(waiting: boolean): boolean {
  const [long, setLong] = useState(false)
  // Reset while rendering, not in an effect: React renders the caller again
  // before its children, so the render that ends a drawn wait is the only
  // one its children see. From an effect, a page whose body replaces its
  // "Loading…" would draw that body twice (`usePage`).
  if (!waiting && long) setLong(false)
  useEffect(() => {
    if (!waiting) return
    const timer = setTimeout(() => setLong(true), WAIT_DRAWN_AFTER_MS)
    return () => clearTimeout(timer)
  }, [waiting])
  return waiting && long
}

/**
 * Moves focus to `box` when `held` comes on while `button` has it. Each
 * caller makes `button` `disabled` while `held` is true (not `aria-disabled`,
 * as `HeldButton`'s `held` does) or stops drawing it, and a browser moves
 * focus off a control that becomes disabled, or goes, to the page. `box` is
 * where the person goes on from: where the value that disables the button
 * is changed, where a refusal that ends the wait holding it is put right, or
 * the control a dialog has left. Whether the button has focus is read as the
 * render that holds it is drawn, before a browser can move focus off it.
 */
export function useFocusLeavesHeld(
  held: boolean,
  button: RefObject<HTMLElement | null>,
  box: RefObject<HTMLElement | null>,
): void {
  const heldWas = useRef(held)
  const takesFocus =
    held &&
    !heldWas.current &&
    button.current !== null &&
    button.current === document.activeElement
  useLayoutEffect(() => {
    heldWas.current = held
    if (takesFocus) box.current?.focus()
  })
}

/**
 * A decode queue, rebuilt whenever its concurrency cap changes.
 *
 * The settings panel can tune `maxConcurrent` live, and a queue whose cap was
 * baked in at mount would make that one field the exception to "change a
 * setting, confirm it takes effect" every other prefetch setting already
 * satisfies. Rebuilding drops nothing already in flight: a job queued against
 * the old instance keeps running under its old cap, and this only changes
 * which instance the *next* `run` call goes to.
 *
 * The effect runs on mount as well as on a change, so the queue the
 * initializer built is replaced by an identical one on the first commit.
 * That is one wasted allocation at mount and it is deliberate: the
 * alternative is a "have I run before" ref whose only job is to save it.
 */
export function useDecodeQueue(maxConcurrent: number): DecodeQueue {
  const [queue, setQueue] = useState<DecodeQueue>(() =>
    createDecodeQueue(maxConcurrent),
  )
  useEffect(() => {
    setQueue(createDecodeQueue(maxConcurrent))
  }, [maxConcurrent])
  return queue
}

/** What each cell of a two-page group is currently drawing, by cell. */
export interface DrawnSrcs {
  first?: string
  second?: string
}

/**
 * What the two cells of `two` mode are actually drawing, reported by each
 * `PageView` as it presents, and emptied by a pair held back as it mounts.
 *
 * Read by what stands outside `GroupView` and follows the picture: the note
 * overlay (`PageAnnotations`' `drawn`).
 *
 * **A report that changes nothing returns the same object.** Every
 * `PageView` reports on every present, including the ones that present what
 * they were already drawing, and a fresh object for each would re-render the
 * whole page area for no visible change.
 *
 * The setter is rebuilt on every render rather than memoised: `GroupView`
 * passes it down to two `PageView`s that wrap it in fresh closures of their
 * own regardless, so a stable identity here would buy nothing and would
 * change how often anything downstream re-runs.
 */
export function useDrawnSrcs(): [
  DrawnSrcs,
  (cell: 'first' | 'second', src: string | undefined) => void,
] {
  const [drawn, setDrawn] = useState<DrawnSrcs>({})
  const show = (cell: 'first' | 'second', src: string | undefined) =>
    setDrawn((was) => (was[cell] === src ? was : { ...was, [cell]: src }))
  return [drawn, show]
}

/**
 * Every registered module's preference slice, loaded once and persisted on
 * every change.
 *
 * Persisted from an effect rather than inside the setter's callers: several
 * of them update this with a functional updater, and an updater must stay
 * pure (React may invoke it more than once, e.g. under StrictMode), so the
 * `save` side effect lives here instead.
 *
 * Writes every module's slice on any one module's change rather than diffing
 * for the one that actually moved: `save` is a cheap serialise plus a
 * `setItem` on a handful of small objects, so "persist the whole map, always"
 * costs nothing measurable and cannot drift from which id actually changed
 * the way a hand-maintained diff could.
 *
 * Loaded once, from the initializer: there is exactly one work for the
 * reader's lifetime, so there is nothing to reload against. `modules` and
 * `save` are in the effect's dependencies rather than suppressed out of it —
 * both are module-level constants at the one call site, so naming them costs
 * nothing and keeps the array honest.
 */
export function usePrefsMap(
  modules: ReaderModule<unknown>[],
  load: (id: string, defaults: object) => object,
  save: (id: string, prefs: object) => void,
): [
  Record<string, object>,
  React.Dispatch<React.SetStateAction<Record<string, object>>>,
] {
  const [map, setMap] = useState<Record<string, object>>(() =>
    initialPrefs(modules, load),
  )
  useEffect(() => {
    persistPrefs(modules, map, save)
  }, [modules, map, save])
  return [map, setMap]
}

/**
 * The window's width, tracked rather than read once.
 *
 * "Is there room beside the page" stops being true the moment somebody
 * resizes the window, and a layout that only answered at load would crush the
 * page until the next reload.
 *
 * `fallback` is what a document-less environment gets. It is not dead code
 * on the way to a server renderer that does not exist: a `window.innerWidth`
 * read at module evaluation time is the shape that throws under any
 * pre-render, and answering a width instead is a one-token guard against a
 * whole class of it.
 */
export function useWindowWidth(fallback: number): number {
  const [width, setWidth] = useState(() =>
    typeof window === 'undefined' ? fallback : window.innerWidth,
  )
  useEffect(() => {
    const onResize = () => setWidth(window.innerWidth)
    window.addEventListener('resize', onResize)
    return () => window.removeEventListener('resize', onResize)
  }, [])
  return width
}

/** Something with a pending write that can be forced through early. */
interface Flushable {
  flush(): void
}

/**
 * Send both pending writes before the page can go away.
 *
 * A pending write must survive the tab going away, not just the session
 * staying open. `visibilitychange` firing `hidden` is the modern, reliable
 * signal for that — it fires on mobile when a tab is backgrounded or the app
 * is switched away from, which is precisely where `beforeunload` is
 * unreliable (many mobile browsers never fire it at all) and is increasingly
 * discouraged since it also blocks the back/forward cache.
 *
 * `pagehide` is added alongside it, not instead of it, for the cases
 * `visibilitychange` itself doesn't cover — some browsers route a direct
 * close of a background tab through `pagehide` without a preceding
 * `visibilitychange`. Either one flushing is enough to be safe, and both
 * firing for the same close is not a double write: a `Debounced.flush`
 * clears the pending call the moment it sends, so whichever runs second
 * finds nothing left to flush.
 *
 * Two named parameters rather than a list, because the order is the argument:
 * the note goes second only in the reading, never in the outcome — a
 * half-typed note is worth more than a page number, and it is the one thing
 * here that cannot be recomputed from anything.
 *
 * **The cleanup flushes as well as unsubscribing, which is the third way the
 * reader leaves.** Without the flush a pending write would survive its own
 * component: `App.tsx`'s two debounces would be left armed and could fire
 * `putProgress` or `putNotes` up to 700 ms after the thing that scheduled
 * them had gone.
 *
 * **`App` unmounts for three ordinary reasons, and this cleanup is what
 * covers all three.** Leaving the reader for the library unmounts it, so does
 * moving between works — `Routes.tsx`'s `<App key={work}>` — and so does
 * signing out, which is `Gate.tsx` dropping everything below it. That last one
 * is the one with teeth: a timer firing after a sign-out would write the
 * previous reader's work under whoever had signed in by then. Flushing here
 * closes that without a separate list of writers to keep complete, because the
 * flush happens *at* the unmount commit — the account cannot have changed
 * yet. The place goes out under the session that just ended; the note is not
 * sent, and stays kept for its account in this browser (`notesTurns.ts`).
 *
 * **Flush and not cancel, at both call sites, for two different reasons.** For
 * the position, cancelling would drop the last turn a reader made and reopen
 * them a page or two back — small, but a loss with nothing bought for it,
 * where flushing costs one `PUT` the tab was going to send anyway (and
 * `putProgress` carries `keepalive: true` precisely so it lands). For the
 * note, cancelling would leave up to 700 ms of prose in this browser alone
 * (`keptNotes.ts`), or nowhere where the account is not known or the browser
 * refuses its storage. `cancel` is for undo and delete, which write at once
 * what the pending write would have.
 *
 * Flushing also stays correct if this cleanup ever runs for something other
 * than an unmount. It does not today: both arguments come from `useConstant`,
 * so the dependencies below never change identity. But if one day they did,
 * an early flush is a write sent a moment sooner, and an early cancel is a
 * reader's work deleted.
 */
export function useFlushOnHide(
  position: Flushable,
  notes: Flushable,
  enabled = true,
): void {
  useEffect(() => {
    if (!enabled) return
    function onVisibilityChange() {
      if (document.visibilityState === 'hidden') {
        position.flush()
        notes.flush()
      }
    }
    const onHide = () => {
      position.flush()
      notes.flush()
    }
    document.addEventListener('visibilitychange', onVisibilityChange)
    window.addEventListener('pagehide', onHide)
    return () => {
      document.removeEventListener('visibilitychange', onVisibilityChange)
      window.removeEventListener('pagehide', onHide)
      position.flush()
      notes.flush()
    }
  }, [position, notes, enabled])
}

/**
 * Write the reading position whenever it moves, and never on the load that
 * restored it.
 *
 * **The first run is skipped, and exactly the first.** The load that opens a
 * work sets the position this was just told, so writing it back would be a
 * pointless `PUT` on every load. `restored` skips that one run and no other:
 * it is not a general "have things settled" guard, and a second skip would
 * silently lose a real page turn.
 *
 * **The three parts of the position are passed as scalars, and that is what
 * makes the dependency array honest.** Taking the whole session would need an
 * `useExhaustiveDependencies` suppression to explain that the session must
 * *not* join the array — a session's identity changes on every swap too, and
 * a swap is not a navigation (it assigns `viewing` and nothing else), so
 * depending on the object would write progress every time a reader merely
 * peeked at another edition. With the three fields handed in there is no
 * object to be tempted by and no suppression to read past.
 */
export function useProgressWrite(
  work: string | undefined,
  edition: string | undefined,
  slot: number | undefined,
  write: (work: string, position: { edition: string; slot: number }) => void,
): void {
  const restored = useRef(false)
  useEffect(() => {
    if (work === undefined || edition === undefined || slot === undefined)
      return
    if (!restored.current) {
      restored.current = true
      return
    }
    write(work, { edition, slot })
  }, [work, edition, slot, write])
}

/** When this reader opened the reader, and every page turn since. */
export interface ReadingClock {
  /** Fixed at mount — "since this reader opened the reader", not since the sidecar loaded. */
  startedAt: number
  /** Turn timestamps, newest last, bounded by `nextTurns`. */
  turns: { readonly current: number[] }
}

/**
 * The reading-time readout's raw material: a start, a log of turns, and the
 * heartbeat that makes an estimate derived from them actually tick.
 *
 * **The first run is skipped.** Recording the session load itself as a turn
 * makes the interval between mount and the sidecar finishing to load look
 * like a page turn, so the estimate would be derived entirely from load
 * latency before a single arrow key had been pressed. `nextTurns` — pure, and
 * covered by `readouts.test.ts` — is what actually skips; this only decides
 * when to ask.
 *
 * **A swap is not a turn.** Only the authority's edition and slot are
 * passed, so peeking at another edition records nothing: `swap` assigns
 * `viewing` alone, and counting it would inflate the pace with moves that
 * were not reading.
 *
 * `tickMs` rather than a second: the display is minute-granularity, so
 * anything finer re-renders for a change nobody could see. The interval is
 * why this holds a `useState` it never reads — nothing else re-renders as
 * time passes, because a ref changing never triggers one.
 */
export function useReadingClock(
  edition: string | undefined,
  slot: number | undefined,
  tickMs: number,
): ReadingClock {
  const turns = useRef<number[]>([])
  const restored = useRef(false)
  useEffect(() => {
    if (edition === undefined || slot === undefined) return
    const skip = !restored.current
    restored.current = true
    turns.current = nextTurns(turns.current, Date.now(), skip)
  }, [edition, slot])

  const startedAt = useRef(Date.now())
  const [, tick] = useState(0)
  useEffect(() => {
    const id = setInterval(() => tick((t) => t + 1), tickMs)
    return () => clearInterval(id)
  }, [tickMs])

  return { startedAt: startedAt.current, turns }
}

/** The keys a browser scrolls with. */
export const SCROLL_KEYS = new Set([
  'ArrowDown',
  'ArrowUp',
  'PageDown',
  'PageUp',
  'Home',
  'End',
  ' ',
])

/**
 * What `useScrollToCurrent` needs to keep the strip where it put it.
 *
 * A page's true height is known only once its image has come, and any page
 * above moves the reader's as it comes. So the strip is put back whenever its
 * size changes, until the reader moves it. From then on the browser's own
 * scroll anchoring keeps what they see; it stands down before, when what is
 * on screen may not be their page yet.
 */
export interface StripHold {
  /** The box the strip scrolls in. */
  area: RefObject<HTMLElement | null>
  /**
   * Kept until the reader moves the strip: a scroll till then is not theirs.
   * Puts the strip back at once, for what asks where it stands: a page above
   * can have moved it since the last frame.
   */
  putBack: RefObject<(() => void) | undefined>
  /** Rest at the strip's end, not at the current group: a volume entered from its end. */
  atEnd: boolean
}

// A wheel taken by the strip has already moved it when the listener for a
// finish runs. Count from after the correction, but before that movement.
const wheelStarts = new WeakMap<Event, StripMark>()
export function correctedWheelStart(event: Event) {
  const start = wheelStarts.get(event)
  // Each observer tracks subsequent resizes on its own mark.
  return start && { ...start }
}

/**
 * Keep the reading position on screen while every group is mounted at once.
 *
 * Scroll mode mounts the whole volume, so — unlike single and two-page mode,
 * where only the current group is ever rendered — nothing else puts the
 * reader's position on screen. Without this, entering scroll mode at slot 150
 * shows slot 0, the top of the list. The returned ref goes on whichever
 * rendered group is the current one.
 *
 * Deliberately *not* the reverse: this does not write the position from where
 * the reader scrolls to by hand. That needs an `IntersectionObserver` over
 * every mounted group, which is real work left to a later milestone.
 */
export function useScrollToCurrent(
  mode: Mode,
  authority: string | undefined,
  slot: number | undefined,
  viewing: string | undefined,
  onProgrammaticScroll?: (scroll: () => void) => void,
  hold?: StripHold,
): RefObject<HTMLDivElement | null> {
  const current = useRef<HTMLDivElement>(null)
  const scrollCallback = useRef(onProgrammaticScroll)
  scrollCallback.current = onProgrammaticScroll
  const atEnd = hold?.atEnd === true
  // Before the paint: a frame of the strip's top would show the wrong page,
  // and ask for the images there.
  // biome-ignore lint/correctness/useExhaustiveDependencies: `authority`, `slot` and `viewing` are triggers, not closure reads — the body touches only `mode`, `atEnd` and the refs, and exists to re-scroll when the position changes. Removing them, which is what this rule suggests, would leave scroll mode never following the reader.
  useLayoutEffect(() => {
    if (mode !== 'scroll') return
    const scroll = (run: () => void) => {
      if (scrollCallback.current) scrollCallback.current(run)
      else run()
    }
    const host = hold?.area.current
    const toEnd = () => {
      if (host) host.scrollTop = host.scrollHeight
    }
    scroll(
      atEnd ? toEnd : () => current.current?.scrollIntoView({ block: 'start' }),
    )
    const column = current.current?.parentElement
    if (!hold || !host || !column || typeof ResizeObserver === 'undefined')
      return

    // Read once: the bars change it as they come and go, and a page that
    // loads after that must not move the strip by a bar's height.
    const padding = Number.parseFloat(getComputedStyle(host).scrollPaddingTop)
    const toCurrent = () => {
      const group = current.current
      if (!group) return
      const off = () =>
        group.getBoundingClientRect().top -
        host.getBoundingClientRect().top -
        (padding || 0)
      host.scrollTop += off()
      // A strip rests on whole pixels, so it can stop a part of one short.
      // With that much of the page before in view, the browser would hold on
      // to that page once the reader's hand is on the strip, and let theirs go
      // as it comes. The bound is less than the least part a box can stand at.
      if (off() > 0.01) host.scrollTop += 1
    }
    const measure = () => {
      const top = host.scrollTop
      const group = current.current?.getBoundingClientRect()
      const room = host.scrollHeight
      const from = host.getBoundingClientRect().top - top
      return {
        top,
        room,
        view: host.clientHeight,
        /** Where in the strip's length the place is, wherever it is scrolled. */
        place: atEnd ? room : (group?.top ?? 0) - from,
      }
    }
    let put = measure()
    const putBack = () => {
      scroll(atEnd ? toEnd : toCurrent)
      put = measure()
    }
    const resized = new ResizeObserver(putBack)
    const stop = () => {
      hold.putBack.current = undefined
      resized.disconnect()
      host.style.overflowAnchor = ''
      // WebKit picks the page to hold on to as it next lays the strip out. If
      // that is for a page above that came, it picks too late and lets go of
      // the reader's. Asking for the offset lays it out now.
      void host.scrollTop
      host.removeEventListener('wheel', onWheel, true)
      host.removeEventListener('touchmove', release)
      host.removeEventListener('pointerdown', onPress)
      host.removeEventListener('scroll', onScroll, true)
      document.removeEventListener('keydown', onKey)
    }
    // What the reader has scrolled is theirs to keep, unless the strip ends
    // sooner than it did and the browser moved it to its new end.
    const scrolled = ({ top, room, view }: ReturnType<typeof measure>) => {
      const end = room - view
      return end < put.room - put.view && top >= end - 1 ? 0 : top - put.top
    }
    // A page can have come since the strip was last put back, too late for the
    // browser to anchor.
    const release = () => {
      const now = measure()
      stop()
      if (Math.abs(now.place - put.place) < 1) return false
      const theirs = scrolled(now)
      putBack()
      // Not by `scroll`, whose moves are the app's own.
      if (theirs) host.scrollTop += theirs
      return host.scrollTop !== now.top
    }
    const onWheel = (event: WheelEvent) => {
      // WebKit drops the native wheel movement if we change the offset in
      // dispatch. A later correction can interrupt Firefox's scroll instead.
      if (
        !release() ||
        !event.isTrusted ||
        !event.cancelable ||
        event.defaultPrevented ||
        event.ctrlKey ||
        event.shiftKey ||
        event.metaKey ||
        event.altKey ||
        event.deltaMode !== WheelEvent.DOM_DELTA_PIXEL ||
        Math.abs(event.deltaX) >= Math.abs(event.deltaY)
      )
        return
      event.preventDefault()
      wheelStarts.set(event, markStrip(host))
      host.scrollTop += event.deltaY
    }
    // A press on the strip itself and on no page is one on its scrollbar.
    // Not a touch there, which may be a tap: one that moves says so itself.
    const onPress = (event: PointerEvent) => {
      if (event.target === host && event.pointerType !== 'touch') release()
    }
    // On the document: the browser scrolls the strip last clicked, wherever
    // the focus is. Not a key a control has for itself, nor one pressed in
    // another reader, while this one waits behind it for its turn.
    const onKey = (event: KeyboardEvent) => {
      if (
        SCROLL_KEYS.has(event.key) &&
        controlKind(event.target) === 'none' &&
        !host.closest('[inert]')
      )
        release()
    }
    // Any other way of scrolling, a screen reader's say. Not where the size
    // has changed too: the browser moves a strip that got shorter by itself.
    const onScroll = () => {
      const now = measure()
      if (
        Math.abs(now.top - put.top) > 1 &&
        now.room === put.room &&
        now.view === put.view
      )
        stop()
    }
    hold.putBack.current = () => {
      // The reader can have scrolled with no event of it yet.
      if (Math.abs(scrolled(measure())) > 1) release()
      else putBack()
    }
    host.style.overflowAnchor = 'none'
    resized.observe(column)
    resized.observe(host)
    host.addEventListener('wheel', onWheel, { capture: true, passive: false })
    host.addEventListener('touchmove', release, { passive: true })
    host.addEventListener('pointerdown', onPress)
    // Captured, to answer before the listeners that ask whose scroll it was.
    host.addEventListener('scroll', onScroll, { passive: true, capture: true })
    document.addEventListener('keydown', onKey)
    return stop
  }, [mode, atEnd, authority, slot, viewing])
  return current
}
