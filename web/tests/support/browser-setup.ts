/**
 * Tells React it is running inside a test that uses `act`, empties the read
 * store (`reads.ts`), the scan feed (`scanFeed.ts`) and the scroll keeper
 * (`scrollKeeper.ts`) after each test, and before each test in a real browser
 * scrolls the document to its top and cuts Chromium's history to one entry.
 * There it also empties the browser's storage as each test file starts.
 *
 * **The flag changes what React reports, not what `act` does.** Without it,
 * `act` still flushes the updates and effects it wraps before it returns; the
 * flag is read only by the code choosing which warning to print. Unset, React
 * logs "The current testing environment is not configured to support
 * act(...)" for an update scheduled inside an `act`, and nothing for one
 * scheduled outside it. Set, the first goes quiet and the second is reported:
 * "An update to X inside a test was not wrapped in act(...)", which says a
 * state change landed where no `act` was waiting for it.
 *
 * Set for both projects that render, `browser` and `jsdom`; the `node` project
 * renders nothing.
 *
 * A warning fails nothing, so it helps only if the output is read. Vitest
 * prints a passing test's console output under its `default` reporter, and
 * picks its `minimal` reporter instead, which hides it, when it detects an
 * agent running it — pass `--reporter=default` to see these.
 */
import * as React from 'react'
import { act } from 'react'
import { afterEach, beforeEach } from 'vitest'
import { emptyReads } from '../../src/reads'
import { forgetScroll } from '../../src/scrollKeeper'

declare global {
  // eslint-disable-next-line no-var
  var IS_REACT_ACT_ENVIRONMENT: boolean
}

globalThis.IS_REACT_ACT_ENVIRONMENT = true

// The real ones, kept from a test that ends on fake timers.
const later = globalThis.setTimeout
const clock = performance.now.bind(performance)

/** Whether React holds the queue of an `act` call, which it says only here. */
const queueHeld = () =>
  (
    React as unknown as Record<
      '__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE',
      { actQueue: unknown }
    >
  ).__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE.actQueue !==
  null

/**
 * Whether an `act` call is open. One that ended by throwing leaves its queue
 * held, and an empty `act` lets go of that, but not of an open call's.
 */
const actOpen = () => {
  if (queueHeld()) act(() => {})
  return queueHeld()
}

/**
 * How long `actEnded` waits, in ms: within Vitest's limit for a hook, 10 s in
 * jsdom and 30 s in a browser, where a press can take seconds.
 */
const ACT_WAIT = navigator.userAgent.includes('jsdom') ? 8000 : 24_000

/**
 * How long a stopped test must open no `act`, in ms, to count as over: it can
 * wait outside one, for a frame or a glide, and go on to open another.
 */
const QUIET = 1000

/** An `act` of this file never ended: waiting again would only be slow. */
let stuck = false

/**
 * Waits until no `act` call is open, and after a stopped test until it seems
 * over. Vitest stops waiting for a test at its time limit but cannot stop the
 * test. Were an `act` of its own to overlap one of the next test, the two
 * would end out of order, and React would count one open from then on: it
 * would draw nothing the tests after them set (O1019).
 */
async function actEnded(stopped: boolean) {
  const from = clock()
  let last = stopped ? from : -Infinity
  while (!stuck) {
    if (actOpen()) {
      last = stopped ? clock() : -Infinity
      if (clock() - from > ACT_WAIT) {
        stuck = true
        throw new Error(
          'an act() of this test is still open: the tests after it in this file may draw nothing',
        )
      }
    } else if (clock() - last >= QUIET) return
    await new Promise((resolve) => later(resolve, 20))
  }
}

// The read store, the scan feed and the scroll keeper are module-level, so
// they outlive a test's unmount; emptied after every test, so one case's
// answers, polls and scrolls never reach the next. A router's first entry
// has the same key in every test, so a scroll kept under it would be
// restored by the next.
// Registered before every other, this hook runs last, once the test's page is
// unmounted.
afterEach(async ({ signal }) => {
  try {
    await actEnded(signal.aborted)
  } finally {
    emptyReads()
    // Imported here, once the test file's `vi.mock`s apply: imported above,
    // the feed would load `pageReads` first, bound to the real clients.
    const { resetScanFeed } = await import('../../src/scanFeed')
    resetScanFeed()
    forgetScroll()
  }
})

