/**
 * What a route draws where its screen's chunk did not load
 * (`routeChunks.ts`). A tab still open across a deploy asks for the old
 * build's chunk names, which the server no longer holds, and a dropped
 * connection fails the same way; reloading fetches the build the server
 * has, so each says to reload, in a fixed sentence, as `Licence.tsx` says of
 * its own chunk: the browser's words name the chunk's address and nothing a
 * person can do.
 */
import type { Destination } from './back'
import { ReaderFailed } from './ReaderFailed'

/** A reader's: `ReaderFailed`'s screen, on the reader's black, with the reader's way out. */
export function ReaderNotLoaded({
  onLeave,
  leaveTo,
}: {
  onLeave: () => void
  leaveTo?: Destination
}) {
  return (
    <ReaderFailed
      failure={{
        kind: 'thrown',
        message: 'The reader was not loaded; reload the page to try again.',
      }}
      onLeave={onLeave}
      leavePhrase={leaveTo?.phrase}
    />
  )
}

/** Any other screen's, in the shell's `<main>`, which stays drawn. */
export function PageNotLoaded() {
  return (
    <p role="alert">This page was not loaded; reload the page to try again.</p>
  )
}
