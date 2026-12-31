import type { StoredProgress } from './api'
import type { Landed, Resolver } from './resolver'

/**
 * One authority, not a per-edition cursor.
 *
 * The project notes record the trap: swap onto a page with no counterpart, land on
 * the nearest, swap back, and you have silently moved one page — compounding
 * on every swap. A swap here never writes position, so there is nothing to
 * drift, and round-tripping is lossless by construction rather than by care.
 */
export interface ReadingState {
  /** The edition the position is expressed in. */
  authority: string
  /** A flat slot index within `authority`. Never a page number. */
  slot: number
  /** The edition being shown. */
  viewing: string
}

export interface VolumeHandoff {
  readonly carriedEdition?: string
  readonly comicEditionKeys?: readonly string[]
  readonly landAtEnd?: boolean
  readonly startEdition?: string
  readonly startPage?: number
}

/**
 * Extracts an explicit `?edition=` and/or 0-based `?page=` target from a
 * reader query string (e.g. a chapter or edition link from work curation).
 */
export function parseReaderTarget(
  search: string,
): Pick<VolumeHandoff, 'startEdition' | 'startPage'> | undefined {
  if (!search) return undefined
  const params = new URLSearchParams(search)
  const rawEdition = params.get('edition')
  const startEdition =
    rawEdition !== null && rawEdition.length > 0 ? rawEdition : undefined
  const rawPage = params.get('page')
  const startPage =
    rawPage !== null &&
    /^(?:0|[1-9]\d*)$/.test(rawPage) &&
    Number.isSafeInteger(Number(rawPage))
      ? Number(rawPage)
      : undefined
  if (startEdition === undefined && startPage === undefined) return undefined
  return {
    ...(startEdition !== undefined ? { startEdition } : {}),
    ...(startPage !== undefined ? { startPage } : {}),
  }
}

/** Index in `positions` (newest first) of the place to resume; -1 for none. */
export function resumeIndex(
  positions: readonly { edition: string }[],
  startEdition: string | undefined,
): number {
  if (startEdition === undefined) return positions.length > 0 ? 0 : -1
  return positions.findIndex((p) => p.edition === startEdition)
}

function slotForPage(
  resolver: Resolver,
  edition: string,
  page: number,
): number | undefined {
  const whole = resolver.indexOf(edition, { page })
  if (whole !== undefined) return whole
  const left = resolver.indexOf(edition, { page, half: 'L' })
  const right = resolver.indexOf(edition, { page, half: 'R' })
  if (left === undefined) return right
  if (right === undefined) return left
  return Math.min(left, right)
}

/**
 * Where to start: at the stored place handed over, or at slot 0 of the hub
 * if none is. A handoff can show a different edition without changing
 * a valid saved position, or land explicitly at the end of the volume.
 *
 * `progress` is the place `openWork` chose to resume, which need not be the
 * newest. It is `undefined` where nothing is recorded or the read failed, and
 * also where the edition asked for has no place or its place is set aside. By
 * default, `authority` and `viewing` both become the stored edition.
 *
 * Validated against `resolver` before being trusted — a stored position is
 * data written on one load and read back on a later one, and the sidecar in
 * between is free to have changed (re-solved, an edition shrunk or renamed).
 * `display`'s identity branch (`viewing === authority`) returns `state.slot`
 * with no resolver check at all, on the assumption that whatever produced
 * `ReadingState` already put a valid slot in it — true of every other
 * producer (`navigate`, `takeOffered`) because each derives its slot from
 * the resolver in the same call. `restore` is the one producer that instead
 * reads a slot out of storage, so it is the one place that has to check.
 * Doing it here rather than in `display` costs one check per page load
 * instead of one per render, and it means every downstream consumer keeps
 * getting a `ReadingState` it can trust, rather than `display` growing a new
 * "invalid" case that nothing else needs to know about.
 *
 * Two distinct failures, two distinct honest answers — neither of which is
 * "guess a slot near wherever the new boundary happens to fall," which would
 * just be a different silent wrong page:
 * - The stored edition no longer exists in this sidecar at all (renamed or
 *   dropped) — there is no slot space to place the reader in, so this is
 *   exactly the "nothing recorded" case: start at slot 0 of the hub.
 * - The stored edition still exists but the slot is out of its range (the
 *   edition shrunk, or the slot was never valid) — stay on that edition,
 *   since it still exists, but at slot 0 rather than clamped to whatever its
 *   new last slot is, which would be just as silent a wrong page.
 */
