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
 * own reads have answered. Its empty-state branch, but for a `?library=` or
 * `?group=` that is no id, only fires once `status` is defined too, so a grid
 * that answers with no rows while the status is still out falls through to the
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

/** What an administrator saved that queued a library update. */
export type DecisionKind = 'proposal' | 'suggestion' | 'undo'

interface ProposalProcessingState {
  /**
   * Keeps what this tab saved, which the feed sends only the number of:
   * `kind` is what was accepted, or `undo` for an align suggestion's accept
   * taken back.
   */
  recordAcceptance: (
    sequence: number,
    title: string,
    kind?: DecisionKind,
  ) => void
  notice: ProposalNotice | undefined
  libraryActivity: string[]
  problem: Batch | null
  /** What `problem`'s decisions were, if this tab saved them all and they are of one kind. */
  problemKind?: DecisionKind
  retryThrough: number | undefined
  dismissedReport: string | undefined
  dismissReport: (report: string) => void
}

export const ProposalProcessingContext = createContext<
  ProposalProcessingState | undefined
>(undefined)

const ignoreAcceptance = () => {}

export interface FloatingSearchState {
  readonly floating: boolean
  readonly pinned: boolean
  readonly top: number | undefined
  readonly left: number | undefined
  readonly width: number | undefined
  readonly startFloating: () => void
  readonly stopFloating: () => void
  readonly dismissFloating: () => void
  readonly syncPinned?: () => void
}

/**
 * Shared floating state between `Shell` (which handles `/`) and `SearchBar` /
 * `Library` so pressing `/` while scrolled down detaches the live `#library-search`
 * input rather than mounting a second search box.
 */
export const FloatingSearchContext = createContext<
  FloatingSearchState | undefined
>(undefined)

export function useFloatingSearch(): FloatingSearchState | undefined {
  return useContext(FloatingSearchContext)
}

export function useRecordAcceptance(): ProposalProcessingState['recordAcceptance'] {
  return (
    useContext(ProposalProcessingContext)?.recordAcceptance ?? ignoreAcceptance
  )
}
