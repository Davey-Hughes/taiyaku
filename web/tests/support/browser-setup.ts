/**
 * Tells React it is running inside a test that uses `act`, empties the
 * read store (`reads.ts`), the scan feed (`scanFeed.ts`) and the scroll
 * keeper (`scrollKeeper.ts`) after each test, and in a real browser puts
 * the document's scroll back at its top before each test.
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
import { afterEach, beforeEach } from 'vitest'
import { emptyReads } from '../../src/reads'
import { forgetScroll } from '../../src/scrollKeeper'

declare global {
  // eslint-disable-next-line no-var
  var IS_REACT_ACT_ENVIRONMENT: boolean
}

globalThis.IS_REACT_ACT_ENVIRONMENT = true

// The read store, the scan feed and the scroll keeper are module-level, so
// they outlive a test's unmount; emptied after every test, so one case's
// answers, polls and scrolls never reach the next. A router's first entry
// has the same key in every test, so a scroll kept under it would be
// restored by the next.
afterEach(async () => {
  emptyReads()
  // Imported here, once the test file's `vi.mock`s apply: imported above,
  // the feed would load `pageReads` first, bound to the real clients.
  const { resetScanFeed } = await import('../../src/scanFeed')
  resetScanFeed()
  forgetScroll()
})

// A test can end with the document scrolled, and `page.viewport` at the
// size it set last waits for no frame, so nothing lays out the emptied
// document before the next test mounts a page long enough to keep that
// scroll. Reset after the previous test's unmount, then a frame, so the
// reset's `scroll` and `scrollend` land before the test adds listeners of
// its own. jsdom has no scroll to reset and does not implement `scrollTo`.
if (!navigator.userAgent.includes('jsdom')) {
  beforeEach(async () => {
    scrollTo(0, 0)
    await new Promise(requestAnimationFrame)
  })
}