export function restore(
  progress: StoredProgress | undefined,
  hub: string,
  resolver: Resolver,
  handoff?: VolumeHandoff,
): ReadingState {
  const eligible = handoff?.comicEditionKeys
  const allows = (edition: string) => eligible?.includes(edition) ?? true
  const fallback = allows(hub)
    ? hub
    : eligible?.find((key) => (resolver.slotCount(key) ?? 0) > 0)
  if (fallback === undefined)
    throw new Error('No comic edition for this volume')
  const requested = handoff?.carriedEdition
  const carried =
    requested !== undefined &&
    allows(requested) &&
    resolver.slotCount(requested) !== undefined
      ? requested
      : undefined
  const savedCount =
    progress && allows(progress.edition)
      ? resolver.slotCount(progress.edition)
      : undefined
  if (handoff?.landAtEnd) {
    const edition =
      carried ??
      (progress && savedCount !== undefined ? progress.edition : fallback)
    const count = resolver.slotCount(edition)!
    return {
      authority: edition,
      slot: Math.max(0, count - 1),
      viewing: edition,
    }
  }
  if (handoff?.startEdition !== undefined || handoff?.startPage !== undefined) {
    const requestedEdition = handoff.startEdition
    if (requestedEdition !== undefined) {
      const count = allows(requestedEdition)
        ? resolver.slotCount(requestedEdition)
        : undefined
      if (count !== undefined && count > 0) {
        if (handoff.startPage !== undefined) {
          const slot = slotForPage(
            resolver,
            requestedEdition,
            handoff.startPage,
          )
          return {
            authority: requestedEdition,
            slot: slot ?? 0,
            viewing: requestedEdition,
          }
        }
        const saved =
          progress?.edition === requestedEdition &&
          0 <= progress.slot &&
          progress.slot < count
            ? progress.slot
            : 0
        return {
          authority: requestedEdition,
          slot: saved,
          viewing: requestedEdition,
        }
      }
    } else if (handoff.startPage !== undefined) {
      const edition =
        progress && savedCount !== undefined ? progress.edition : fallback
      const slot = slotForPage(resolver, edition, handoff.startPage)
      if (slot !== undefined) {
        return { authority: edition, slot, viewing: edition }
      }
    }
  }
  if (carried !== undefined) {
    if (
      progress &&
      savedCount !== undefined &&
      0 <= progress.slot &&
      progress.slot < savedCount
    )
      return {
        authority: progress.edition,
        slot: progress.slot,
        viewing: carried,
      }
    return { authority: carried, slot: 0, viewing: carried }
  }
  if (!progress || savedCount === undefined)
    return { authority: fallback, slot: 0, viewing: fallback }
  if (progress.slot < 0 || progress.slot >= savedCount) {
    return { authority: progress.edition, slot: 0, viewing: progress.edition }
  }
  return {
    authority: progress.edition,
    slot: progress.slot,
    viewing: progress.edition,
  }
}

export type Display =
  | { kind: 'at'; edition: string; slot: number; via: Landed['via'] }
  /**
   * The viewed edition has no page here and another edition's is drawn in
   * its place — `modules/borrow.ts` decides whose, and `Borrowed.tsx` draws
   * it marked.
   *
   * `edition` is the edition being *viewed*, exactly as in the other two
   * arms, and not the lender. `App.tsx` passes `shown.edition` to `allSlots`
   * and to `alignedBreaksCached`, so naming the lender here would group and
   * index against the wrong edition — invisibly, since nothing is drawn from
   * that grouping while this arm is showing.
   */
  | {
      kind: 'borrowed'
      edition: string
      from: { edition: string; slot: number }
      /** Whose page is drawn, and which slot of it. */
      lender: { edition: string; slot: number }
    }
  | { kind: 'gap'; edition: string; from: { edition: string; slot: number } }

/** Show a different edition. Authority is untouched — that is the whole rule. */
export function swap(state: ReadingState, to: string): ReadingState {
  return { ...state, viewing: to }
}

/** Real navigation: the edition being viewed becomes the authority. */
export function navigate(state: ReadingState, slot: number): ReadingState {
  return { authority: state.viewing, slot, viewing: state.viewing }
}

/**
 * Which slot of the viewed edition to draw, or that there is no such slot.
 *
 * A gap is a view, not a position: it names what was being looked for and
 * where from, and one press of the toggle returns exactly where you were.
 */
export function display(state: ReadingState, resolver: Resolver): Display {
  if (state.viewing === state.authority) {
    return {
      kind: 'at',
      edition: state.viewing,
      slot: state.slot,
      via: 'identity',
    }
  }
  const from = resolver.slotAt(state.authority, state.slot)
  const landed = from && resolver.resolve(state.authority, state.viewing, from)
  const slot = landed && resolver.indexOf(state.viewing, landed)
  if (landed === undefined || slot === undefined) {
    return {
      kind: 'gap',
      edition: state.viewing,
      from: { edition: state.authority, slot: state.slot },
    }
  }
  return { kind: 'at', edition: state.viewing, slot, via: landed.via }
}