// Chromium keeps at most 50 entries in a page's session history, and Vitest
// runs a page's files one after another, each in a new frame on that page, so
// a file inherits every entry the files before it pushed. At the cap a push
// adds nothing, and a test that counts its steps by `history.length` reads 0
// where it expects 1 (O873). So each test opens on one entry. `cdp()` works
// in Chromium alone, and no file the other engines run reads the history.
async function freshHistory(reset: () => Promise<unknown>) {
  // A traversal the previous test started can still be in flight, and the
  // command then throws "History cannot be pruned" until it lands, so that
  // error alone is retried; any other (no CDP in this provider, say) will not
  // clear by waiting and fails the test at once. The page can also learn its
  // new length after the command's answer. The deadline sits well inside
  // Vitest's hook timeout, so a test the reset never reaches fails here, with
  // the reason, rather than reading a history the tests before it left.
  const deadline = Date.now() + 5000
  let last = ''
  while (Date.now() < deadline) {
    try {
      await reset()
    } catch (e) {
      last = String((e as Error)?.message ?? e)
      if (!last.includes('History cannot be pruned')) throw e
      await new Promise((r) => setTimeout(r, 10))
      continue
    }
    for (let wait = 0; wait < 20 && history.length !== 1; wait++)
      await new Promise((r) => setTimeout(r, 5))
    if (history.length === 1) return
    last = `history.length read ${history.length} after a reset`
  }
  throw new Error(`the session history was not reset within 5 s: ${last}`)
}

/**
 * Gives scrollbars the 15 px Chromium's take on Linux, where the system draws
 * them over the page instead: macOS does by default with no mouse attached,
 * and a gutter reserved for one is then 0 wide, so a box measured beside it
 * would change with what is plugged in. `--hide-scrollbars` still hides the
 * bar itself, and leaves the gutter.
 */
function scrollbarsTakeWidth() {
  const box = document.createElement('div')
  box.style.cssText =
    'position: absolute; width: 100px; overflow: auto; scrollbar-gutter: stable'
  document.body.append(box)
  const gutter = box.offsetWidth - box.clientWidth
  box.remove()
  if (gutter > 0) return
  const style = document.createElement('style')
  style.textContent = '::-webkit-scrollbar { width: 15px; height: 15px }'
  document.head.append(style)
}

// A test can end with the document scrolled, and `page.viewport` at the
// size it set last waits for no frame, so nothing lays out the emptied
// document before the next test mounts a page long enough to keep that
// scroll. Reset after the previous test's unmount, then a frame, so the
// reset's `scroll` and `scrollend` land before the test adds listeners of
// its own. jsdom has no scroll to reset and does not implement `scrollTo`.
if (!navigator.userAgent.includes('jsdom')) {
  // Imported here: outside a browser, `vitest/browser` throws on import.
  const { cdp, server } = await import('vitest/browser')
  if (server.browser === 'chromium') scrollbarsTakeWidth()
  // Vitest runs a page's files one after another in one browser context, so
  // a file finds what the files before it stored, and which those are changes
  // from run to run. The readers save every setting as they open, so a file
  // that never writes one still leaves it.
  localStorage.clear()
  sessionStorage.clear()
  beforeEach(async () => {
    if (server.browser === 'chromium') {
      await freshHistory(() => cdp().send('Page.resetNavigationHistory'))
      // Playwright asks for no reduced motion, until a test sets motion over
      // the DevTools session and clears it again: from then on the page,
      // which many files share, follows the system, and on one set to reduce
      // motion nothing would glide. A test that sets another feature keeps
      // this one through `support/media.ts`.
      await cdp().send('Emulation.setEmulatedMedia', {
        features: [{ name: 'prefers-reduced-motion', value: 'no-preference' }],
      })
    }
    scrollTo(0, 0)
    await new Promise(requestAnimationFrame)
  })
}
