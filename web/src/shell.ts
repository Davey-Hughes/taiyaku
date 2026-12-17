/**
 * What the library's chrome knows, and how a screen under it asks.
 *
 * Separate from `Shell.tsx`'s component for the reason `gate.ts` states: a
 * non-component export sharing a file with a component defeats React Fast
 * Refresh, and biome's `style/useComponentExportOnlyModules` refuses it.
 */
import { createContext, useContext, useSyncExternalStore } from 'react'
import type { Grid, LibraryStatus } from './library'
import type { PreparedReads } from './reads'
import type { Batch } from './scanFeed'

/** Set only at the document's initial route, before an in-app navigation. */
export const FirstLibraryDraw = createContext(false)

export interface LibraryOrder {
  grid: Grid
  keys: readonly string[]
}

/** Order belongs to the document's grid answer, until a live read replaces it. */
export const InitialLibraryOrder = createContext<LibraryOrder | undefined>(
  undefined,
)

const subscribeToDocumentPaint = () => () => {}

/** Use the document's display inputs before taking up the browser's values. */
export function useDocumentPaint(): boolean {
  return useSyncExternalStore(
    subscribeToDocumentPaint,
    () => false,
    () => true,
  )
}

/** Entries a Library link already read for the destination now being drawn. */
export const PreparedLibraryReads = createContext<PreparedReads | undefined>(
  undefined,
)

/** What `StatusContext` holds where the status read failed, none kept. */
export const STATUS_FAILED = 'failed'

/**
 * `undefined` where no shell sits above the reader of this context, and
 * **also while the shell's own fetch is still in flight** — the two are
 * deliberately one value. A screen that has to tell them apart is a screen
 * asking the chrome a question the chrome cannot answer.
 *
 * **`Library`'s grid does not wait for it.** It draws `PageLoading` until its
 * own reads have answered. Its empty-state branch, but for a `?library=` that
 * is no library id, only fires once `status` is defined too, so a grid that
 * answers with no rows while the status is still out falls through to the
 * plain `<ul className="grid">`, which renders empty. That is acceptable
 * because an empty `<ul>` and a not-yet-rendered empty state look identical —
 * both are nothing on screen — and the empty state is drawn as soon as the
 * status lands.
 *
 * **`STATUS_FAILED` where the shell's read failed with no status kept.** It
 * holds until a read of the status answers, so a screen waiting on the
 * status, such as `Library`'s search area before it offers the box, stops
 * waiting rather than wait on a read that may never be sent; `useStatusFailed`
 * tells it so. `useLibraryStatus` reads it as `undefined`, so a screen that
 * only draws the status sees the three states as one.
 */
export const StatusContext = createContext<
  LibraryStatus | typeof STATUS_FAILED | undefined
>(undefined)

/** The libraries this account may read, and whether each has been scanned, once known. */
export function useLibraryStatus(): LibraryStatus | undefined {
  const status = useContext(StatusContext)
  return status === STATUS_FAILED ? undefined : status
}

/** The shell's status read failed, and no status is kept to draw. */
export function useStatusFailed(): boolean {
  return useContext(StatusContext) === STATUS_FAILED
}

/**
 * Ask the chrome to re-read the sidebar's open-proposals count.
 *
 * The default is a no-op, for the same reason `StatusContext`'s is
 * `undefined`: a screen mounted with no shell above it — which is what every
 * test of one screen is — must not have to know that.
 *
 * **This exists because the two numbers are on screen together.** The inbox
 * re-reads its own list after an accept or a dismiss; the sidebar's count is
 * fetched separately. Without a way to say "that write moved your number
 * too", accepting a proposal can leave a badge reading 3 beside a header
 * reading 2 on the same screen. The alternative —
 * having the inbox *publish* its own total upward — was not taken: the inbox
 * asks at whichever threshold "Show weak proposals" is currently on, so
 * leaving the screen with weak shown would leave the badge counting a set
 * pressing it no longer produces.
 */
export const InboxRefreshContext = createContext<() => void>(() => {})

/** Re-read the open-proposals count on inbox entry or after a decision. */
export function useInboxRefresh(): () => void {
  return useContext(InboxRefreshContext)
}

export function proposalReportKey(batch: Batch): string {
  return JSON.stringify([
    batch.first,
    batch.through,
    batch.outcome,
    batch.messages,
  ])
}

export interface ProposalNotice {
  before: string
  subject?: string
  after?: string
  announcement?: string
}

interface ProposalProcessingState {
  recordAcceptance: (sequence: number, title: string) => void
  notice: ProposalNotice | undefined
  libraryActivity: string[]
  problem: Batch | null
  retryThrough: number | undefined
  dismissedReport: string | undefined
  dismissReport: (report: string) => void
}

export const ProposalProcessingContext = createContext<
  ProposalProcessingState | undefined
>(undefined)

const ignoreAcceptance = () => {}

export function useRecordAcceptance(): ProposalProcessingState['recordAcceptance'] {
  return (
    useContext(ProposalProcessingContext)?.recordAcceptance ?? ignoreAcceptance
  )
}
