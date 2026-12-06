/**
 * Lands every route's chunk (`routeChunks.ts`), so that each route draws
 * its screen in the render that reaches it, as in a tab that has fetched
 * them: for the tests that look at a route in the render that draws it,
 * whose subject is the route rather than its chunk's arrival. A file calls
 * it once, at its top (`await landRouteChunks()`), where its imports load,
 * so no hook's timeout bounds a chunk fetched slowly from a loaded machine's
 * server; a chunk lands once per module graph. `Routes.lazy.test.tsx` is
 * where a chunk is held back instead.
 */
import {
  LazyAbout,
  LazyAccount,
  LazyApp,
  LazyBookReader,
  LazyConfig,
  LazyLicence,
  LazyProposals,
} from '../../src/routeChunks'

export async function landRouteChunks(): Promise<void> {
  await Promise.all(
    [
      LazyApp,
      LazyBookReader,
      LazyConfig,
      LazyProposals,
      LazyAccount,
      LazyAbout,
      LazyLicence,
    ].map((screen) => screen.load()),
  )
}
